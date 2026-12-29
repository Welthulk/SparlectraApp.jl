# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_remedial_actions.jl
# purpose: remedial actions of a scenarios block: the service tries them after
#          the outages and writes remedial_actions.csv, the result page shows
#          them, and the scenario editor keeps them in the file
using Sparlectra
using Test

function run_remedial_actions_tests()
  @testset "remedial actions of a scenarios block" begin (function ()
    root = mktempdir()
    casedir = joinpath(root, "cases")
    mkpath(casedir)
    path = joinpath(casedir, "sp_case60.scf.json")
    SparlectraApp._webui_user_copy!(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case60.scf.json"), path)
    case = Sparlectra.read_scf_json(path)
    index = Sparlectra.ScenarioIndex(case)
    tap = component_id(index, "Waldhof_110_20")
    line(name) = Scenario(name = name, ops = [PatchOp(op = :status, target = :branch, id = component_id(index, name), value = 0.0)])
    actions = [RemedialAction("tap at Waldhof", [PatchOp(op = :set, target = :transformer, id = tap, field = :tap_pos, value = 6.0)])]
    outages = [line("Westtal_Nordsee"), line("Ostdorf_Westtal"), line("Oberfeld_Bornried")]
    case.sparlectra.scenarios = scenario_set_dict(ScenarioSet(scenarios = outages, events = [:busbars], actions = actions))
    write_scf_json(case, path)
    config = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    request = Dict{String,Any}("casefile" => path, "config_file" => config, "output_root" => root, "contingency_mode" => true, "contingency_kind" => "branch", "scenario_source" => "file_block", "screening_mode" => "off")
    # the callback goes into this run only, the later ones merge into request
    phases = String[]
    watched = merge(request, Dict{String,Any}("phase_callback" => p -> push!(phases, String(p))))
    run = redirect_stdout(() -> SparlectraApp.start_powerflow_run(watched), devnull)
    @test run["status"] == "succeeded"
    @test filter(p -> p in ("running_scenarios", "trying_remedial_actions", "writing_artifacts"), phases) == ["running_scenarios", "trying_remedial_actions", "writing_artifacts"]
    @test run["metadata"]["remedial_violated"] >= 2 && run["metadata"]["remedial_remedied"] >= 1
    @test occursin("remedial action found for", run["message"])
    csv = run_csv(joinpath(root, run["run_id"], "remedial_actions.csv"))
    row(name) = only(r for r in csv.rows if r[1] == name)
    @test row("Westtal_Nordsee")[3:4] == ["remedied", "tap at Waldhof"]
    @test row("Ostdorf_Westtal")[3:4] == ["not_remedied", "tap at Waldhof"]
    @test row("Oberfeld_Bornried")[3:4] == ["not_needed", ""]
    log = read(joinpath(root, run["run_id"], "run.log"), String)
    @test occursin("Remedial actions: ", log) && occursin("Artifacts: contingency_n1.csv, remedial_actions.csv", log)
    rt = SparlectraApp._SparlectraWebUIRuntime(nothing, casedir, config, SparlectraApp.webui_operation_log_path(root), nothing, SparlectraApp.start_powerflow_run, false, false, time(), 0, nothing, IOBuffer(), ReentrantLock(), SparlectraApp._WebUIConnection())
    get_page(url) = String(SparlectraApp.route_sparlectra_webui("GET", url; output_root = root, runtime = rt).body)
    page = get_page("/powerflow/result/$(run["run_id"])")
    @test occursin("<h2>Remedial actions</h2>", page) && occursin("tap at Waldhof (not enough)", page)
    @test occursin("/remedial_actions.csv\">", page)
    # a run of the file block is titled as scenarios, and without screening
    # its result table has no screened column
    @test occursin("Scenarios result", page) && occursin("<th>severity</th>", page)
    @test !occursin("<th>screened</th>", page)
    # an outage without a violation is left out of this table
    table = match(r"remedial-table.*?</section>"s, page).match
    @test occursin("Westtal_Nordsee", table) && !occursin("Oberfeld_Bornried", table)
    # the trials count from zero, after the outages
    job = Dict{String,Any}("status" => "running")
    SparlectraApp._update_webui_job_progress!(job, 4, 4, "scenarios")
    @test occursin("Scenarios: 4 / 4 scenarios", last(SparlectraApp._webui_batch_progress_card(job)))
    SparlectraApp._update_webui_job_phase!(job, "trying_remedial_actions")
    @test SparlectraApp._webui_batch_progress_card(job) === nothing
    SparlectraApp._update_webui_job_progress!(job, 1, 3, "scenarios")
    @test occursin("Remedial actions: 1 / 3 trials", last(SparlectraApp._webui_batch_progress_card(job)))

    # an export and a copy keep scenarios and actions, on the ids of the new file
    post(url, f) = SparlectraApp.route_sparlectra_webui("POST", url, f; output_root = root, runtime = rt)
    post("/powerflow/export-scf", Dict{String,Any}("casefile" => "sp_case60.scf.json", "config_file" => config))
    post("/powerflow/case/save-as", Dict{String,Any}("casefile" => "sp_case60.scf.json", "config_file" => config, "save_as_name" => "copy60"))
    for name in ("sp_case60.scf.json", "copy60.scf.json")
      written = Sparlectra.read_scf_json(joinpath(casedir, name))
      ids, set = Sparlectra.ScenarioIndex(written), scf_case_scenarios(written)
      @test [s.name for s in set.scenarios] == [s.name for s in outages] && set.events == [:busbars]
      @test [ids.name_by_id[only(s.ops).id] for s in set.scenarios] == [s.name for s in outages]
      op = only(only(set.actions).ops)
      @test (ids.name_by_id[op.id], op.target, op.field, op.value) == ("Waldhof_110_20", :transformer, :tap_pos, 6.0)
    end
    again = redirect_stdout(() -> SparlectraApp.start_powerflow_run(merge(request, Dict{String,Any}("casefile" => joinpath(casedir, "copy60.scf.json")))), devnull)
    @test (again["metadata"]["remedial_violated"], again["metadata"]["remedial_remedied"]) == (run["metadata"]["remedial_violated"], run["metadata"]["remedial_remedied"])
    # an element without a counterpart is named instead of written wrongly
    source = Sparlectra.read_scf_json(joinpath(casedir, "copy60.scf.json"))
    lost = ScenarioSet(scenarios = [Scenario(name = "x", ops = [PatchOp(op = :status, target = :branch, id = 999999, value = 0.0)])])
    @test_throws "component 999999" SparlectraApp._webui_translated_scenarios(lost, source, source)
    index = Sparlectra.ScenarioIndex(Sparlectra.read_scf_json(path))

    # a generated N-1 list has no actions, so it has no such table and file
    plain = redirect_stdout(() -> SparlectraApp.start_powerflow_run(merge(request, Dict{String,Any}("scenario_source" => "n1_generators"))), devnull)
    @test plain["status"] == "succeeded"
    @test plain["metadata"]["contingency_cases_source"] == "n1_generators"
    @test !isfile(joinpath(root, plain["run_id"], "remedial_actions.csv")) && !haskey(plain["metadata"], "remedial_violated")
    @test !occursin("<h2>Remedial actions</h2>", get_page("/powerflow/result/$(plain["run_id"])"))

    # the editor names the actions; saving and deleting a scenario keeps them
    # and the event classes of the file
    kept() = (s = scf_case_scenarios(Sparlectra.read_scf_json(path)); ([a.name for a in s.actions], s.events, [x.name for x in s.scenarios]))
    @test occursin("tried on every outage with a violation or load to supply again: tap at Waldhof", get_page("/powerflow/scenarios?case=sp_case60.scf.json"))
    form = Dict{String,Any}("casefile" => "sp_case60.scf.json", "original_name" => "", "scenario_name" => "new", "scenario_weight" => "1.0", "op_op" => ["status"], "op_target" => ["branch"],
      "op_component" => [string(component_id(index, "Oberfeld_Bornried"))], "op_field" => [""], "op_value" => ["0"], "op_factor" => [""])
    post("/powerflow/scenarios/save", form)
    names = [s.name for s in outages]
    @test kept() == (["tap at Waldhof"], [:busbars], [names; "new"])
    for n in [names; "new"]
      post("/powerflow/scenarios/delete", Dict{String,Any}("casefile" => "sp_case60.scf.json", "scenario" => n))
    end
    @test kept() == (["tap at Waldhof"], [:busbars], String[])
    return nothing
  end)() end
  return true
end
