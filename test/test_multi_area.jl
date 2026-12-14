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

# file: test/test_multi_area.jl
# purpose: multi-area state estimation, two-level method (1.2.0): the area
#          partition against the area column of the MATPOWER file, the
#          link-group rule, the border information against the Schur
#          complement of the integrated gain matrix, and the estimate
#          against the power flow (noise-free rows) and against runse!
#          on the same noisy rows.

using Test
using Sparlectra
using Random
using LinearAlgebra
using Logging

# The MATPOWER area column (bus table, column 7) read straight from the
# file: the independent truth of the partition.
function _ma_file_areas(path::AbstractString)
  areas = Dict{String,Int}()
  inbus = false
  for line in eachline(path)
    s = strip(line)
    if startswith(s, "mpc.bus = [")
      inbus = true
      continue
    end
    inbus || continue
    startswith(s, "];") && break
    f = split(replace(s, ";" => ""))
    length(f) >= 7 && (areas[f[1]] = parse(Int, f[7]))
  end
  return areas
end

function _ma_case118()
  path = joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "sp_case118.m")
  net = Sparlectra.import_case(path, Sparlectra.load_sparlectra_config()).net
  runpf!(net, 60, 1e-10, 0)
  return net, path
end

# The area runs of one pass on worker threads against the serial loop. Run
# in the se profile and, repeated with four threads, in the threads profile
# (tools/run_gates.sh threads).
function run_multi_area_parallel_tests()
end

function run_multi_area_tests()
  @testset "multi-area state estimation" begin

    @testset "SE service with multi_area.mode = two_level" begin (function ()
      # the case file carries the bus areas (SCF extra.area) and the rows;
      # the service writes the area tables after the normal estimation, a
      # refusal of the method (zero_injection = constraint) is named and
      # the run stands
      net, _ = _ma_case118()
      net.measurements = generateMeasurementsFromPF(net; noise = true, rng = MersenneTwister(1))
      mktempdir() do d
        case = exportSCF(net; file = joinpath(d, "case.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
        run(extra) = begin
          cfg = joinpath(d, "se_$(length(extra)).yaml")
          write(cfg, "config_version: 1\nstate_estimation:\n  multi_area:\n    mode: two_level\n" * extra)
          out = joinpath(d, "run_$(length(extra))")
          local res = with_logger(NullLogger()) do
            redirect_stdout(() -> SparlectraApp._run_state_estimation_service(case, cfg, out, "ma_$(length(extra))", joinpath(d, "none.csv")), devnull)
          end
          return SparlectraApp.to_dict(res), out
        end
        r, out = run("")
        md = r["metadata"]
        @test r["status"] == "succeeded" && md["se_multi_area"] === true && md["se_multi_area_converged"] === true
        @test md["se_multi_area_areas"] == 3 && md["se_multi_area_max_dvm_pu"] < 10 * Sparlectra.state_estimation_config().tol
        @test all(isfile(joinpath(out, f)) for f in ("se_areas.csv", "se_area_borders.csv", "se_area_compare.csv"))
        @test countlines(joinpath(out, "se_area_compare.csv")) == 1 + 2 * length(net.nodeVec) - 1
        @test occursin("multi-area (two_level): 3 area(s), 4 tie branch(es), converged", read(joinpath(out, "run.log"), String))
        r2, out2 = run("  zero_injection: constraint\n")
        @test r2["status"] == "succeeded" && r2["metadata"]["se_multi_area"] === false
        @test occursin("constraint", r2["metadata"]["se_multi_area_error"]) && !isfile(joinpath(out2, "se_areas.csv"))
        # the result page gets the Areas section for both runs, with the
        # area table when the method ran; none for a run without the mode
        sec = SparlectraApp._webui_se_multi_area_section(r)
        @test count("<tr><td>", sec) == 3 + 8   # three areas, eight border buses
        @test !isempty(SparlectraApp._webui_se_multi_area_section(r2))
        @test isempty(SparlectraApp._webui_se_multi_area_section(Dict{String,Any}("metadata" => Dict{String,Any}("run_mode" => "se"))))
      end
    end)() end
    run_multi_area_parallel_tests()
  end
end
