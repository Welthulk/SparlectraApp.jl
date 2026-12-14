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

# file: test/test_legacy_scenarios.jl
# purpose: legacy profile: the testsets of test/test_scenarios.jl that pin an earlier
#          change (an issue, a bug, a bit-identity or off-path guarantee).
#          They moved here from test/test_scenarios.jl and build their nets
#          themselves.
using Sparlectra
using Test

function run_legacy_scenarios_tests()
  @testset "scenario service sources (step 5)" begin (function ()
    # the service request picks the scenario source and screening mode: an
    # SCF case with its own scenarios block runs via file_block, an external
    # scenario JSON via external_file, and the two screening columns plus the
    # screening metadata arrive exactly when screening is active
    cfgpath = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    cfg = Sparlectra.load_sparlectra_config(cfgpath; reload = true)
    mpc = SparlectraAdapters.MatpowerIO.read_case(abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m")); legacy_compat = true)
    case = SparlectraAdapters.convert_case(MatpowerAdapter(), mpc, SparlectraAdapters.matpower_adapter_options(cfg))
    index = ScenarioIndex(case)
    branch_id = first(r.id for r in case.data.line)
    gen_id = first(id for (id, k) in index.kind_by_id if k === :generator)
    set = ScenarioSet(scenarios = [Scenario(name = "line out", ops = [PatchOp(op = :status, target = :branch, id = branch_id, value = 0.0)]), Scenario(name = "gen setpoint", ops = [PatchOp(op = :set, target = :generator, id = gen_id, field = :p, value = 10.0)])])
    case.sparlectra.scenarios = scenario_set_dict(set)
    dir = mktempdir()
    case_file = joinpath(dir, "step5_case.scf.json")
    write_scf_json(case, case_file)
    redirect_stdout(devnull) do
      res = SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_fb"), "step5_fb", "branch"; scenario_source = "file_block", screening_mode = "flag")
      d1 = SparlectraApp.to_dict(res)
      @test d1["status"] == "succeeded"
      @test d1["metadata"]["contingency_screening_mode"] == "flag"
      @test d1["metadata"]["contingency_cases_source"] == "scenario_file_block"
      @test haskey(d1["metadata"], "contingency_screened")
      csv1 = run_csv(joinpath(dir, "run_fb", "contingency_n1.csv"))
      @test csv1.header[(end-1):end] == ["screened", "screening_estimate"]
      @test length(csv1.rows) == 2
      # a requested screening the network does not allow (the shipped Q(U)
      # case carries a voltage-dependent controller) says why in run.log
      qu = abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14_qu.scf.json"))
      resqu = SparlectraApp._run_contingency_service(qu, cfgpath, joinpath(dir, "run_qu"), "step5_qu", "branch"; screening_mode = "flag")
      @test SparlectraApp.to_dict(resqu)["status"] == "succeeded"
      @test any(l -> occursin("screening: flag requested but not available: the network has voltage-dependent controllers", l), readlines(joinpath(dir, "run_qu", "run.log")))
      # external scenario JSON, screening explicitly off: classic CSV columns
      scen_file = joinpath(dir, "scenarios.json")
      write(scen_file, Sparlectra.scf_json_string(scenario_set_dict(set)))
      res2 = SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_ext"), "step5_ext", "branch"; scenario_source = "external_file", scenario_file = scen_file, screening_mode = "off")
      d2 = SparlectraApp.to_dict(res2)
      @test d2["status"] == "succeeded"
      @test d2["metadata"]["contingency_screening_mode"] == "off"
      @test d2["metadata"]["contingency_cases_source"] == "scenario_external_file"
      csv2 = readlines(joinpath(dir, "run_ext", "contingency_n1.csv"))
      # screening off: the classic columns, ending with the error column
      @test run_csv(joinpath(dir, "run_ext", "contingency_n1.csv")).header[end] == "error"
      # #456: the scenario source solves with the configured distributed
      # slack (it used to get none while run.log announced it): the same
      # scenarios with power_flow.distributed_slack on give other rows
      res2ds = SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_ext_ds"), "step5_ext_ds", "branch"; scenario_source = "external_file", scenario_file = scen_file, screening_mode = "off", config_overrides = Dict{String,Any}("power_flow.distributed_slack.enabled" => true))
      @test SparlectraApp.to_dict(res2ds)["status"] == "succeeded"
      csv2ds = readlines(joinpath(dir, "run_ext_ds", "contingency_n1.csv"))
      @test length(csv2ds) == length(csv2)
      @test csv2ds[2:end] != csv2[2:end]
      # the N-1 path honours power_flow.qlimits.* like the single run: the
      # service forwarded none of the Q-limit settings before 0.30.2, so a
      # branch N-1 of sp_case14 with every PV bus locked to PQ gave the same
      # rows as without (measured 0 of 17 rows different; with the
      # forwarding 14 of 17 differ)
      sp14 = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json")
      nb14 = length(Sparlectra.importSCF(sp14).nodeVec)
      for (sub, ov) in (("n1_plain", Dict{String,Any}()), ("n1_lock", Dict{String,Any}("power_flow.qlimits.lock_pv_to_pq_buses" => collect(1:nb14))))
        @test SparlectraApp.to_dict(SparlectraApp._run_contingency_service(sp14, cfgpath, joinpath(dir, sub), sub, "branch"; scenario_source = "n1_branches", screening_mode = "off", config_overrides = ov))["status"] == "succeeded"
      end
      csv_plain = readlines(joinpath(dir, "n1_plain", "contingency_n1.csv"))
      csv_lock = readlines(joinpath(dir, "n1_lock", "contingency_n1.csv"))
      @test length(csv_lock) == length(csv_plain)
      @test csv_lock[2:end] != csv_plain[2:end]
      # an n1 source works on any format and records itself
      res3 = SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_n1"), "step5_n1", "branch"; scenario_source = "n1_generators", screening_mode = "off")
      d3 = SparlectraApp.to_dict(res3)
      @test d3["status"] == "succeeded"
      @test d3["metadata"]["contingency_cases_source"] == "n1_generators"
      # rejections carry invalid_request
      bad = SparlectraApp.to_dict(SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_bad"), "step5_bad", "branch"; scenario_source = "bogus"))
      @test bad["reason"] == "invalid_request"
      # a CGMES delivery with an id-addressed scenario source is rejected
      # WITH the way out named (export as SCF once, then reference its ids)
      cgdir = mktempdir()
      cg = SparlectraApp.to_dict(SparlectraApp._run_contingency_service(cgdir, cfgpath, joinpath(dir, "run_cg"), "step5_cg", "branch"; scenario_source = "file_block"))
      @test cg["reason"] == "invalid_request"
      @test occursin("Export the case as SCF once", cg["message"])
      @test occursin("reference its component ids", cg["message"])
      @test occursin("n1_all", cg["message"])
      bad2 = SparlectraApp.to_dict(SparlectraApp._run_contingency_service(case_file, cfgpath, joinpath(dir, "run_bad2"), "step5_bad2", "branch"; scenario_source = "external_file"))
      @test bad2["reason"] == "invalid_request"
    end
  end)() end

  @testset "service: correlated events, pairs, display names (#355)" begin (function ()
    cfgpath = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    dir = mktempdir()
    sp14 = joinpath(dir, "sp_case14.scf.json")
    cp(abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json")), sp14)
    run(sub, ov; kw...) = redirect_stdout(devnull) do
      SparlectraApp.to_dict(SparlectraApp._run_contingency_service(sp14, cfgpath, joinpath(dir, sub), sub, "branch"; scenario_source = "n1_branches", screening_mode = "off", config_overrides = ov, kw...))
    end
    # events on: the double circuit runs next to the 17 single outages, the
    # rows carry the file names, run.log and the metadata count by kind
    d = run("ev", Dict{String,Any}("contingency.events.enabled" => true))
    @test d["status"] == "succeeded"
    @test d["metadata"]["contingency_cases_by_kind"] == Dict{String,Any}("branch" => 17, "double_circuit" => 1)
    log = read(joinpath(dir, "ev", "run.log"), String)
    @test occursin("correlated events: 1 double_circuit", log)
    csv = read(joinpath(dir, "ev", "contingency_n1.csv"), String)
    @test occursin("Ostheim_Neuwiese_1|Ostheim_Neuwiese_2", csv)
    @test occursin("DC Ostheim_110-Neuwiese_110", csv)
    # pairs: 136 pairs of 17 branches, the double-circuit pair listed once
    # (as the event); the cap stops the run before solving
    dp = run("pairs", Dict{String,Any}("contingency.events.enabled" => true, "contingency.pairs.enabled" => true))
    @test dp["metadata"]["contingency_cases_by_kind"] == Dict{String,Any}("branch" => 17, "double_circuit" => 1, "pair" => 135)
    dcap = run("cap", Dict{String,Any}("contingency.pairs.enabled" => true, "contingency.pairs.max_pairs" => 100))
    @test dcap["status"] == "failed" && dcap["reason"] == "contingency_too_many_pairs"
    @test occursin("136 pairs", dcap["message"])
    # a MATPOWER case runs plain N-1 with events switched on, and says why
    mp = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m"))
    dm = redirect_stdout(devnull) do
      SparlectraApp.to_dict(SparlectraApp._run_contingency_service(mp, cfgpath, joinpath(dir, "mp"), "mp", "branch"; scenario_source = "n1_branches", screening_mode = "off", config_overrides = Dict{String,Any}("contingency.events.enabled" => true)))
    end
    @test dm["status"] == "succeeded"
    @test occursin("correlated events and pairs: not run, they need a Sparlectra Case Format case", read(joinpath(dir, "mp", "run.log"), String))
  end)() end

  return true
end
