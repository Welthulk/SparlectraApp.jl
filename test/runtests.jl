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

# file: test/runtests.jl
# purpose: test suite entry point of SparlectraApp: the testsets of the
#          service layer, the Web UI, the start launcher, the package
#          hygiene and the installation path, one group per test file.
#          Profiles: fast (the API smoke test), webui, install, legacy,
#          all. Default Web UI state (runs, operation log) goes to a
#          temporary folder.
using Sparlectra
using Sparlectra.Batch
using SparlectraAdapters
using SparlectraApp
using Test
using Logging
using Printf
using LinearAlgebra
using SparseArrays

ENV["LC_ALL"] = "C.UTF-8"
# Handlers and helpers called without an output_root write runs, the
# operation log and the Web UI configuration below the default Web UI output
# root (default_webui_output_root). The suite points that root at a temporary
# folder, so a test run never writes into the state folder of the user.
const APP_TEST_STATE_ROOT = mktempdir()
ENV["XDG_STATE_HOME"] = APP_TEST_STATE_ROOT
ENV["LOCALAPPDATA"] = APP_TEST_STATE_ROOT
# BenchmarkTools and KLU are weak dependencies of Sparlectra (the extensions
# behind the benchmark mode of run_matpower_case and the sparse LU of power
# mode). A run as `julia --project=. test/runtests.jl`, the way the gates
# run, cannot load an [extras] entry, so the runner stacks the small depot
# environments the core suite sets up (same names) onto the load path.
import Pkg
for (_pkg, _envname) in (("BenchmarkTools", "sparlectra-test-benchmarktools"), ("KLU", "sparlectra-test-klu"))
  Base.find_package(_pkg) === nothing || continue
  _env = joinpath(first(DEPOT_PATH), "environments", _envname)
  if !isfile(joinpath(_env, "Manifest.toml"))
    Pkg.activate(_env) do
      Pkg.add(_pkg; io = devnull)
    end
  end
  push!(LOAD_PATH, _env)
end

# Warnings the packages raise ON PURPOSE while a test exercises the behaviour
# behind them are part of what is tested, not of the report (same filter as
# the core suite, for Sparlectra, SparlectraAdapters and SparlectraApp). They are dropped
# unless SPARLECTRA_TEST_SHOW_WARNINGS=1. Errors, and anything logged from
# outside these modules, still reach stderr. A testset that asserts a warning
# installs its own logger through @test_logs and is not affected.
struct QuietPackageWarnings <: Logging.AbstractLogger
  inner::Logging.AbstractLogger
end
_logged_from_package(m) = m isa Module && string(Base.moduleroot(m)) in ("Sparlectra", "SparlectraAdapters", "SparlectraApp")
Logging.min_enabled_level(l::QuietPackageWarnings) = Logging.min_enabled_level(l.inner)
Logging.catch_exceptions(l::QuietPackageWarnings) = Logging.catch_exceptions(l.inner)
function Logging.shouldlog(l::QuietPackageWarnings, level, _module, group, id)
  level == Logging.Warn && _logged_from_package(_module) && return false
  return Logging.shouldlog(l.inner, level, _module, group, id)
end
Logging.handle_message(l::QuietPackageWarnings, args...; kwargs...) = Logging.handle_message(l.inner, args...; kwargs...)
const SHOW_PACKAGE_WARNINGS = get(ENV, "SPARLECTRA_TEST_SHOW_WARNINGS", "0") == "1"
global_logger(SHOW_PACKAGE_WARNINGS ? ConsoleLogger(stderr, Logging.Warn) : QuietPackageWarnings(ConsoleLogger(stderr, Logging.Warn)))

include("test_runner_helpers.jl")

struct TestGroup
  name::String
  files::Vector{String}
  runners::Vector{Symbol}
end

