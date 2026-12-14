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

# file: test/test_scf.jl
# purpose: Sparlectra Case Format writer (issue #342, stage 1): deterministic
#          ids and byte-identical repeat exports, SI unit conversion against
#          hand-computed references, PGM subset shape, the namespaced
#          sparlectra block (roles, tap cascade, extra names, measurements),
#          the FACTS base-impedance guard, and the Web UI export route

# the shared capture helper needs both stdlibs when this file runs standalone
using Logging
# the Web UI export test packs a shipped CGMES delivery into a zip, the form
# the case directory holds it in
import ZipArchives

# the fixture comparison lives with the demo-case tests, so both use one rule
isdefined(@__MODULE__, :scf_roundtrip_field_diffs) || include("test_scf_support.jl")
# the synthetic CGMES deliveries with tap changers (estimation round trip)
isdefined(@__MODULE__, :_cgmes_synth_tapside_dir) || include(joinpath(pkgdir(SparlectraAdapters), "test", "cgmes_synth3w_fixture.jl"))

# warmup_casePST.m is TRACKED and lives in the checkout; anything else has to
# come from SPARLECTRA_LARGE_CASES_DIR, so a caller passing another name gates
# on large_case_path first
function _scf_test_net(name::AbstractString = "warmup_casePST.m")
  cfg = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
  path = name == "warmup_casePST.m" ? abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", name)) : large_case_path(name)
  path === nothing && error(string("_scf_test_net: ", name, " is not in the large-case directory; gate on large_case_path before calling"))
  return SparlectraApp._se_import_case_net(path, cfg)
end

