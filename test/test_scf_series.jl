# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_scf_series.jl
# purpose: the shipped SCF time series data/qsts/sp_case14_day.qsts.zip as a
#          case file: format detection by content, the power flow of the
#          library and of the service on the base case, and a flat start on
#          the QSTS base case in both modes. The reader, the writer and the
#          QSTS runs are in test/test_scf_series.jl of Sparlectra.

isdefined(@__MODULE__, :scf_roundtrip_field_diffs) || include("test_scf_support.jl")

const _SCF_CASE_DATA = normpath(joinpath(pkgdir(Sparlectra), "data", "scf"))
const _SCF_SERIES_DATA = normpath(joinpath(pkgdir(Sparlectra), "data", "qsts"))
const _SCF_SERIES_SHIPPED = joinpath(_SCF_SERIES_DATA, "sp_case14_day.qsts.zip")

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
  end)() end
end
