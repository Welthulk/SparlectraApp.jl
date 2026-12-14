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

# file: test/test_legacy_launcher.jl
# purpose: legacy profile: the testsets that pin earlier changes of the start
#          launcher (tools/sysimage_launcher.jl): the environment check before
#          the sysimage question and the order of the repair. They came with
#          the launcher from the legacy group of the Sparlectra suite.
using SparlectraApp
using Test

function run_legacy_launcher_tests()

        @testset "the environment is checked before the sysimage question" begin (function ()
            # Regression (Windows 11). A checkout carried a Manifest.toml
            # from before AnalyticLoadFlow became a required dependency. The start
            # asked whether to build a sysimage FIRST, the user declined, and only
            # then did `using Sparlectra` fail with a KeyError deep in
            # Base.Precompilation. Answering yes would have been worse: the build
            # works in the separate @sparlectra-sysimage-build environment and would
            # have spent eleven minutes before the checkout's own manifest turned
            # out to be the problem.
            #
            # unresolved_dependencies answers that from two TOML reads, with no
            # package load, which is what lets it run before the question.
            launcher = Module(:LauncherEnvCheck)
            Base.include(launcher, joinpath(SparlectraApp.SPARLECTRA_APP_ROOT, "tools", "sysimage_launcher.jl"))
            # Base.invokelatest also for the binding: Julia 1.12+ warns (and a later
            # version errors) on reading a global defined in this same top-level
            # expression by the include above
            SL = Base.invokelatest(getfield, launcher, :SysimageLauncher)
            unresolved(dir) = Base.invokelatest(Base.invokelatest(getfield, SL, :unresolved_dependencies), dir)

            # the environment this suite runs in is resolvable, so the check
            # stays silent
            @test isempty(unresolved(dirname(Base.active_project())))

            mktempdir() do dir
                json = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
                toml = "fa267f1f-6049-4f14-aa54-33bafae1ed76"
                # a manifest that predates a dependency: exactly the reported case
                stale = joinpath(dir, "stale")
                mkpath(stale)
                write(joinpath(stale, "Project.toml"), "[deps]\nJSON = \"$(json)\"\nTOML = \"$(toml)\"\n")
                write(joinpath(stale, "Manifest.toml"), "julia_version = \"$(VERSION)\"\nmanifest_format = \"2.0\"\n\n[deps]\n[[deps.TOML]]\nuuid = \"$(toml)\"\n")
                @test unresolved(stale) == ["JSON"]

                # a fresh checkout has no manifest at all
                fresh = joinpath(dir, "fresh")
                mkpath(fresh)
                write(joinpath(fresh, "Project.toml"), "[deps]\nJSON = \"$(json)\"\n")
                @test unresolved(fresh) == ["<no Manifest.toml>"]

                # a complete manifest is silent
                good = joinpath(dir, "good")
                mkpath(good)
                write(joinpath(good, "Project.toml"), "[deps]\nTOML = \"$(toml)\"\n")
                write(joinpath(good, "Manifest.toml"), "julia_version = \"$(VERSION)\"\nmanifest_format = \"2.0\"\n\n[deps]\n[[deps.TOML]]\nuuid = \"$(toml)\"\n")
                @test isempty(unresolved(good))

                # a manifest version below the compat bound: AnalyticLoadFlow
                # 0.9.14 against compat "0.9.15"
                alf = "19ecf91d-4042-490c-adc1-7fb0fdb392c0"
                old_version = joinpath(dir, "old_version")
                mkpath(old_version)
                write(joinpath(old_version, "Project.toml"), "[deps]\nAnalyticLoadFlow = \"$(alf)\"\nTOML = \"$(toml)\"\n\n[compat]\nAnalyticLoadFlow = \"0.9.15\"\n")
                write(joinpath(old_version, "Manifest.toml"), "julia_version = \"$(VERSION)\"\nmanifest_format = \"2.0\"\n\n[deps]\n[[deps.AnalyticLoadFlow]]\nuuid = \"$(alf)\"\nversion = \"0.9.14\"\n\n[[deps.TOML]]\nuuid = \"$(toml)\"\n")
                @test unresolved(old_version) == ["AnalyticLoadFlow 0.9.14 < 0.9.15"]
                write(joinpath(old_version, "Manifest.toml"), "julia_version = \"$(VERSION)\"\nmanifest_format = \"2.0\"\n\n[deps]\n[[deps.AnalyticLoadFlow]]\nuuid = \"$(alf)\"\nversion = \"0.9.15\"\n\n[[deps.TOML]]\nuuid = \"$(toml)\"\n")
                @test isempty(unresolved(old_version))
                bound(spec) = Base.invokelatest(Base.invokelatest(getfield, SL, :compat_lower_bound), spec)
                @test bound("0.9.15") == v"0.9.15"
                @test bound("^0.9.15") == v"0.9.15"
                @test bound("~1.2") == v"1.2.0"
                @test bound("=0.9.15") == v"0.9.15"
                @test bound("0.9.15, 0.10") == v"0.9.15"
                @test bound("") === nothing
                @test bound(">= 0.9") === nothing
                @test bound("0.9 - 0.10") === nothing

                # an unreadable manifest counts as unresolved, not as fine: the
                # environment cannot be trusted either way
                broken = joinpath(dir, "broken")
                mkpath(broken)
                write(joinpath(broken, "Project.toml"), "[deps]\n")
                write(joinpath(broken, "Manifest.toml"), "kaputt = [[[")
                broken_result = redirect_stdout(devnull) do
                    unresolved(broken)
                end
                @test length(broken_result) == 1
                @test occursin("unreadable", broken_result[1])
            end
        end)() end

        @testset "the repair resolves before it instantiates" begin (function ()
            # Regression (Windows 11). A checkout carried a Manifest.toml
            # from before AnalyticLoadFlow became a required dependency. `using
            # Sparlectra` failed with a KeyError deep in Base.Precompilation, the
            # recovery block caught it and ran Pkg.instantiate, and instantiate
            # cannot add a package the manifest never mentioned: it failed with
            # "AnalyticLoadFlow is a direct dependency, but does not appear in the
            # manifest ... run Pkg.resolve()". One unhelpful error became another.
            #
            # Verified in a throwaway environment: instantiate alone reproduces that
            # message, resolve followed by instantiate succeeds. The order is what
            # this test guards, and a text check is the honest tool for it: the
            # recovery lives at the top level of a script, which cannot be called
            # without starting a Web UI.
            script = read(joinpath(SparlectraApp.SPARLECTRA_APP_ROOT, "tools", "sysimage_launcher.jl"), String)
            resolve_at = findfirst("pkgm.resolve", script)
            instantiate_at = findfirst("pkgm.instantiate", script)
            @test resolve_at !== nothing
            @test instantiate_at !== nothing
            @test first(resolve_at) < first(instantiate_at)
            # a manifest version below the compat bound is updated BEFORE the
            # resolve: resolve keeps manifest versions as explicit requirements
            # and fails as unsatisfiable on such a manifest
            update_at = findfirst("pkgm.update", script)
            @test update_at !== nothing
            @test first(update_at) < first(resolve_at)
            launcher = Module(:LauncherRepairCheck)
            Base.include(launcher, joinpath(SparlectraApp.SPARLECTRA_APP_ROOT, "tools", "sysimage_launcher.jl"))
            SL = Base.invokelatest(getfield, launcher, :SysimageLauncher)
            outdated(list) = Base.invokelatest(Base.invokelatest(getfield, SL, :outdated_dependencies), list)
            @test outdated(["AnalyticLoadFlow 0.9.14 < 0.9.15", "JSON", "<no Manifest.toml>"]) == ["AnalyticLoadFlow"]
            @test isempty(outdated(String[]))
        end)() end

  return true
end
