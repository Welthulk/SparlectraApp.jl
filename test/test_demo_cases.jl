# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_demo_cases.jl
# purpose: the Web UI offers every shipped demo case in the order of the
#          numbers, finds each by its name and stages a case with its
#          sidecars. The runs of the cases are in test/test_demo_cases.jl of
#          Sparlectra.

function run_demo_case_tests()
  @testset "Shipped demo cases" begin (function ()
    # the shipped cases load through the Web
    # UI. The chooser offers them without any cache copy, and the run path
    # stages a bundled case into the cache WITH its sidecars (the per-case
    # config carries the machine-neutrality pin, so losing it on the copy
    # would silently undo that guarantee).
    @testset "shipped cases load through the Web UI" begin (function ()
      app_root = normpath(pkgdir(Sparlectra))
      offered = SparlectraApp._webui_bundled_case_options(app_root)
      # the test networks of the packages are no cases to choose
      @test !any(startswith(name, "feeder3") || startswith(name, "case14_zeng") || startswith(name, "four_substations") for name in offered)
      @test !("README.md" in offered)
      # every case file of the shipped folders is offered, in the order of
      # the numbers, and the Case page lists them under their own heading
      adapters = joinpath(pkgdir(SparlectraApp.SparlectraAdapters), "data")
      folders = [(joinpath(app_root, "data", "scf"), ".scf.json"), (joinpath(app_root, "data", "qsts"), ".qsts.zip"), (joinpath(adapters, "mpower"), ".m"), (joinpath(adapters, "powsybl"), ".xiidm"), (joinpath(adapters, "ucte_demo"), ".uct"), (joinpath(adapters, "dtf_demo"), ".DAT")]
      shipped = [f for (dir, ending) in folders for f in readdir(dir) if endswith(f, ending) && !startswith(f, "warmup_")]
      append!(shipped, string.(readdir(joinpath(adapters, "cgmes_demo")), "_cgmes.zip"))
      @test issubset(shipped, offered) && length(shipped) > 20
      @test findfirst(==("sp_case60.scf.json"), offered) < findfirst(==("sp_case118.scf.json"), offered) < findfirst(==("sp_case188.scf.json"), offered)
      mktempdir() do folder
        write(joinpath(folder, "own.m"), "function mpc = own\n")
        page = SparlectraApp.render_case_page(; application_root = app_root, case_directory = folder)
        at(name) = first(findfirst("data-case-option=\"$(name)\"", page))
        @test all(at(name) < at("own.m") for name in shipped)
        # every offered name is found by the run
        @test all(SparlectraApp._webui_locate_case(name, folder; application_root = app_root)[1] !== nothing for name in shipped)
      end
      cache = mktempdir()
      ctx = SparlectraApp._webui_case_context(; application_root = app_root, case_directory = cache)
      @test "sp_case14.scf.json" in ctx.casefiles
      staged = SparlectraApp._webui_stage_bundled_case!(app_root, cache, "sp_case14.scf.json")
      @test staged == joinpath(cache, "sp_case14.scf.json")
      @test isfile(staged)
      @test isfile(joinpath(cache, "sp_case14.config.yaml"))
      @test isfile(joinpath(cache, "sp_case14.measurements.csv"))
      # BOTH measurement variants travel: without the baddata twin the
      # diagnostics demo would die with a file error instead of a message
      @test isfile(joinpath(cache, "sp_case14.measurements.baddata.csv"))
    end)() end
  end)() end
end
