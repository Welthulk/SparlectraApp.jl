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
# file: test/test_install.jl
# purpose: the installation path of a fresh checkout: start_webui.jl sets up
#          the environment of the application (which carries the library and
#          the format adapters) and compiles it on the first start, and does
#          nothing on the second. Its own profile (install): a cold compile of
#          the application in a copy of the checkout belongs before a release,
#          not into every Web UI run.

using Sparlectra
using SparlectraAdapters
using SparlectraApp
using Test

function run_install_tests()
    @testset "installation path" begin
    @testset "fresh checkout: the first start sets up the environment, the second does nothing" begin (function ()
        # a checkout without a Manifest.toml, as git clone or a release
        # download leaves it: the first start resolves, installs and
        # compiles the application and says so, the second start finds the
        # environment up to date and compiles nothing. The copy takes the
        # library and the adapters this test runs with by path ([sources]
        # added to the copy only), so the resolution stays offline and
        # deterministic also before the release of the library is
        # registered. Two child processes (a cold compile of the
        # application).
        mktempdir() do tmp
            root = SparlectraApp.SPARLECTRA_APP_ROOT
            copy_dir = joinpath(tmp, "checkout")
            for item in ("Project.toml", "start_webui.jl", "src", "tools")
                src = joinpath(root, item)
                dst = joinpath(copy_dir, item)
                mkpath(dirname(dst))
                cp(src, dst)
            end
            project = joinpath(copy_dir, "Project.toml")
            occursin("[sources]", read(project, String)) && error("the committed Project.toml of SparlectraApp carries [sources]")
            open(project, "a") do io
                println(io, "\n[sources]")
                println(io, "Sparlectra = {path = ", repr(pkgdir(Sparlectra)), "}")
                println(io, "SparlectraAdapters = {path = ", repr(pkgdir(SparlectraAdapters)), "}")
            end
            @test !isfile(joinpath(copy_dir, "Manifest.toml"))
            exe = joinpath(Sys.BINDIR, Base.julia_exename())
            env = copy(ENV)
            env["JULIA_PKG_OFFLINE"] = "true"          # resolve against the depot, no registry traffic
            env["SPARLECTRA_PRECOMPILE_WORKLOAD"] = "off"
            start(label) = begin
                io = IOBuffer()
                cmd = Cmd(`$(exe) --startup-file=no --project=$(copy_dir) $(joinpath(copy_dir, "start_webui.jl")) --env-only`; env = env, dir = copy_dir)
                ok = success(pipeline(cmd; stdout = io, stderr = io))
                text = String(take!(io))
                ok || println("      ", label, " start failed:\n", text)
                @test ok
                text
            end
            first_start = start("first")
            @test occursin("First start: setting up the application environment", first_start)
            @test occursin("The application environment is ready after", first_start)
            @test occursin("Environment check finished.", first_start)
            @test isfile(joinpath(copy_dir, "Manifest.toml"))
            second_start = start("second")
            @test occursin("Environment up to date: application.", second_start)
            @test occursin("Packages already compiled.", second_start)
            @test occursin("Environment check finished.", second_start)
            @test !occursin("First start", second_start)
        end
    end)() end
    @testset "sysimage build environment takes a checkout with another version" begin (function ()
        # The build environment is shared by all checkouts of a user. It
        # holds the application and the library developed from checkouts A
        # (0.40.1, application compat Sparlectra 0.40); the build from
        # checkouts B (0.42.0) must replace both. Developing them one at a
        # time failed with a ResolverError on the library. The checkouts are
        # stand-ins with the real names and UUIDs and only a Project.toml
        # and an empty module each, so the child resolves offline in a
        # second or two. The child runs the real develop step of
        # tools/build_sysimage.jl (dry-run include, then `_develop_checkout`
        # with the library folder as extra, as the build passes the library
        # folders of a developed Sparlectra checkout) in a temporary
        # environment; the shared build environment is never touched.
        mktempdir() do tmp
            fake_checkout(dir, version, compat) = begin
                lib = joinpath(dir, "Sparlectra")
                app = joinpath(dir, "SparlectraApp")
                mkpath(joinpath(lib, "src"))
                mkpath(joinpath(app, "src"))
                write(joinpath(lib, "src", "Sparlectra.jl"), "module Sparlectra end\n")
                write(joinpath(app, "src", "SparlectraApp.jl"), "module SparlectraApp end\n")
                write(joinpath(lib, "Project.toml"), """
                    name = "Sparlectra"
                    uuid = "31ce9bba-fd9d-44a1-b005-f5f509afda38"
                    version = "$(version)"
                    """)
                write(joinpath(app, "Project.toml"), """
                    name = "SparlectraApp"
                    uuid = "2e39659a-4f4c-4326-b34e-e3df865cea74"
                    version = "$(version)"

                    [deps]
                    Sparlectra = "31ce9bba-fd9d-44a1-b005-f5f509afda38"

                    [compat]
                    Sparlectra = "$(compat)"
                    """)
                (lib = lib, app = app)
            end
            a = fake_checkout(joinpath(tmp, "a"), "0.40.1", "0.40")
            b = fake_checkout(joinpath(tmp, "b"), "0.42.0", "0.42")
            envdir = mkpath(joinpath(tmp, "env"))
            script = joinpath(SparlectraApp.SPARLECTRA_APP_ROOT, "tools", "build_sysimage.jl")
            child = """
                using Pkg
                sandbox = Module()
                redirect_stdout(devnull) do
                    Base.include(sandbox, $(repr(script)))
                end
                Pkg.activate($(repr(envdir)); io = devnull)
                Base.invokelatest(sandbox._develop_checkout, Pkg, $(repr(a.app)); extra = [$(repr(a.lib))])
                Base.invokelatest(sandbox._develop_checkout, Pkg, $(repr(b.app)); extra = [$(repr(b.lib))])
                for (_, d) in Pkg.dependencies()
                    println("dep ", d.name, " ", d.version, " ", d.source)
                end
                """
            exe = joinpath(Sys.BINDIR, Base.julia_exename())
            env = copy(ENV)
            env["JULIA_PKG_OFFLINE"] = "true"
            env["JULIA_PKG_PRECOMPILE_AUTO"] = "0"     # never compile the stand-ins into the depot
            env["JULIA_LOAD_PATH"] = "@:@stdlib"
            env["SPARLECTRA_SYSIMAGE_DRY_RUN"] = "1"
            env["XDG_STATE_HOME"] = joinpath(tmp, "state")
            io = IOBuffer()
            cmd = Cmd(`$(exe) --startup-file=no -e $(child)`; env = env, dir = tmp)
            ok = success(pipeline(cmd; stdout = io, stderr = io))
            text = String(take!(io))
            ok || println("      develop child failed:\n", text)
            @test ok
            for name in ("Sparlectra", "SparlectraApp")
                src = name == "Sparlectra" ? b.lib : b.app
                @test occursin("dep $(name) 0.42.0 $(src)", text)
            end
        end
    end)() end
    end
end
