# Copyright 2023-2026 Udo Schmitz
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# file: test/test_scf_series.jl
# purpose: the SCF time series (src/adapters/scf/scf_series.jl) on the shipped
#          data/qsts/sp_case14_day.qsts.zip: the check mode of
#          tools/build_scf_series.jl, the entries byte stable through write
#          and read, the load-time checks with the CSV line in the message,
#          parking of a status-0 unit, apply! and restore! bitwise on every
#          step, a power flow per step, the example controls of
#          sp_case14_day.control.yaml at the peak, off peak and in a
#          stressed step, format detection and the power flow entries
#          on the zip; QSTS mode A and mode B (sequential: the example day,
#          carry, restart, hold, resync, dead time, hunting, series in
#          parallel).

isdefined(@__MODULE__, :scf_roundtrip_field_diffs) || include("test_scf_support.jl")

const _SCF_CASE_DATA = normpath(joinpath(pkgdir(Sparlectra), "data", "scf"))
const _SCF_SERIES_DATA = normpath(joinpath(pkgdir(Sparlectra), "data", "qsts"))
const _SCF_SERIES_SHIPPED = joinpath(_SCF_SERIES_DATA, "sp_case14_day.qsts.zip")

# the component ids of sp_case14 by their external id: the ids follow the
# order the builder writes the components in, the external ids stay
function _sp14_id(external_id::AbstractString)::Int
  extra = read_scf_json(joinpath(_SCF_CASE_DATA, "sp_case14.scf.json")).sparlectra.extra
  return parse(Int, only(k for (k, v) in extra if v isa AbstractDict && get(v, "external_id", nothing) == external_id))
end
# the eight loads (the first 18 MW, the second 14 MW) and two generators
const _SP14_LD = [_sp14_id(e) for e in (raw"#Ld_110.0\_5\_#4", raw"#Ld_110.0\_8\_#5", raw"#Ld_110.0\_9\_#6", raw"#Ld_20.0\_10\_#7", raw"#Ld_20.0\_11\_#8", raw"#Ld_20.0\_12\_#9", raw"#Ld_20.0\_13\_#10", raw"#Ld_20.0\_14\_#11")]
const _SP14_GEN_DALLWITZ = _sp14_id(raw"#Gen_110\_4\_#2")
const _SP14_GEN_EICHLOH = _sp14_id(raw"#Gen_110\_6\_#3")

# a two-step series zip on sp_case14 with `delta` as delta.csv, for the
# checks of the reader
function _scf_series_test_zip(dir::AbstractString, delta::AbstractString)::String
  base = read_scf_json(joinpath(_SCF_CASE_DATA, "sp_case14.scf.json"))
  steps = [SCFSeriesStep(1, "2026-06-15T00:00Z", "00:00"), SCFSeriesStep(2, "2026-06-15T00:15Z", "00:15")]
  entries = Sparlectra._scf_series_texts(SCFSeries(name = "t", base = base, steps = steps, ops = [PatchOp[], PatchOp[]], step_minutes = 15))
  entries[3] = "delta.csv" => String(delta)
  return Sparlectra._scf_series_write_zip(joinpath(dir, string("t", length(readdir(dir)), ".zip")), entries)
end

# two snapshot runs equal in every value, step and element (NaN equal to
# NaN): the identity a parallel run has to keep with the serial one
function _qsts_results_equal(a::QstsResult, b::QstsResult)::Bool
  same(x, y) = all(f -> isequal(getfield(x, f), getfield(y, f)), fieldnames(typeof(x)))
  length(a.steps) == length(b.steps) || return false
  return all(f -> f in (:base, :steps, :elements) || isequal(getfield(a, f), getfield(b, f)), fieldnames(QstsResult)) &&
         same(a.base, b.base) && same(a.elements, b.elements) && all(same(x, y) for (x, y) in zip(a.steps, b.steps))
end

# two values equal field by field through nested structs and arrays (NaN
# equal to NaN): the identity of a restarted or parallel sequential run
function _qsts_struct_equal(a, b)::Bool
  typeof(a) == typeof(b) || return false
  if a isa AbstractArray
    size(a) == size(b) || return false
    return all(_qsts_struct_equal(x, y) for (x, y) in zip(a, b))
  end
  (a isa Number || a isa AbstractString || a isa Symbol || a === nothing || a isa Tuple || a isa NamedTuple || isempty(fieldnames(typeof(a)))) && return isequal(a, b)
  return all(f -> _qsts_struct_equal(getfield(a, f), getfield(b, f)), fieldnames(typeof(a)))
end

# the example controls with qsts.mode set (and further qsts keys)
function _qsts_example_config(mode::Symbol; kw...)
  cfg = load_sparlectra_config(joinpath(_SCF_SERIES_DATA, "sp_case14_day.control.yaml"); reload = true)
  return Sparlectra._sparlectra_config_with(cfg; qsts = Sparlectra._struct_with(cfg.qsts; mode = mode, kw...))
end

# sp_case14 with every load scaled by factors[k] in step k
function _qsts_load_series(name::String, factors::Vector{Float64})::SCFSeries
  base = read_scf_json(joinpath(_SCF_CASE_DATA, "sp_case14.scf.json"))
  ops = [[PatchOp(op = :scale, target = :load, id = r.id, factor = f) for r in base.data.sym_load] for f in factors]
  return SCFSeries(name = name, base = base, steps = [SCFSeriesStep(k, "", string(k)) for k in eachindex(factors)], ops = ops)
