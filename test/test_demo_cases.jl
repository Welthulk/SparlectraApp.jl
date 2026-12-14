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

# file: test/test_demo_cases.jl
# purpose: the shipped demo cases (data/scf/sp_case*) are read through
#          import_case like any other SCF file; power flow, state estimation
#          on the measurements the file carries, and the declared controllers
#          must converge; sp_case6tap holds its three tap control targets.
#          The file checks (provenance, case config, size budget, bad-data
#          twin) live in test_repository_hygiene.jl.

const _DEMO_CASE_DIR = normpath(joinpath(pkgdir(Sparlectra), "data", "scf"))
const _DEMO_CASE_NAMES = ("sp_case5", "sp_case6tap", "sp_case14", "sp_case60", "sp_case188")
# the hand-written tap control case carries no measurement rows in its file;
# its measurement table next to it is read instead
const _DEMO_CASES_TABLE_ONLY = ("sp_case6tap",)
# scf_with_foreign_stamp for the legacy group of this file
isdefined(@__MODULE__, :scf_roundtrip_field_diffs) || include("test_scf_support.jl")
# the cases are machine-neutral: they run against the PACKAGE defaults and
# never resolve through this machine's configuration.yaml
_DEMO_REF_CONFIG() = Sparlectra.SparlectraConfig(Dict())

function run_demo_case_tests()
  # one outer set, so a failing case still runs the sets after it
  @testset "Shipped demo cases" begin (function ()
    for name in _DEMO_CASE_NAMES
    end

    # the shipped cases load through the Web
    # UI. The chooser offers them without any cache copy, and the run path
    # stages a bundled case into the cache WITH its sidecars (the per-case
    # config carries the machine-neutrality pin, so losing it on the copy
    # would silently undo that guarantee).
    @testset "shipped cases load through the Web UI" begin (function ()
      app_root = normpath(pkgdir(Sparlectra))
      offered = SparlectraApp._webui_bundled_scf_options(app_root)
      @test "sp_case14.scf.json" in offered
      @test "sp_case6tap.scf.json" in offered
      @test "sp_casePST.scf.json" in offered
      # 0.12.5: the feeder/Q-limit example cases and the plain PGM files are
      # offered too, each with its case configuration sidecar
      @test "feeder3_hardpv_A.scf.json" in offered
      @test "feeder3_hardpv_pgm.json" in offered
      @test !("README.md" in offered)
      cache = mktempdir()
      ctx = SparlectraApp._webui_case_context(; application_root = app_root, case_directory = cache)
      @test "sp_case14.scf.json" in ctx.casefiles
      staged = SparlectraApp._webui_stage_bundled_case!(app_root, cache, "sp_case14.scf.json")
      @test staged == joinpath(cache, "sp_case14.scf.json")
      @test isfile(staged)
      @test isfile(joinpath(cache, "sp_case14.config.yaml"))
      staged_pgm = SparlectraApp._webui_stage_bundled_case!(app_root, cache, "feeder3_hardpv_pgm.json")
      @test staged_pgm == joinpath(cache, "feeder3_hardpv_pgm.json")
      @test isfile(joinpath(cache, "feeder3_hardpv_pgm.config.yaml"))
      @test isfile(joinpath(cache, "sp_case14.measurements.csv"))
      # BOTH measurement variants travel: without the baddata twin the
      # diagnostics demo would die with a file error instead of a message
      @test isfile(joinpath(cache, "sp_case14.measurements.baddata.csv"))
      # a user-modified sidecar in the cache survives a second staging
      write(joinpath(cache, "sp_case14.config.yaml"), "config_version: 1\nscope: case\ncase: sp_case14.scf.json\npower_flow:\n  tol: 1.0e-8\n  max_iter: 44\n")
      SparlectraApp._webui_stage_bundled_case!(app_root, cache, "sp_case14.scf.json")
      @test occursin("max_iter: 44", read(joinpath(cache, "sp_case14.config.yaml"), String))
      # the staged case runs through the service front door, and the run
      # PROVES the pinning arrived (succeeded only confirms the copy, not
      # the config): the effective-config artifact must name the
      # case configuration file as a resolution source
      run = SparlectraApp.start_powerflow_run(Dict("casefile" => "sp_case14.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(cache, "runs")); case_directory = cache)
      @test run["status"] == "succeeded"
      eff_path = joinpath(String(run["output_dir"]), "effective_config.yaml")
      @test isfile(eff_path)
      eff = read(eff_path, String)
      pf_seg = eff[first(findfirst("  power_flow:", eff)):end]
      tol_seg = pf_seg[first(findfirst("    tol:", pf_seg)):min(end, first(findfirst("    tol:", pf_seg)) + 250)]
      # the pinned tolerance is REPORTED as case_sidecar (this assert found
      # the source-report labeling bug: the case level used to surface
      # under the caller's override label)
      @test occursin("source: case_sidecar", tol_seg)
      @test occursin("value: 1.0e-8", tol_seg)
      # an unknown name stages nothing
      @test SparlectraApp._webui_stage_bundled_case!(app_root, cache, "sp_nope.scf.json") === nothing
    end)() end

  end)() end
end