const TEST_GROUPS = TestGroup[
  TestGroup("api_smoke", ["fast/ref_api_smoke.jl"], [:run_ref_api_smoke_tests]),
  TestGroup("programmatic_api", ["test_api.jl"], [:run_api_fast_tests]),
  TestGroup("programmatic_api_extended", ["test_api_extended.jl"], [:run_api_extended_tests]),
  TestGroup("auto_powerflow", ["test_auto_powerflow.jl"], [:run_auto_powerflow_tests, :run_auto_powerflow_ladder_tests]),
  TestGroup("short_circuit", ["test_short_circuit.jl"], [:run_short_circuit_tests]),
  TestGroup("state_estimation", ["test_state_estimation.jl"], [:run_state_estimation_tests]),
  TestGroup("observability", ["test_observability.jl"], [:run_observability_tests]),
  TestGroup("measurement_table", ["test_measurement_table.jl"], [:run_measurement_table_tests]),
  TestGroup("multi_area", ["test_multi_area.jl"], [:run_multi_area_tests]),
  TestGroup("configuration", ["test_configuration_coverage.jl"], [:run_configuration_coverage_tests]),
  TestGroup("demo_cases", ["test_demo_cases.jl"], [:run_demo_case_tests]),
  TestGroup("scf", ["test_scf.jl"], [:run_scf_tests]),
  TestGroup("scf_series", ["test_scf_series.jl"], [:run_scf_series_tests]),
  TestGroup("matpower_metadata", ["test_matpower_metadata.jl"], [:run_matpower_metadata_tests]),
  TestGroup("cgmes_importer", ["test_cgmes_importer.jl"], [:run_cgmes_importer_tests]),
  TestGroup("powsybl_importer", ["test_powsybl_importer.jl"], [:run_powsybl_importer_tests]),
  TestGroup("dtf_api_webui_integration", ["test_dtf_api_webui_integration.jl"], [:run_dtf_api_webui_integration_tests]),
  TestGroup("webui", ["test_webui.jl"], [:run_webui_fast_tests]),
  TestGroup("webui_extended", ["test_webui_extended.jl"], [:run_webui_extended_tests]),
  TestGroup("webui_state_estimation", ["test_webui.jl", "test_webui_state_estimation.jl"], [:run_webui_state_estimation_tests]),
  TestGroup("install", ["test_install.jl"], [:run_install_tests]),
  TestGroup("repository_hygiene", ["test_repository_hygiene.jl"], [:run_repository_hygiene_tests]),
  TestGroup("legacy_api", ["test_api.jl", "test_legacy_api.jl"], [:run_legacy_api_tests]),
  TestGroup("legacy_launcher", ["test_legacy_launcher.jl"], [:run_legacy_launcher_tests]),
  TestGroup("legacy_cgmes_importer", ["test_cgmes_importer.jl", "test_legacy_cgmes_importer.jl"], [:run_legacy_cgmes_importer_tests]),
  TestGroup("legacy_scenarios", ["test_legacy_scenarios.jl"], [:run_legacy_scenarios_tests]),
  TestGroup("legacy_scf", ["test_scf.jl", "test_legacy_scf.jl"], [:run_legacy_scf_tests]),
  TestGroup("legacy_solver_interface", ["test_legacy_solver_interface.jl"], [:run_legacy_solver_interface_tests]),
  TestGroup("legacy_state_estimation", ["test_state_estimation.jl", "test_legacy_state_estimation.jl"], [:run_legacy_state_estimation_tests]),
  TestGroup("legacy_webui", ["test_webui.jl", "test_legacy_webui.jl"], [:run_legacy_webui_tests]),
  TestGroup("legacy_webui_extended", ["test_webui_extended.jl", "test_legacy_webui_extended.jl"], [:run_legacy_webui_extended_tests]),
]

const TEST_PROFILES = Dict{Symbol,Vector{String}}(
  :fast => ["api_smoke"],
  :webui => ["webui", "webui_extended", "webui_state_estimation"],
  :install => ["install"],
  :legacy => String[g.name for g in TEST_GROUPS if startswith(g.name, "legacy_")],
  :all => String[g.name for g in TEST_GROUPS if g.name != "install"],
)

function main()
  profile = Symbol(isempty(ARGS) ? get(ENV, "SPARLECTRA_TEST_PROFILE", "all") : ARGS[1])
  haskey(TEST_PROFILES, profile) || error("unknown profile $(profile); allowed: " * join(string.(sort(collect(keys(TEST_PROFILES)))), ", "))
  groups = [g for name in TEST_PROFILES[profile] for g in TEST_GROUPS if g.name == name]
  done = Set{String}()
  for g in groups, f in g.files
    f in done && continue
    include(f)
    push!(done, f)
  end
  @testset "SparlectraApp $(profile) profile" begin
    for (i, g) in enumerate(groups)
      run_profile_group(i, length(groups), g.name, () -> foreach(r -> Base.invokelatest(Base.invokelatest(getfield, @__MODULE__, r)), g.runners))
    end
  end
end

Base.invokelatest(main)