end

# the value of one metric row, NaN without the row
function _qsts_metric(r::QstsResult, id::String, metric::String)::Float64
  m = qstsMetrics(r)
  i = findfirst(j -> m.element_id[j] == id && m.metric[j] == metric, eachindex(m.metric))
  return i === nothing ? NaN : m.value[i]
end

# the message of the ArgumentError `f` throws, "" when it throws none
function _scf_series_error_text(f)::String
  try
    f()
    return ""
  catch e
    e isa ArgumentError || rethrow()
    return sprint(showerror, e)
  end
end

# mode A on worker threads against the serial run `serial` of `series`
# (written to `serial_files`), five times per task count: identical values
# and identical bytes in all four files
function _qsts_mode_a_parallel_check(series::SCFSeries, cfg::SparlectraConfig, serial::QstsResult, serial_files::AbstractVector{<:AbstractString})
  dir = mktempdir()
  for tasks in unique([2, Threads.nthreads()]), rep in 1:5
    par = redirect_stdout(() -> runQsts(series; config = cfg, parallel_enabled = true, parallel_max_tasks = tasks, parallel_min_work_items = 2), devnull)
    @test _qsts_results_equal(serial, par)
    par_files = writeQstsResults(joinpath(dir, string("parallel_", tasks, "_", rep)), par)
    @test all(read(a) == read(b) for (a, b) in zip(serial_files, par_files))
  end
  parallel_comparison_report("QSTS mode A, 96 steps (5 repeats per task count)")
  return nothing
end

function _qsts_mode_b_parallel_testset(series::SCFSeries)
end

function run_scf_series_tests()
  @testset "SCF time series" begin (function ()
    series = read_scf_series(_SCF_SERIES_SHIPPED)

    @testset "format detection and the power flow entries run the base case" begin (function ()
      local plain_path = joinpath(_SCF_CASE_DATA, "sp_case14.scf.json")
      local smallgrid = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "cgmes_smallgrid", "CGMES_v2.4.15_SmallGridTestConfiguration_BaseCase_Complete_v3.0.0.zip")
      @test is_scf_series(_SCF_SERIES_SHIPPED) && !is_scf_series(plain_path) && !is_scf_series(smallgrid)
      @test Sparlectra.detect_case_format(_SCF_SERIES_SHIPPED) === :scf_series
      @test Sparlectra.detect_case_format(smallgrid) === :cgmes
      # the content decides, not the name
      local dir = mktempdir()
      local renamed = joinpath(dir, "day.zip")
      cp(_SCF_SERIES_SHIPPED, renamed)
      @test Sparlectra.detect_case_format(renamed) === :scf_series
      local cfg = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
      local imported = Sparlectra.import_case(renamed, cfg)
      @test imported.format === :scf_series
      @test scf_roundtrip_field_diffs(Sparlectra.build_net(series; config = cfg), imported.net) == String[]
      # the library entry gives the result of the plain base case
      local on_zip = run_sparlectra(casefile = renamed, config = cfg)
      local on_case = run_sparlectra(casefile = plain_path, config = cfg)
      @test on_zip.final_converged && on_zip.iterations == on_case.iterations
      @test [nd._vm_pu for nd in on_zip.net.nodeVec] == [nd._vm_pu for nd in on_case.net.nodeVec]
      # the service run succeeds and run.log names the series
      local rs = start_powerflow_run(Dict{String,Any}("casefile" => renamed, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(dir, "runs")))
      @test rs["status"] == "succeeded"
      @test occursin("SCF time series sp_case14_day: 96 steps", read(joinpath(rs["output_dir"], "run.log"), String))
      # a flat start is a flat start on the QSTS base case too (the base
      # solve skipped the run-level flat start and ran the DC start of the
      # projection before), in both modes: no projection line
      # from the solver, the flat-start line instead, the keys in the notes
      local pf = cfg.powerflow
      local flat = Sparlectra._copy_sparlectra_with_powerflow(cfg, Sparlectra._copy_powerflow_with(pf; start_mode = Sparlectra._copy_start_mode_with(pf.start_mode; flatstart = true, start_projection = true)))
      flat = Sparlectra._sparlectra_config_with(flat; output = Sparlectra._struct_with(flat.output; console_diagnostics = :full))
      local one = SCFSeries(name = "first", base = series.base, steps = series.steps[1:1], ops = series.ops[1:1], step_minutes = 15)
      for mode in (:snapshots, :sequential)
        local mcfg = Sparlectra._sparlectra_config_with(flat; qsts = Sparlectra._struct_with(flat.qsts; mode = mode))
        local logs, r = Test.collect_test_logs(() -> redirect_stdout(() -> mode === :sequential ? only(runQsts([one]; config = mcfg)) : runQsts(one; config = mcfg), devnull); min_level = Logging.Info)
        local msgs = [string(l.message) for l in logs]
        @test r.base.status === :solved
        @test !any(m -> startswith(m, "start projection selected"), msgs)
        @test any(n -> startswith(n, "flat start:") && occursin("power_flow.start_mode.start_projection=false", n), r.notes)
      end
    end)() end

    _qsts_mode_b_parallel_testset(series)


  end)() end
end

# QSTS mode A and mode B on worker threads against the serial runs. The
# extd profile runs both inside run_scf_series_tests; the threads profile
# (tools/run_gates.sh threads) repeats them with four threads.
function run_scf_series_parallel_tests()
end