function run_scf_tests()

  @testset "studies run from the case file" begin (function ()
    # the point of carrying a study is that a run executes it: the case list
    # and the short-circuit study come out of the file, not out of the request
    net = _scf_test_net()
    d = mktempdir()
    cfg = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    # 0.40.0: the study is the case file's scenarios block, run through the
    # file_block source; a two-outage scenario runs as one event instead of
    # being refused
    base_file = exportSCF(net; file = joinpath(d, "cont.scf.json"))
    scase = read_scf_json(base_file)
    idx = ScenarioIndex(scase)
    ids = Sparlectra.scf_id_map(net)
    b1, b2 = ids.branch[1], ids.branch[2]
    n1, n2 = getCompName(net.branchVec[1].comp), getCompName(net.branchVec[2].comp)
    out(id) = PatchOp(op = :status, target = idx.kind_by_id[id], id = id, value = 0.0)
    set = ScenarioSet(scenarios = [
      Scenario(name = "loss of $(n1)", weight = 2.5, ops = [out(b1)]),
      Scenario(name = "loss of $(n2)", ops = [out(b2)]),
      Scenario(name = "common mode", ops = [out(b1), out(b2)]),
    ])
    scase.sparlectra.scenarios = scenario_set_dict(set)
    f = write_scf_json(scase, base_file)
    res = redirect_stdout(devnull) do
      SparlectraApp._run_contingency_service(f, cfg, joinpath(d, "run_explicit"), "scf_ct", "branch"; scenario_source = "file_block")
    end
    md = SparlectraApp.to_dict(res)["metadata"]
    @test SparlectraApp.to_dict(res)["status"] == "succeeded"
    @test md["contingency_cases_source"] == "scenario_file_block"
    @test md["contingency_cases"] == 3                       # the file's list, not every branch
    # N-1 names the system frequency like a power-flow run: the export wrote
    # the line charging as c1 in farad together with meta.f_nom
    @test md["frequency_source"] == "case_file"
    @test count(==("System frequency: " * md["frequency_line"]), eachline(joinpath(d, "run_explicit", "run.log"))) == 1
    csv_text = read(joinpath(d, "run_explicit", "contingency_n1.csv"), String)
    @test occursin("loss of $(n1)", csv_text)
    @test occursin("common mode", csv_text)

    # A case file that carries its own configuration is loaded through the
    # API config path, and the service entry points take AbstractString: a
    # config path arriving as a SubString (a split request field) must not
    # end the run with a MethodError, which is how an N-1 on an exported
    # case failed in the Web UI.
    with_cfg = exportSCF(net; file = joinpath(d, "withcfg.scf.json"))
    Sparlectra.write_case_config(with_cfg, Dict{String,Any}("power_flow.mode" => "auto"))
    sub_cfg = split(string(cfg, "|marker"), "|")[1]
    @test sub_cfg isa SubString{String}
    res_sub = redirect_stdout(devnull) do
      SparlectraApp._run_contingency_service(with_cfg, sub_cfg, joinpath(d, "run_subcfg"), "scf_sub", "branch")
    end
    d_sub = SparlectraApp.to_dict(res_sub)
    @test d_sub["status"] == "succeeded"
    @test d_sub["metadata"]["contingency_cases"] > 0
    # the case configuration file's settings reached the run (the file is
    # nested YAML with the case-scope header)
    cc_text = read(Sparlectra.case_config_path(with_cfg), String)
    @test occursin("scope: case", cc_text)
    @test occursin("mode: auto", cc_text)
    res_sub_sc = redirect_stdout(devnull) do
      SparlectraApp._run_short_circuit_service(with_cfg, sub_cfg, joinpath(d, "run_subsc"), "scf_subsc")
    end
    # no sources in a MATPOWER-derived case: the reason must be the DATA,
    # never a type error
    @test SparlectraApp.to_dict(res_sub_sc)["reason"] == "short_circuit_data_missing"

    # State estimation runs on a case file, and the measurements come WITH
    # the model: no separate CSV has to exist for it (that combination was
    # rejected outright before, with "needs a MATPOWER or CGMES case").
    se_net = _scf_test_net()
    Sparlectra.readMeasurementTable!(se_net; file = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.measurements.csv")), zero_injection = false)
    se_case = exportSCF(se_net; file = joinpath(d, "se_case.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
    @test !isempty(importSCF(se_case).measurements)
    # the service's SE run advises on the topology of these small sets by
    # design; the advisory is captured, anything else that warns fails.
    # Tap estimation is on by default (state_estimation.tap_estimation.enabled)
    # and releases the PST of this case; its fixation notice warns when the
    # rise exceeds the 95 % quantile (five runs of this testset, J 877 to
    # 1066 before the fixation)
    se_quiet(f) = run_with_expected_warnings(() -> redirect_stdout(f, devnull), (r"topology precheck reported", r"runse!: tap fixation J"))
    res_se = se_quiet() do
      SparlectraApp._run_state_estimation_service(se_case, cfg, joinpath(d, "run_se"), "scf_se", joinpath(d, "no_such_set.csv"))
    end
    d_se = SparlectraApp.to_dict(res_se)
    @test d_se["status"] == "succeeded"
    @test d_se["metadata"]["se_measurement_rows"] == length(importSCF(se_case).measurements)
    # the run writes its own measurement artifact, so it stays reproducible
    @test isfile(joinpath(d, "run_se", "measurements.csv"))
    @test occursin("from the case file", read(joinpath(d, "run_se", "run.log"), String))
    # phase timing, same file the power-flow path writes: without it a slow
    # estimation can only be guessed at (the topology precheck once cost
    # 45 s of a 55 s run on a 25000-bus net and nothing in the run
    # directory showed it). The precheck needs its own line.
    se_perf = joinpath(d, "run_se", "performance.log")
    @test isfile(se_perf)
    se_perf_text = read(se_perf, String)
    @test occursin("topology_precheck:", se_perf_text)
    @test occursin("state_estimation:", se_perf_text)
    @test occursin("total_service:", se_perf_text)
    @test length(d_se["metadata"]["service_phase_timings"]) >= 6
    # The set's provenance travels WITH the case: whether the values carry
    # noise, the per-row truth values, and the tap deviations the generator
    # applied. Losing those made an SCF run silently drop the tap warning
    # and the measured-vs-truth delta file that a CSV run produces.
    prov_set = joinpath(d, "prov.measurements.csv")
    writeMeasurementTable(prov_set, Sparlectra._measurement_table_from_measurements(se_net, se_net.measurements, nameMeasurementKeys(se_net)).rows; comments = String[
      "case: se_case.scf.json", "generator: v2", "seed: 7",
      "noise: gaussian (sigma U 0.5%, P 1%, Q 1% of reading)",
      "sparlectra-taps v1",
      "branch,mrid,name,from_bus,to_bus,neutral_ratio,step,electrical_step,fixed_step,transferred_step,generation_deviation_steps",
      "2,,T1,B1,B2,1.0,0.01,1.5,2,0,2.0",
      string("truth_value,", se_net.measurements[1].id, ",", repr(se_net.measurements[1].value + 0.01)),
    ])
    prov = SparlectraApp._webui_measurement_set_provenance(prov_set)
    @test prov["noise"] == true
    @test prov["seed"] == 7
    @test length(prov["tap_deviations"]) == 1
    @test prov["tap_deviations"][1]["branch"] == 2
    @test prov["tap_deviations"][1]["steps"] == 2.0
    @test length(prov["truth_values"]) == 1
    prov_case = exportSCF(se_net; file = joinpath(d, "prov_case.scf.json"), source_reference = "warmup_casePST.m",
      intended_calculations = String["power_flow", "state_estimation"], measurement_provenance = prov)
    back = Sparlectra._scf_measurement_provenance(prov_case)
    @test back["noise"] == true
    @test back["tap_deviations"][1]["steps"] == 2.0
    @test length(back["truth_values"]) == 1
    @test Sparlectra._scf_source_reference(prov_case) == "warmup_casePST.m"
    res_prov = se_quiet() do
      SparlectraApp._run_state_estimation_service(prov_case, cfg, joinpath(d, "run_prov"), "scf_prov", joinpath(d, "no_such_set.csv"))
    end
    @test SparlectraApp.to_dict(res_prov)["status"] == "succeeded"
    # the deviation reaches the run, and the truth value reaches the deltas
    @test occursin("documents a tap deviation", read(joinpath(d, "run_prov", "run.log"), String))
    @test isfile(joinpath(d, "run_prov", "se_deltas.csv"))
    @test count(row -> first(row) == "meas", run_csv(joinpath(d, "run_prov", "se_deltas.csv")).rows) == 1
    # the headline leads with J/dof: a bare J grows with the row count and
    # reads as an alarm where J/dof says the set is healthy
    @test occursin("J/dof = ", SparlectraApp.to_dict(res_prov)["message"])

    # A set that measures the same quantity twice is the signature of a
    # corrupted file: it inflates J without any single residual looking
    # wrong, so the run has to name it instead of estimating from it.
    second_reading = [Sparlectra.Measurement(typ = m.typ, value = m.value * 1.05, sigma = m.sigma, busIdx = m.busIdx,
      branchIdx = m.branchIdx, direction = m.direction, linkIdx = m.linkIdx, id = m.id * "_b") for m in se_net.measurements]
    doubled = vcat(collect(se_net.measurements), second_reading)
    @test sum(values(Sparlectra._duplicate_measured_quantities(doubled))) == length(se_net.measurements)
    @test isempty(Sparlectra._duplicate_measured_quantities(se_net.measurements))
    dbl_net = _scf_test_net()
    append!(dbl_net.measurements, doubled)
    dbl_case = exportSCF(dbl_net; file = joinpath(d, "dbl.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
    # a second reading at one location is legal (redundant transducers) and
    # must survive the file: keying sensors by location alone silently kept
    # only the last reading, which lost half the set without a word
    dbl_back = importSCF(dbl_case)
    @test length(dbl_back.measurements) == length(doubled)
    @test sort([m.id for m in dbl_back.measurements]) == sort([m.id for m in doubled])
    @test sort([m.value for m in dbl_back.measurements]) == sort([m.value for m in doubled])
    res_dbl = se_quiet() do
      SparlectraApp._run_state_estimation_service(dbl_case, cfg, joinpath(d, "run_dbl"), "scf_dbl", joinpath(d, "no_such_set.csv"))
    end
    d_dbl = SparlectraApp.to_dict(res_dbl)
    @test d_dbl["metadata"]["se_duplicate_rows"] == length(se_net.measurements)
    @test occursin("repeat an already measured quantity", d_dbl["message"])

    # a case file WITHOUT measurements says what is missing instead of
    # failing on a file that was never there
    plain_case = exportSCF(_scf_test_net(); file = joinpath(d, "plain_case.scf.json"))
    res_none = se_quiet() do
      SparlectraApp._run_state_estimation_service(plain_case, cfg, joinpath(d, "run_se_none"), "scf_se_none", joinpath(d, "no_such_set.csv"))
    end
    d_none = SparlectraApp.to_dict(res_none)
    @test d_none["reason"] == "invalid_measurements"
    @test occursin("carries no measurements", d_none["message"])

    # short circuit: a case file WITHOUT sources says so instead of
    # reporting a zero-current network
    f0 = exportSCF(net; file = joinpath(d, "nosrc.scf.json"), short_circuit = Dict{String,Any}("case" => "max"))
    res0 = redirect_stdout(devnull) do
      SparlectraApp._run_short_circuit_service(f0, cfg, joinpath(d, "run_sc0"), "scf_sc0")
    end
    @test SparlectraApp.to_dict(res0)["reason"] == "short_circuit_data_missing"

    # ... and one WITH sources runs the study the file defines
    scnet = Net(name = "scstudy", baseMVA = 100.0)
    addBus!(net = scnet, busName = "A", vn_kV = 110.0)
    addBus!(net = scnet, busName = "B", vn_kV = 110.0)
    addPIModelACLine!(net = scnet, fromBus = "A", toBus = "B", r_pu = 0.01, x_pu = 0.05, b_pu = 0.0, status = 1)
    addProsumer!(net = scnet, busName = "A", type = "ExternalNetworkInjection", referencePri = "A", vm_pu = 1.0, va_deg = 0.0)
    addProsumer!(net = scnet, busName = "B", type = "ENERGYCONSUMER", p = 20.0, q = 5.0)
    addExternalGrid!(net = scnet, busName = "A", sk_max_MVA = 5000.0, sk_min_MVA = 3000.0, rx_max = 0.1, rx_min = 0.1)
    scids = Sparlectra.scf_id_map(scnet)
    study = Dict{String,Any}("case" => "min", "c_factor" => 0.95, "sweep" => "explicit", "buses" => Any[scids.node[2]])
    fsc = exportSCF(scnet; file = joinpath(d, "sc.scf.json"), short_circuit = study)
    # the source data survives the round trip, which is what makes the run possible
    @test length(importSCF(fsc).sc_sources.external_network_injections) == 1
    # the technical side of the format comparison below: `auto` follows the
    # locale, so this run pins the portable one (a German desktop would give
    # excel_de and the comparison would test excel_de against itself)
    res_sc = withenv("LC_ALL" => "C.UTF-8") do
      redirect_stdout(devnull) do
        SparlectraApp._run_short_circuit_service(fsc, cfg, joinpath(d, "run_sc"), "scf_sc")
      end
    end
    dsc = SparlectraApp.to_dict(res_sc)
    @test dsc["status"] == "succeeded"
    msc = dsc["metadata"]
    @test msc["input_format_detected"] == "scf"
    @test msc["sc_study_from_case_file"] == true
    @test msc["sc_case_selected"] == "min"                   # the file picks the headline case
    @test msc["sc_c_factor"] == 0.95                         # ... and the c-factor, config being at its default
    @test msc["sc_case_rows"] == 1                           # explicit sweep: only the listed bus
    @test msc["sc_worst_bus"] == "B"
    @test isfile(joinpath(d, "run_sc", "short_circuit_max.csv"))
    @test isfile(joinpath(d, "run_sc", "short_circuit_min.csv"))
    sclog = read(joinpath(d, "run_sc", "run.log"), String)
    @test occursin("from the case file", sclog)
    # issue #376 follow-up: the short-circuit CSVs follow output.csv_format
    # like every other CSV artifact of a run. Default (technical): comma
    # delimiter, dot decimal. excel_de (machine-scope key, so it comes from
    # the general configuration file): semicolon delimiter, decimal comma.
    sc_default_lines = readlines(joinpath(d, "run_sc", "short_circuit_max.csv"))
    @test sc_default_lines[1] == "bus,vn_kV,island,status,c,zk_ohm,rx_ratio,ik_kA,sk_MVA,kappa,ip_kA,flagged,reasons,lower_bound"
    @test !occursin(';', sc_default_lines[2])
    cfg_de = joinpath(d, "config_excel_de.yaml")
    cp(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, cfg_de)
    open(cfg_de, "a") do io
      println(io, "output:")
      println(io, "  csv_format: excel_de")
    end
    res_sc_de = redirect_stdout(devnull) do
      SparlectraApp._run_short_circuit_service(fsc, cfg_de, joinpath(d, "run_sc_de"), "scf_sc_de")
    end
    @test SparlectraApp.to_dict(res_sc_de)["status"] == "succeeded"
    for name in ("short_circuit_max.csv", "short_circuit_min.csv")
      sc_de_lines = readlines(joinpath(d, "run_sc_de", name))
      @test sc_de_lines[1] == "bus;vn_kV;island;status;c;zk_ohm;rx_ratio;ik_kA;sk_MVA;kappa;ip_kA;flagged;reasons;lower_bound"
      @test length(sc_de_lines) == length(sc_default_lines)
      # the c column (fifth field, 1.1 for max / 0.95 for min at HV) always
      # carries a fraction, unlike vn_kV, which a whole kV value would
      # print without any separator: dot decimal by default, decimal comma
      # under excel_de
      @test occursin('.', split(sc_default_lines[2], ',')[5])
      @test !occursin('.', split(sc_de_lines[2], ';')[5])
      @test occursin(',', split(sc_de_lines[2], ';')[5])
    end
    # issue #386: one writer for every result CSV. The SE state CSV follows
    # the format too and reads back in every format; the AC island report
    # and the generic writer as well.
    cfg_obj_de = Sparlectra.load_sparlectra_config(cfg_de; reload = true)
    @test Sparlectra.result_csv_format() == "auto"
    @test with_sparlectra_config(Sparlectra.result_csv_format, cfg_obj_de) == "excel_de"
    gen_path = joinpath(d, "generic.csv")
    Sparlectra.write_result_csv(gen_path, ("name", "value", "flag"), (("a;b", 1234.5, true), ("c", 2, false)); format = "excel_de")
    gen_lines = readlines(gen_path)
    @test gen_lines[1] == "name;value;flag"
    @test gen_lines[2] == "\"a;b\";1.234,5;true"
    withenv("LC_ALL" => "C.UTF-8") do
      Sparlectra.write_result_csv(gen_path, ("name", "value"), (("x", 0.5),))
    end
    @test readlines(gen_path) == ["name,value", "x,0.5"]
    # SE state round trip under excel_de (decimal comma, semicolon)
    scf_dir = joinpath(pkgdir(Sparlectra), "data", "scf")
    se_net = Sparlectra.importSCF(joinpath(scf_dir, "sp_case5.scf.json"))
    Sparlectra.readMeasurementTable!(se_net; file = joinpath(scf_dir, "sp_case5.measurements.csv"), zero_injection = false)
    se_res = run_with_expected_warnings(() -> runse!(se_net), (r"topology precheck reported",))
    @test se_res.converged
    se_path = joinpath(d, "se_state_de.csv")
    with_sparlectra_config(() -> writeSEStateCSV(se_net; file = se_path), cfg_obj_de)
    se_lines = readlines(se_path)
    @test se_lines[1] == "# sparlectra-se-state v2"
    @test se_lines[2] == "bus;vm_pu;va_deg;pinj_MW;qinj_MVar;estimated;observable_island"
    @test occursin(',', split(se_lines[3], ';')[2])
    se_back = Sparlectra.importSCF(joinpath(scf_dir, "sp_case5.scf.json"))
    readSEStateCSV!(se_back; file = se_path)
    @test all(isapprox(se_back.nodeVec[i]._vm_pu, se_net.nodeVec[i]._vm_pu; atol = 1e-12) for i in eachindex(se_net.nodeVec))
    @test all(isapprox(se_back.nodeVec[i]._va_deg, se_net.nodeVec[i]._va_deg; atol = 1e-10) for i in eachindex(se_net.nodeVec))
    # every CSV artifact of one power-flow run carries the declared
    # delimiter (the AC island report and the mismatch history included)
    pf_de = start_powerflow_run(Dict{String,Any}("casefile" => fsc, "config_file" => cfg_de, "output_root" => joinpath(d, "pf_de_root")))
    @test pf_de["status"] == "succeeded"
    pf_csvs = filter(f -> endswith(f, ".csv"), readdir(pf_de["output_dir"]))
    @test !isempty(pf_csvs)
    for f in pf_csvs
      data_lines = filter(l -> !startswith(l, "#"), readlines(joinpath(pf_de["output_dir"], f)))
      first_line = isempty(data_lines) ? "" : data_lines[1]
      @test occursin(';', first_line)
    end
    # the Web UI form field (request detailed_result_csv_format) with a
    # technical configuration file: the request value is folded into the
    # run's configuration, so EVERY CSV of the run carries the semicolon,
    # not only the two detailed exports (a Web UI run)
    pf_req = start_powerflow_run(Dict{String,Any}("casefile" => fsc, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(d, "pf_req_root"), "detailed_result_csv" => true, "detailed_result_csv_format" => "excel_de"))
    @test pf_req["status"] == "succeeded"
    req_csvs = filter(f -> endswith(f, ".csv"), readdir(pf_req["output_dir"]))
    @test "bus_powers.csv" in req_csvs
    for f in req_csvs
      data_lines = filter(l -> !startswith(l, "#"), readlines(joinpath(pf_req["output_dir"], f)))
      @test occursin(';', isempty(data_lines) ? "" : data_lines[1])
    end
    @test occursin("csv_format: excel_de", read(joinpath(pf_req["output_dir"], "effective_config.yaml"), String))
    # the registry is the template again after the run
    @test Sparlectra.result_csv_format() == "auto"
    # the same (older) request field reaches the state-estimation service
    # through the one override output.csv_format (a Web UI run kept
    # the comma in every SE artifact); the services themselves take no
    # request-level format since 0.16.0
    se_req = start_powerflow_run(Dict{String,Any}("casefile" => joinpath(scf_dir, "sp_case5.scf.json"), "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(d, "se_req_root"), "se_mode" => true, "measurement_file" => joinpath(scf_dir, "sp_case5.measurements.csv"), "detailed_result_csv_format" => "excel_de"))
    @test se_req["status"] == "succeeded"
    se_dir = se_req["output_dir"]
    # the estimator names the frequency too; sp_case5 has c1 = 0 on every line
    se_md = Sparlectra.scf_json_parse(read(joinpath(se_dir, "result.json"), String))["metadata"]
    @test se_md["frequency_source"] == "not_used"
    @test count(==("System frequency: not used (no capacitance in farad); case file states 50 Hz"), eachline(joinpath(se_dir, "run.log"))) == 1
    for f in ("measurements_verdict.csv", "se_state.csv", "se_deltas.csv")
      isfile(joinpath(se_dir, f)) || continue
      se_lines = filter(l -> !startswith(l, "#"), readlines(joinpath(se_dir, f)))
      @test occursin(';', isempty(se_lines) ? "" : se_lines[1])
    end
    # an unknown node id in the sweep fails on the run, not with an empty table
    root = Sparlectra.scf_json_parse(read(fsc, String))
    root["sparlectra"]["short_circuit"]["buses"] = Any[999999]
    write(joinpath(d, "badbus.scf.json"), Sparlectra.scf_json_string(root))
    res_bad = redirect_stdout(devnull) do
      SparlectraApp._run_short_circuit_service(joinpath(d, "badbus.scf.json"), cfg, joinpath(d, "run_scbad"), "scf_scbad")
    end
    @test SparlectraApp.to_dict(res_bad)["status"] == "failed"

    # the Web UI offers the button for a case file carrying sources
    @test SparlectraApp._webui_case_has_short_circuit_data(fsc)
    @test !SparlectraApp._webui_case_has_short_circuit_data(f0)

    # a shipped case whose machines carry no source data: the feeder has
    # data, the machine counts on the default, so the run is a warning
    # that counts; the substituted defaults stand in run.log and none of
    # them reaches the console (an empty list fails on any warning)
    res_mixed = run_with_expected_warnings(String[]) do
      redirect_stdout(devnull) do
        SparlectraApp._run_short_circuit_service(abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case5.scf.json")), cfg, joinpath(d, "run_sc_mixed"), "scf_sc_mixed")
      end
    end
    dmixed = SparlectraApp.to_dict(res_mixed)
    @test (dmixed["status"], dmixed["reason"]) == ("warning", "short_circuit_partial_defaults")
    @test (dmixed["metadata"]["sc_sources"], dmixed["metadata"]["sc_sources_with_data"]) == (2, 1)
    mixed_log = read(joinpath(d, "run_sc_mixed", "run.log"), String)
    @test occursin("Substituted defaults:", mixed_log)
    # the machine states its maximum active power, the default stands on it
    @test occursin("default 0.2 pu on its maximum active power 20.0 MW", mixed_log)
  end)() end


  @testset "SCF cases run through the framework and the service" begin (function ()
    fixture = abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_casePST.scf.json"))
    # the case format is a first-class case format: detected, selectable,
    # and runnable through the same paths as every other source
    @test Sparlectra.detect_case_format(fixture) === :scf
    # An explicit format is judged against the file CONTENT, not the
    # extension (`scf` saved for a MATPOWER case sent it into
    # the JSON reader, which blamed a JSON file nobody was reading). The
    # message names the file and the way out.
    mfile = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "sp_case9.m"))
    fmt_err = try
      Sparlectra.detect_case_format(mfile; requested = :scf)
      nothing
    catch err
      err
    end
    @test fmt_err isa ArgumentError
    @test occursin("sp_case9.m", sprint(showerror, fmt_err))
    @test occursin("auto", sprint(showerror, fmt_err))
    @test_throws ArgumentError Sparlectra.detect_case_format(fixture; requested = :matpower)
    @test Sparlectra.detect_case_format(mfile; requested = :matpower) === :matpower
    # cgmes and dtf keep the explicit choice without a content verdict
    @test Sparlectra.detect_case_format(mfile; requested = :cgmes) === :cgmes
    oddities = mktempdir()
    # a JSON case under a foreign name is still recognized by its content
    renamed = joinpath(oddities, "renamed_case.txt")
    cp(fixture, renamed)
    @test Sparlectra.detect_case_format(renamed) === :scf
    # a UTF-8 byte order mark (Windows editors write one) is skipped by the
    # reader and by the detection; the case then runs like the plain file
    withbom = joinpath(oddities, "bom.scf.json")
    write(withbom, vcat(UInt8[0xEF, 0xBB, 0xBF], read(fixture)))
    @test Sparlectra.scf_json_parse(read(withbom, String)) == Sparlectra.scf_json_parse(read(fixture, String))
    @test Sparlectra.detect_case_format(withbom; requested = :scf) === :scf
    @test SparlectraApp._webui_is_user_selectable_case("warmup_casePST.scf.json")
    @test !SparlectraApp._webui_is_user_selectable_case("run_metadata.json")
    cfg = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
    res = run_sparlectra(casefile = fixture, config = cfg)
    @test res.final_converged
    res_bom = run_sparlectra(casefile = withbom, config = cfg)
    @test res_bom.final_converged
    @test res_bom.iterations == res.iterations
    root_dir = mktempdir()
    rs = start_powerflow_run(Dict{String,Any}("casefile" => fixture, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root_dir))
    @test rs["status"] == "succeeded"
    # the case file's own configuration applies, and an explicit override
    # still wins over it
    net = _scf_test_net()
    d = mktempdir()
    withcfg = exportSCF(net; file = joinpath(d, "cc.scf.json"))
    # the writer never emits a byte order mark
    @test first(read(withcfg)) == UInt8('{')
    Sparlectra.write_case_config(withcfg, Dict{String,Any}("power_flow.max_iter" => 44))
    # a user's comment survives a save: the same keys leave the file byte
    # for byte unchanged, a changed value keeps the comment
    cfg_path = Sparlectra.case_config_path(withcfg)
    write(cfg_path, read(cfg_path, String) * "# start strategy chosen by hand\n")
    before = read(cfg_path)
    Sparlectra.write_case_config(withcfg, Dict{String,Any}("power_flow.max_iter" => 44))
    @test read(cfg_path) == before
    Sparlectra.write_case_config(withcfg, Dict{String,Any}("power_flow.max_iter" => 45))
    after = read(cfg_path, String)
    @test occursin("# start strategy chosen by hand", after) && occursin("max_iter: 45", after)
    Sparlectra.write_case_config(withcfg, Dict{String,Any}("power_flow.max_iter" => 44))
    r1 = start_powerflow_run(Dict{String,Any}("casefile" => withcfg, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root_dir))
    @test occursin("max_iter: 44", read(joinpath(r1["output_dir"], "effective_config.yaml"), String))
    r2 = start_powerflow_run(Dict{String,Any}("casefile" => withcfg, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root_dir, "config_overrides" => Dict{String,Any}("power_flow.max_iter" => 55)))
    @test occursin("max_iter: 55", read(joinpath(r2["output_dir"], "effective_config.yaml"), String))
  end)() end

  @testset "Web UI export route" begin (function ()
    root = mktempdir()
    cases = joinpath(root, "cases")
    mkpath(cases)
    src = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m"))
    cp(src, joinpath(cases, "warmup_casePST.m"))
    cp(string(first(splitext(src)), ".measurements.csv"), joinpath(cases, "warmup_casePST.measurements.csv"))
    rt = (; case_directory = cases, config_file = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, operation_log = SparlectraApp.webui_operation_log_path(root), startup_config_error = nothing, runner = SparlectraApp.start_powerflow_run)
    resp = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "warmup_casePST.m", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "power_flow_mode" => "auto"); output_root = root, runtime = rt)
    out = joinpath(cases, "warmup_casePST.scf.json")
    @test occursin("Exported", string(resp))
    @test isfile(out)
    txt = read(out, String)
    # the form's configuration travels into the case configuration file
    # next to the export (the writer emits no config block any more);
    # measurements found next to the case are exported with the file
    @test !occursin("\"config\"", txt)
    # the export is an SCF case, so its file is <stem>.config.yaml
    export_cc = read(joinpath(cases, "warmup_casePST.config.yaml"), String)
    @test occursin("scope: case", export_cc)
    @test occursin("mode: auto", export_cc)
    @test occursin("sym_voltage_sensor", txt)
    # a MATPOWER source is exported in its own unit system (per unit)
    @test Sparlectra.scf_case_units(Sparlectra.read_scf_json(out)) === :pu
    @test occursin("state_estimation", txt)
    # an SCF case that declares units = pu is re-exported per unit with the
    # same pu values; before the fix it went out as SI and lost its pu blocks
    pu_before = Sparlectra.scf_json_parse(txt)["sparlectra"]["extra"]
    @test count(k -> haskey(pu_before[k], "pu"), collect(keys(pu_before))) > 0
    again = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "warmup_casePST.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH); output_root = root, runtime = rt)
    @test occursin("Exported", string(again))
    @test Sparlectra.scf_case_units(Sparlectra.read_scf_json(out)) === :pu
    pu_after = Sparlectra.scf_json_parse(read(out, String))["sparlectra"]["extra"]
    @test all(k -> !haskey(pu_before[k], "pu") || get(get(pu_after, k, Dict()), "pu", nothing) == pu_before[k]["pu"], collect(keys(pu_before)))
    # unknown case and empty selection fail loudly, without writing
    bad = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "does_not_exist.m"); output_root = root, runtime = rt)
    @test occursin("not%20found", string(bad)) || occursin("not+found", string(bad))
    empty_sel = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}(); output_root = root, runtime = rt)
    @test occursin("Select%20a%20case", string(empty_sel)) || occursin("Select+a+case", string(empty_sel))
    # the plain PGM variant writes its own file
    pgm = run_with_expected_warnings((r"strict_pgm = true",)) do
      SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "warmup_casePST.m", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "scf_strict_pgm" => "true"); output_root = root, runtime = rt)
    end
    @test isfile(joinpath(cases, "warmup_casePST.pgm.json"))
    @test !haskey(Sparlectra.scf_json_parse(read(joinpath(cases, "warmup_casePST.pgm.json"), String)), "sparlectra")

    # a CGMES case (a zip in the case directory) exports as well, through the
    # importer the power-flow run uses; before 0.31.3 the export read cases
    # with the file-format importer and stopped with "file extension .zip is
    # not supported". The shipped sp_case14 delivery, packed at test time
    zip14 = joinpath(cases, "sp_case14_cgmes.zip")
    ZipArchives.ZipWriter(zip14) do w
      for f in sort(readdir(cgmes_fixture_dir("sp_case14"); join = true))
        ZipArchives.zip_newfile(w, basename(f))
        write(w, read(f))
      end
    end
    cg = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "sp_case14_cgmes.zip", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH); output_root = root, runtime = rt)
    @test occursin("Exported", string(cg))
    @test isfile(joinpath(cases, "sp_case14_cgmes.scf.json"))
    # a CGMES source states SI values and stays SI
    @test Sparlectra.scf_case_units(Sparlectra.read_scf_json(joinpath(cases, "sp_case14_cgmes.scf.json"))) === :si
    cg_pgm = run_with_expected_warnings((r"strict_pgm = true",)) do
      SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "sp_case14_cgmes.zip", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "scf_strict_pgm" => "true"); output_root = root, runtime = rt)
    end
    @test occursin("Exported", string(cg_pgm))
    @test isfile(joinpath(cases, "sp_case14_cgmes.pgm.json"))

    # the exported file can be taken back out of the case directory: the
    # export names it in the redirect, the page offers it, and the route
    # serves it as a download
    @test occursin("&download=warmup_casePST.scf.json", string(resp))
    page = SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case?download=warmup_casePST.scf.json&import_message=Exported"; output_root = root, runtime = rt)
    page_html = String(copy(page.body))
    @test occursin("/powerflow/case/download?case=warmup_casePST.scf.json", page_html)
    dl = SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case/download?case=warmup_casePST.scf.json"; output_root = root, runtime = rt)
    @test dl.status == 200
    @test any(k == "Content-Disposition" && occursin("warmup_casePST.scf.json", v) for (k, v) in dl.headers)
    @test any(k == "Content-Type" && occursin("application/json", v) for (k, v) in dl.headers)
    @test String(copy(dl.body)) == read(joinpath(cases, "warmup_casePST.scf.json"), String)
    # a name that escapes the case directory, or names nothing, is refused
    for bad_name in ("..%2F..%2Fetc%2Fpasswd", "nope.json")
      refused = SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case/download?case=$(bad_name)"; output_root = root, runtime = rt)
      @test refused.status == 303
      @test isempty(refused.body)
    end

    # the plain PGM export must be findable again: it is a runnable case,
    # so it belongs in the selector, and it downloads and runs like any
    # other case (it was written but invisible, which is how it got lost)
    @test isfile(joinpath(cases, "warmup_casePST.pgm.json"))
    form_html = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case"; output_root = root, runtime = rt).body))
    @test occursin("warmup_casePST.pgm.json", form_html)
    @test SparlectraApp._webui_is_user_selectable_case("warmup_casePST.pgm.json")
    pgm_run = SparlectraApp.start_powerflow_run(Dict("casefile" => "warmup_casePST.pgm.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(root, "runs_pgm")); case_directory = cases)
    @test pgm_run["status"] == "succeeded"
    # the run form carries the FULL path back after saving case settings, so
    # the download has to accept one that points into the case directory
    full_path = joinpath(cases, "warmup_casePST.pgm.json")
    dl_full = SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case/download?case=$(SparlectraApp._webui_urlencode(full_path))"; output_root = root, runtime = rt)
    @test dl_full.status == 200
    @test String(copy(dl_full.body)) == read(full_path, String)
    # ... without opening a path outside it
    outside = SparlectraApp.route_sparlectra_webui("GET", "/powerflow/case/download?case=$(SparlectraApp._webui_urlencode("/etc/passwd"))"; output_root = root, runtime = rt)
    @test outside.status == 303
    @test isempty(outside.body)

    # The state-estimation page must never arm a FOREIGN measurement set.
    # It used to preselect the first file in the directory when no bound set
    # existed, so a case14 run started with case118's set and failed the
    # binding check on a set the user never picked.
    cp(abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.measurements.csv")), joinpath(cases, "case118.measurements.csv"); force = true)
    se_page = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=warmup_casePST.pgm.json"; output_root = root, runtime = rt).body))
    # since 0.50.0 the picker offers only the sets bound to the case, so the
    # foreign set is not even listed and the page says no set belongs here
    @test !occursin("value=\"case118.measurements.csv\"", se_page)
    @test occursin("No measurement set in the case directory belongs to warmup_casePST.pgm.json", se_page)
    # a case file that CARRIES its measurements says so, with the number the
    # estimator actually reads, and offers them as the first choice
    carrying = _scf_test_net()
    Sparlectra.readMeasurementTable!(carrying; file = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.measurements.csv")), zero_injection = false)
    exportSCF(carrying; file = joinpath(cases, "carrying.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
    carry_page = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=carrying.scf.json"; output_root = root, runtime = rt).body))
    @test !occursin("case118.measurements.csv\" selected", carry_page)
    # generating a set for a case file works and binds it to THAT case, so
    # the page preselects it afterwards
    # every generation writes a NEW, time-stamped file; its name travels in
    # the redirect (measurement_file=...), which is how the page arms it
    written_set(response) = SparlectraApp._webui_urldecode(String(match(r"measurement_file=([^&#]+)", Dict(response.headers)["Location"]).captures[1]))
    gen_resp = SparlectraApp.route_sparlectra_webui("POST", "/stateestimation/generate-measurements", Dict{String,Any}("casefile" => "warmup_casePST.pgm.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH); output_root = root, runtime = rt)
    gen_name = written_set(gen_resp)
    @test startswith(gen_name, "warmup_casePST.pgm.measurements.")
    generated = joinpath(cases, gen_name)
    @test isfile(generated)
    @test any(line -> line == "# case: warmup_casePST.pgm.json", eachline(generated))
    after_page = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=warmup_casePST.pgm.json"; output_root = root, runtime = rt).body))
    @test occursin("$(gen_name)\" selected", after_page)
    # ... and the run with it goes through
    se_run = SparlectraApp.start_powerflow_run(Dict("casefile" => "warmup_casePST.pgm.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(root, "runs_se_gen"), "se_mode" => true, "measurement_file" => gen_name); case_directory = cases)
    @test se_run["status"] == "succeeded"
    # the ONE CSV setting (0.15.1, a Web UI run: the bad-data extract kept
    # the comma): a state-estimation request WITHOUT any CSV field under a
    # configuration file that says excel_de writes every CSV of the run
    # with the semicolon; nothing in the request may fall back to a
    # request default
    cfg_de = joinpath(root, "configuration_excel_de.yaml")
    write(cfg_de, replace(read(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, String), r"^(\s*csv_format:)\s*\S+"m => s"\1 excel_de"))
    @test occursin("csv_format: excel_de", read(cfg_de, String))
    se_de = SparlectraApp.start_powerflow_run(Dict("casefile" => "warmup_casePST.pgm.json", "config_file" => cfg_de, "output_root" => joinpath(root, "runs_se_de"), "se_mode" => true, "measurement_file" => gen_name); case_directory = cases)
    @test se_de["status"] == "succeeded"
    # measurements.csv is the measurement set itself (a measurement table,
    # an input format with its own fixed layout), not a result artifact;
    # its verdict file is one
    se_de_csvs = filter(f -> endswith(f, ".csv") && f != "measurements.csv", readdir(se_de["output_dir"]))
    @test "se_state.csv" in se_de_csvs
    @test "measurements_verdict.csv" in se_de_csvs
    for f in se_de_csvs
      data_lines = filter(l -> !startswith(l, "#"), readlines(joinpath(se_de["output_dir"], f)))
      @test occursin(';', isempty(data_lines) ? "" : data_lines[1])
    end
    # exporting a case FILE again must not grow format suffixes
    @test_logs (:warn, r"strict_pgm = true") match_mode = :any SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "warmup_casePST.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "scf_strict_pgm" => "true"); output_root = root, runtime = rt)
    @test !isfile(joinpath(cases, "warmup_casePST.scf.pgm.json"))
    @test isfile(joinpath(cases, "warmup_casePST.pgm.json"))

    # A GENERATED set wins over the one a case file carries: generating is a
    # deliberate act, and the newer data. Preferring the carried set made a
    # freshly generated one invisible (the run reported the old row count).
    carry_gen = _scf_test_net()
    Sparlectra.readMeasurementTable!(carry_gen; file = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.measurements.csv")), zero_injection = false)
    exportSCF(carry_gen; file = joinpath(cases, "wins.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
    before_gen = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=wins.scf.json"; output_root = root, runtime = rt).body))
    @test occursin("(from the case file: $(length(carry_gen.measurements)) rows)", before_gen)
    wins_name = written_set(SparlectraApp.route_sparlectra_webui("POST", "/stateestimation/generate-measurements", Dict{String,Any}("casefile" => "wins.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH); output_root = root, runtime = rt))
    @test startswith(wins_name, "wins.scf.measurements.")
    after_gen = String(copy(SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=wins.scf.json"; output_root = root, runtime = rt).body))
    @test occursin("$(wins_name)\" selected", after_gen)
    # ... and the generated set REPLACES the carried rows instead of being
    # appended to them (59 carried + 75 generated = 134 rows in a file that
    # should have had 75)
    probe = importSCF(joinpath(cases, "wins.scf.json"))
    empty!(probe.measurements)
    Sparlectra.readMeasurementTable!(probe; file = joinpath(cases, wins_name), zero_injection = false)
    @test length(probe.measurements) < length(carry_gen.measurements) + 10
    # the set records WHETHER it carries noise, and the case file keeps that
    # statement: a noise-free set has J = 0 by construction
    @test any(l -> startswith(l, "# noise:"), eachline(joinpath(cases, wins_name)))
    ideal_net = _scf_test_net()
    runpf!(ideal_net, 30, 1e-10, 0)
    calcNetLosses!(ideal_net)
    setMeasurementsFromPF!(ideal_net; includeVm = true, includePinj = true, includeQinj = true, includePflow = true, includeQflow = true, noise = false)
    ideal_case = exportSCF(ideal_net; file = joinpath(cases, "ideal.scf.json"), measurement_provenance = Dict{String,Any}("noise" => false, "generator" => "v2"))
    @test Sparlectra.scf_json_parse(read(ideal_case, String))["sparlectra"]["measurements"]["provenance"]["noise"] === false
    @test SparlectraApp.route_sparlectra_webui("GET", "/powerflow?casefile=ideal.scf.json"; output_root = root, runtime = rt).status == 200
    # noising needs NO power flow and keeps the sigmas; J moves from 0 to a
    # real value on the very same operating point
    noisy_name = written_set(SparlectraApp.route_sparlectra_webui("POST", "/stateestimation/add-noise", Dict{String,Any}("casefile" => "ideal.scf.json", "noise_seed" => "7"); output_root = root, runtime = rt))
    @test startswith(noisy_name, "ideal.scf.noisy.")
    noisy_set = joinpath(cases, noisy_name)
    @test isfile(noisy_set)
    @test any(l -> l == "# case: ideal.scf.json", eachline(noisy_set))
    ideal_run = SparlectraApp.start_powerflow_run(Dict("casefile" => "ideal.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(root, "runs_ideal"), "se_mode" => true, "measurement_file" => ""); case_directory = cases)
    noisy_run = SparlectraApp.start_powerflow_run(Dict("casefile" => "ideal.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(root, "runs_noisy"), "se_mode" => true, "measurement_file" => noisy_name); case_directory = cases)
    @test ideal_run["status"] == "succeeded" && noisy_run["status"] == "succeeded"
    @test occursin("J = 0.0", ideal_run["message"])
    @test !occursin("J = 0.0", noisy_run["message"])

    # a case file is selectable AND resolvable by its bare name: the service
    # resolver rejected .json outright, so an exported case could not be run
    resolved = SparlectraApp._resolve_powerflow_casefile("warmup_casePST.scf.json", cases)
    @test resolved == abspath(joinpath(cases, "warmup_casePST.scf.json"))
    @test_throws ArgumentError SparlectraApp._resolve_powerflow_casefile("no_such_case.scf.json", cases)
    run_scf = SparlectraApp.start_powerflow_run(Dict("casefile" => "warmup_casePST.scf.json", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => joinpath(root, "runs_scf")); case_directory = cases)
    @test run_scf["status"] == "succeeded"
    @test run_scf["converged"] === true

    # uploading a case file: accepted by extension AND validated before it
    # is stored, so a foreign .json never lands in the case directory
    up = Dict{String,Any}("casefiles" => [SparlectraApp.WebUICaseUpload("uploaded.scf.json", Vector{UInt8}(read(joinpath(cases, "warmup_casePST.scf.json"))))])
    SparlectraApp.route_sparlectra_webui("POST", "/powerflow/import-cases", up; output_root = root, runtime = rt)
    @test isfile(joinpath(cases, "uploaded.scf.json"))
    foreign = Dict{String,Any}("casefiles" => [SparlectraApp.WebUICaseUpload("foreign.json", Vector{UInt8}(codeunits("{\"hello\": 1}")))])
    resp_foreign = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/import-cases", foreign; output_root = root, runtime = rt)
    @test !isfile(joinpath(cases, "foreign.json"))
    @test SparlectraApp._webui_scf_upload_reason(Vector{UInt8}(codeunits("{\"hello\": 1}"))) !== nothing
    @test SparlectraApp._webui_scf_upload_reason(Vector{UInt8}(read(joinpath(cases, "warmup_casePST.scf.json")))) === nothing

    # meta.f_nom is the frequency of the run configuration: 50 Hz without a
    # posted value, 60 Hz when the form posts 60 (MATPOWER states none)
    fnom(f) = Sparlectra.scf_json_parse(read(joinpath(cases, f), String))["sparlectra"]["meta"]["f_nom"]
    @test fnom("warmup_casePST.scf.json") == 50.0
    resp60 = SparlectraApp.route_sparlectra_webui("POST", "/powerflow/export-scf", Dict{String,Any}("casefile" => "warmup_casePST.m", "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "model_nominal_frequency_hz" => "60.0"); output_root = root, runtime = rt)
    @test occursin("Exported", string(resp60))
    @test fnom("warmup_casePST.scf.json") == 60.0
  end)() end

  return nothing
end
