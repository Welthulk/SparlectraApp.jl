# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_legacy_webui_extended.jl
# purpose: legacy profile: the testsets of test/test_webui_extended.jl that pin an earlier
#          change (an issue, a bug, a bit-identity or off-path guarantee).
#          They moved here from test_webui_extended.jl; the helpers they use
#          are defined in that file, which the legacy group includes first.
using Sparlectra
using Test

function run_legacy_webui_extended_tests()
  # cut from testset: Local PowerFlow Web UI
    @testset "DC power flow mode" begin (function ()
      mktempdir() do dc_tmpdir
        dc_casefile = _write_webui_test_case(joinpath(dc_tmpdir, "case_webui_dc.m"))
        dc_config_file = joinpath(dc_tmpdir, "config_template.yaml")
        chmod(cp(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, dc_config_file), 0o644)
        dc_output_root = joinpath(dc_tmpdir, "runs")

        # the only run of solver=dc through the service: the POST terminates,
        # result.json carries the DC flag
        dc_form = _webui_test_form(dc_casefile, dc_config_file, dc_output_root)
        dc_form["power_flow_solver"] = "dc"
        dc_form["detailed_result_csv_format"] = "technical"
        dc_response = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/run", dc_form; output_root = dc_output_root)
        @test dc_response.status == 303
        dc_run_id = basename(only(header.second for header in dc_response.headers if header.first == "Location"))
        wait(SparlectraApp._POWERFLOW_WEBUI_JOBS[dc_run_id]["task"])
        dc_result = get_powerflow_result(dc_run_id)
        @test dc_result["success"]
        dc_result_json = SparlectraApp._parse_service_json(read(joinpath(dc_result["output_dir"], "result.json"), String))
        @test dc_result_json["final_outcome"]["solver"] == "dc"

        # the artifact listing of the DC run names its files; result.json downloads
        dc_artifacts = list_powerflow_artifacts(dc_run_id)
        @test any(artifact -> artifact["name"] == "result.json", dc_artifacts)
        @test any(artifact -> artifact["name"] == "bus_voltages_complex.csv", dc_artifacts)
        @test SparlectraApp.route_sparlectra_webui("GET", "/powerflow/artifact/$(dc_run_id)/result.json?download=1"; output_root = dc_output_root).status == 200

        # the bus angles of the service run match a direct rundcpf! on the
        # same case, so both paths run the same solver code
        dc_bus_csv = read(joinpath(dc_result["output_dir"], "bus_voltages_complex.csv"), String)
        dc_bus_rows = split(strip(dc_bus_csv), '\n')[2:end]
        webui_va_deg = Dict{Int,Float64}()
        for row in dc_bus_rows
          fields = split(row, ',')
          webui_va_deg[parse(Int, fields[1])] = parse(Float64, fields[5])
        end
        mpc = SparlectraAdapters.MatpowerIO.read_case(dc_casefile)
        direct_net = SparlectraAdapters.createNetFromMatPowerCase(mpc = mpc, flatstart = true)
        direct_report = rundcpf!(direct_net)
        for row in direct_report.nodes
          @test isapprox(webui_va_deg[row.bus], row.va_deg; atol = 1e-8)
        end
      end
    end)() end

  # cut from testset: Local PowerFlow Web UI (inline body and "Case file import")
    @testset "page scripts of the run form and the status page" begin (function ()
      mktempdir() do tmpdir
        case_directory = mkpath(joinpath(tmpdir, "cases"))
        output_root = joinpath(tmpdir, "runs")
        for name in ("sp_ieee14.xiidm", "sp_ieee14_sc.xiidm")
          cp(joinpath(pkgdir(SparlectraAdapters), "data", "powsybl", name), joinpath(case_directory, name))
        end
        runtime = SparlectraApp._SparlectraWebUIRuntime(nothing, case_directory, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, SparlectraApp.webui_operation_log_path(output_root), nothing, SparlectraApp.start_powerflow_run, false, false, time(), 0, nothing, IOBuffer(), ReentrantLock(), SparlectraApp._WebUIConnection())
        run_form(case) = String(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=$(case)"; output_root, runtime).body)
        # pageshow also fires on the first load, and the run form's handler
        # sets the disabled flag of every submit button. Evaluated on the
        # buttons of the rendered page (its expression translated to Julia,
        # the suite has no browser), it keeps each button the server
        # disabled (Short circuit without data, QSTS without a series) and
        # enables the others: per button the server's flag => the rule's.
        function pageshow_disabled(html)
          handler = match(r"window\.addEventListener\('pageshow', function \(\) \{\s*const form = document\.getElementById\('powerflow-run-form'\);(.*?)\n\}\);"s, html).captures[1]
          expr = match(r"b\.disabled = ([^;]*);", handler).captures[1]
          jexpr = replace(expr, r"b\.hasAttribute\('([^']*)'\)" => s"has(\"\1\")", r"b\.getAttribute\('([^']*)'\)" => s"attr(\"\1\")", "!==" => "!=", "===" => "==", r"'([^']*)'" => s"\"\1\"")
          rule = eval(Meta.parse("(has, attr) -> " * jexpr))
          states = Pair{Bool,Bool}[]
          for tag in eachmatch(r"<button class=\"powerflow-submit[^>]*>", html)
            attrs = Dict(String(a[1]) => something(a[2], "") for a in eachmatch(r"([a-z-]+)(?:=\"([^\"]*)\")?", tag.match))
            push!(states, haskey(attrs, "disabled") => Base.invokelatest(rule, k -> haskey(attrs, k), k -> get(attrs, k, nothing)))
          end
          return states
        end
        run_form_html = run_form("sp_ieee14.xiidm")
        gated = pageshow_disabled(run_form_html)
        # neither short-circuit data nor a series: Short circuit and QSTS
        @test count(first, gated) == 2 && all(p -> last(p) == first(p), gated)
        # with short-circuit data only QSTS stays disabled
        sc_gated = pageshow_disabled(run_form("sp_ieee14_sc.xiidm"))
        @test count(first, sc_gated) == 1 && all(p -> last(p) == first(p), sc_gated)

        # Diagnose is a second named submit button, and the form disables
        # its buttons while it submits. A disabled submitter is dropped from
        # the form data, so the page copies the submitter's name and value
        # into a hidden input first (without it Diagnose silently ran a
        # normal power flow)
        @test occursin("type=\"submit\" name=\"diagnose_mode\" value=\"true\"", run_form_html)
        @test occursin("const copySubmitterValue = function (submitter)", run_form_html)

        # Terminal pages must be reached via a REAL reload, never by swapping the
        # fetched <main> in place: scripts inside a DOMParser-imported node are
        # inert per the HTML spec, so a swapped-in final page renders with dead
        # JS (reported as: case-combobox arrow only works after typing + Enter,
        # i.e. after the first forced navigation).
        active_result_html = SparlectraApp.render_powerflow_result(Dict("run_id" => "reload-run", "status" => "running"))
        @test occursin("newMain.hasAttribute('data-refresh-url')", active_result_html)
        @test occursin("window.location.reload()", active_result_html)
      end
    end)() end

  return true
end
