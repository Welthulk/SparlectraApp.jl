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

# file: test/test_measurement_table.jl
# purpose: tests the mRID-keyed measurement table on the ENTSO-E SmallGrid
#          (test/fixtures/cgmes_smallgrid): the format rules of the reader,
#          the import report (valid, inactive and problem rows per
#          snapshot), the group sums of injections, the sign conventions
#          (a noise-free table reproduces the SV state), and the bad-data
#          detection on the synthetic fixture
#          (test/fixtures/measurements/smallgrid_synthetic.table.csv,
#          built by tools/gen_smallgrid_measurements.jl), and the name
#          addressing of a case without CGMES, the generator from a
#          solved power flow on the shipped sp_case14, and the pseudo rows
#          for unobserved injections on both

using Test
using Sparlectra

const _SMALLGRID_DIR = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "cgmes_smallgrid")
const _SMALLGRID_TABLE = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "measurements", "smallgrid_synthetic.table.csv")

_smallgrid_import() = redirect_stdout(() -> importCGMES(path = sort!(filter(f -> endswith(f, ".zip"), readdir(_SMALLGRID_DIR; join = true)))), devnull)

# the id importMeasurementTable gives a terminal or node row
_table_row_id(r) = string(r.type, "@", isempty(r.terminal_mrid) ? r.node_mrid : r.terminal_mrid)

# a solved 110 kV triangle whose bus B2 carries two generators and two loads:
# their generated names (Gen_110, Ld_110.0) repeat at the bus. With
# `shunt_q` bus B3 also carries one shunt per entry (MVAr at 1 pu; with two
# entries their generated names repeat too).
function _shared_name_net(; shunt_q::Vector{Float64} = Float64[])
  net = Net(name = "shared_names", baseMVA = 100.0)
  for b in ("B1", "B2", "B3")
    addBus!(net = net, busName = b, vn_kV = 110.0)
  end
  addPIModelACLine!(net = net, fromBus = "B1", toBus = "B2", r_pu = 0.1, x_pu = 0.4, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "B2", toBus = "B3", r_pu = 0.1, x_pu = 0.4, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "B1", toBus = "B3", r_pu = 0.1, x_pu = 0.4, b_pu = 0.0, status = 1)
  addProsumer!(net = net, busName = "B1", type = "EXTERNALNETWORKINJECTION", vm_pu = 1.0, va_deg = 0.0, referencePri = "B1")
  addProsumer!(net = net, busName = "B2", type = "SYNCHRONOUSMACHINE", p = 20.0, q = 5.0)
  addProsumer!(net = net, busName = "B2", type = "SYNCHRONOUSMACHINE", p = 15.0, q = 2.0)
  addProsumer!(net = net, busName = "B2", type = "ENERGYCONSUMER", p = 30.0, q = 10.0)
  addProsumer!(net = net, busName = "B2", type = "ENERGYCONSUMER", p = 25.0, q = 8.0)
  addProsumer!(net = net, busName = "B3", type = "ENERGYCONSUMER", p = 40.0, q = 12.0)
  for q in shunt_q
    addShunt!(net = net, busName = "B3", pShunt = 0.0, qShunt = q)
  end
  _, erg = runpf!(net, 40, 1e-10, 0)
  erg == 0 || error("_shared_name_net: power flow did not converge")
  return net
end

# write, read, import with the name index and estimate one table; returns
# the set and the SE result
function _estimate_table(net, rows)
  file = test_scratch_path(".table.csv")
  writeMeasurementTable(file, rows)
  set = only(importMeasurementTable(readMeasurementTable(file), nameMeasurementKeys(net)).sets)
  work = deepcopy(net)
  applyMeasurementSet!(work, set)
  se = with_state_estimation_config(update_net = false) do
    runse!(work)
  end
  return set, se
end

# The estimate of a v1 measurement vector `a` and of its converted table set
# `b` on `net`: the same J, state and dof, and the same eliminations of the
# bad-data pass (by the id map of the converter). Returns the number of
# eliminations.
function _converted_same_estimate(net, a, b, ids)
  wa = deepcopy(net)
  empty!(wa.measurements)
  append!(wa.measurements, a)
  wb = deepcopy(net)
  empty!(wb.measurements)
  append!(wb.measurements, b)
  ra, rb = (with_state_estimation_config(update_net = false) do
    runse!(w)
  end for w in (wa, wb))
  @test ra.objectiveJ === rb.objectiveJ && ra.voltages == rb.voltages && ra.dof == rb.dof
  da, db = (with_state_estimation_config(update_net = false, max_eliminations = 10) do
    runse_diagnostics(w, Measurement[m for m in w.measurements])
  end for w in (wa, wb))
  @test [get(ids, e.id, e.id) for e in da.eliminations] == [e.id for e in db.eliminations]
  @test da.final_diagnostics.objective.value === db.final_diagnostics.objective.value
  return length(da.eliminations)
end

function run_measurement_table_tests()

  @testset "measurement table: name addressing on sp_case14" begin
    (function ()
      net = load_fixture_net("sp_case14")
      _, erg = runpf!(net, 40, 1e-10, 0)
      @test erg == 0
      index = nameMeasurementKeys(net)
      busname = Dict(b => n for (n, b) in net.busDict)
      # the keys: bus names, <branch name>:from/:to, prosumer names; a name
      # several prosumers share is qualified with the bus
      @test all(haskey(index.nodes, n) for n in keys(net.busDict))
      # the file names the two parallel lines Ostheim_Neuwiese_1 and _2, so
      # every branch key is plain. A name two branches share (the generated
      # names of parallel MATPOWER lines repeat) is qualified with the
      # branch number, a unique name stays plain
      bkey(k) = (n = net.branchVec[k].comp.cName; count(b -> b.comp.cName == n, net.branchVec) > 1 ? string(n, "#", k) : n)
      @test all(k -> bkey(k) == net.branchVec[k].comp.cName, eachindex(net.branchVec))
      dup = deepcopy(net)
      dup.branchVec[2].comp.cName = dup.branchVec[1].comp.cName
      dindex = nameMeasurementKeys(dup)
      shared_name = dup.branchVec[1].comp.cName
      for (k, key) in ((1, shared_name * "#1"), (2, shared_name * "#2"), (3, dup.branchVec[3].comp.cName))
        t = dindex.terminals[key * ":to"]
        @test t.kind === :branch && t.branchIdx == k && t.direction === :to
      end
      @test !haskey(dindex.terminals, shared_name * ":to")
      shared = [ps for ps in net.prosumpsVec if count(q -> q.comp.cName == ps.comp.cName, net.prosumpsVec) > 1]
      @test !isempty(shared)
      ps = first(shared)
      t = index.terminals[ps.comp.cName * "@" * busname[Sparlectra.getPosumerBusIndex(ps)]]
      @test t.kind === :injection && t.busIdx == Sparlectra.getPosumerBusIndex(ps)
      @test isempty(index.analogs)
      # the bus-indexed set of the CSV generator, rewritten with names, gives
      # the same measurements through the table
      ref = generateMeasurementsFromPF(net; includePinj = false, includeQinj = false, noise = false)
      Row = NamedTuple{(:timestamp, :measurement_mrid, :terminal_mrid, :node_mrid, :type, :value, :sigma, :source, :valid),Tuple{String,String,String,String,String,Float64,Float64,String,Bool}}
      rows = Row[]
      for m in ref
        if m.typ == Sparlectra.VmMeas
          vn = net.nodeVec[m.busIdx].comp.cVN
          push!(rows, Row(("", "", "", busname[m.busIdx], "U", m.value * vn, m.sigma * vn, "test", true)))
        else
          push!(rows, Row(("", "", bkey(m.branchIdx) * ":" * string(m.direction), "", m.typ == Sparlectra.PflowMeas ? "P" : "Q", m.value, m.sigma, "test", true)))
        end
      end
      # rows a non-CGMES case cannot resolve: an unknown name and an mRID
      push!(rows, Row(("", "", "no_such_branch:from", "", "P", 1.0, 0.1, "test", true)))
      push!(rows, Row(("", "0447ee09-c766-11e1-8775-005056c00008", "", "", "", 1.0, 0.1, "test", true)))
      file = test_scratch_path(".table.csv")
      writeMeasurementTable(file, rows)
      imp = importMeasurementTable(readMeasurementTable(file), index)
      set = only(imp.sets)
      @test length(set.measurements) == length(ref)
      @test set.counts[:unknown_key] == 2
      report = measurementImportReport(imp)
      @test occursin("line $(length(rows) + 1): unknown_key", report) && occursin("line $(length(rows) + 2): unknown_key", report)
      # zero injection (state_estimation.zero_injection, default on): the
      # set has no injection rows, so every passive bus gets a ZI pair on
      # apply, counted in the set and the report; off adds none
      npass = length(findPassiveBuses(net))
      @test npass >= 1
      work = deepcopy(net)
      applyMeasurementSet!(work, set)
      @test set.counts[:zero_injection] == 2 * npass
      @test count(m -> startswith(m.id, "ZI_"), work.measurements) == 2 * npass
      @test length(work.measurements) == length(set.measurements) + 2 * npass
      @test occursin("zero-injection rows $(2 * npass)", measurementImportReport(imp))
      applyMeasurementSet!(work, set; zero_injection = false)
      @test set.counts[:zero_injection] == 0 && !any(m -> startswith(m.id, "ZI_"), work.measurements)
      with_state_estimation_config(zero_injection = :off) do
        applyMeasurementSet!(work, set)
      end
      @test set.counts[:zero_injection] == 0 && length(work.measurements) == length(set.measurements)
      key(m) = (m.typ, m.busIdx, m.branchIdx, m.direction)
      got = Dict(key(m) => m for m in set.measurements)
      @test all(isapprox(got[key(m)].value, m.value; atol = 1e-9) && isapprox(got[key(m)].sigma, m.sigma; atol = 1e-12) for m in ref)
      # the SE service picks the name index for a case without CGMES
      mktempdir() do d
        cfg = joinpath(d, "table_on.yaml")
        write(cfg, "config_version: 1\nstate_estimation:\n  measurement_table: true\n")
        case = abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))
        res = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "on"), "names", file)
        end
        dres = SparlectraApp.to_dict(res)
        @test dres["status"] == "succeeded"
        @test occursin("unknown_key 2", read(joinpath(d, "on", "measurement_import.txt"), String))
        # a coupler ring: two closed links from a PQ bus to a new busbar
        # with a 4 MW load. The balance fixes only the sum, so the service
        # splits it evenly without link rows (2/2); with the link P rows the
        # estimated ring circulation gives 3/1 (consistent rows, sigma 0.01)
        rnet = deepcopy(net)
        rnet._locked = false
        pq = net.nodeVec[findfirst(n -> getNodeType(n) == Sparlectra.PQ, net.nodeVec)].comp.cName
        addBus!(net = rnet, busName = "RB", vn_kV = rnet.nodeVec[rnet.busDict[pq]].comp.cVN)
        addProsumer!(net = rnet, busName = "RB", type = "ENERGYCONSUMER", p = 4.0, q = 1.0)
        addLink!(net = rnet, fromBus = pq, toBus = "RB")
        addLink!(net = rnet, fromBus = pq, toBus = "RB")
        _, erg_r = runpf!(rnet, 40, 1e-10, 0)
        @test erg_r == 0
        rcase = joinpath(d, "ring.scf.json")
        exportSCF(rnet; file = rcase)
        l1, l2 = (l.cName for l in rnet.linkVec)
        # U at every bus and every branch flow of the solved ring case
        rname = Dict(b => n for (n, b) in rnet.busDict)
        ring_rows = Row[]
        for m in generateMeasurementsFromPF(rnet; includePinj = false, includeQinj = false, noise = false)
          if m.typ == Sparlectra.VmMeas
            vn = rnet.nodeVec[m.busIdx].comp.cVN
            push!(ring_rows, Row(("", "", "", rname[m.busIdx], "U", m.value * vn, m.sigma * vn, "test", true)))
          elseif m.branchIdx !== nothing
            push!(ring_rows, Row(("", "", bkey(m.branchIdx) * ":" * string(m.direction), "", m.typ == Sparlectra.PflowMeas ? "P" : "Q", m.value, m.sigma, "test", true)))
          end
        end
        rfile_kcl = joinpath(d, "ring_kcl.table.csv")
        rfile_meas = joinpath(d, "ring_meas.table.csv")
        writeMeasurementTable(rfile_kcl, ring_rows)
        writeMeasurementTable(rfile_meas, vcat(ring_rows, [Row(("", "", l1 * ":from", "", "P", 3.0, 0.01, "test", true)), Row(("", "", l2 * ":from", "", "P", 1.0, 0.01, "test", true))]))
        link_p(tag, f) = begin
          r = redirect_stdout(devnull) do
            SparlectraApp._run_state_estimation_service(rcase, cfg, joinpath(d, tag), tag, f)
          end
          @test SparlectraApp.to_dict(r)["status"] == "succeeded"
          @test occursin("link flows: se_link_flows.csv (2 closed link(s)", read(joinpath(d, tag, "run.log"), String))
          L = readlines(joinpath(d, tag, "se_link_flows.csv"))
          dl = occursin(';', L[1]) ? ';' : ','
          col = findfirst(==("p_mw"), split(L[1], dl))
          [parse(Float64, replace(split(x, dl)[col], ',' => '.')) for x in L[2:end]]
        end
        pk = link_p("ring_kcl", rfile_kcl)
        @test all(isapprox.(pk, 2.0; atol = 0.01))
        pm = link_p("ring_meas", rfile_meas)
        @test isapprox(pm[1], 3.0; atol = 0.01) && isapprox(pm[2], 1.0; atol = 0.01)
      end
    end)()
  end


  @testset "measurement table: sigma by voltage level" begin
    (function ()
      L(; kw...) = Sparlectra.SESigmaLevel(; kw...)
      # hand calculation, p_mw = 2 and rel_pct = 1: max(2, 1 % of 300 MW) =
      # 3 MW at a reading of 300 MW, max(2, 1 % of 100 MW) = 2 MW at 100 MW
      lv = [L(vn_kv = 110, p_mw = 2.0, rel_pct = 1.0)]
      @test Sparlectra._sigma_from_level(lv, 110.0, "P", 300.0) == 3.0
      @test Sparlectra._sigma_from_level(lv, 110.0, "P", -100.0) == 2.0
      # a column the row does not set and a level without a row: default
      @test Sparlectra._sigma_from_level(lv, 110.0, "Q", 300.0) === nothing
      @test Sparlectra._sigma_from_level(lv, 20.0, "P", 300.0) === nothing

      # sp_case14 has two levels, 110 kV and 20 kV; transformer
      # Moorau_110_20 runs from Moorau_110 to Moorau_20
      net = load_fixture_net("sp_case14")
      _, erg = runpf!(net, 40, 1e-10, 0)
      @test erg == 0
      Vpf = Sparlectra.buildVoltageVector(net)
      index = nameMeasurementKeys(net)
      two = [L(vn_kv = 110, p_mw = 1.5, q_mvar = 2.5, u_kv = 0.4, rel_pct = 0.5), L(vn_kv = 20, p_mw = 0.3, q_mvar = 0.4, u_kv = 0.08)]
      # hand rows: (key, node?, type, value, own sigma)
      hand = [("Moorau_110", true, "U", 115.5, nothing), ("Moorau_20", true, "U", 20.5, nothing),
        ("Moorau_110_20:from", false, "P", 400.0, nothing), ("Moorau_110_20:to", false, "P", -40.0, nothing),
        ("Neuwiese_Moorau:from", false, "Q", 100.0, nothing), ("Moorau_Hassel:from", false, "Q", 5.0, nothing),
        ("Moorau_Dallwitz:from", false, "P", 50.0, 0.7), ("Ld_20.0@Hassel_20", false, "P", -2.0, nothing)]
      hrows = [MeasurementRow(i, "", "", node ? "" : key, node ? key : "", typ, v, s, "test", true, :none, "") for (i, (key, node, typ, v, s)) in enumerate(hand)]
      hset(levels) = (s = only(importMeasurementTable(hrows, index; sigma_by_voltage_level = levels).sets); @test isempty(s.problems); (Dict(m.id => m.sigma for m in s.measurements), s.sigma_origin))
      h, ho = hset(two)
      # U in pu of its bus: max(0.4, 0.5 % of 115.5 kV) = 0.5775 kV over
      # 110 kV, and 0.08 kV over 20 kV
      @test h["U@Moorau_110"] ≈ 0.00525 rtol = 1e-14
      @test h["U@Moorau_20"] ≈ 0.004 rtol = 1e-14
      # P and Q at the bus of the branch end: the 110 kV end of the
      # transformer max(1.5, 0.5 % of 400 MW) = 2 MW, its 20 kV end 0.3 MW
      @test h["P@Moorau_110_20:from"] == 2.0 && h["P@Moorau_110_20:to"] == 0.3
      @test h["Q@Neuwiese_Moorau:from"] == 2.5 && h["Q@Moorau_Hassel:from"] == 0.4
      # the row's own sigma wins
      @test h["P@Moorau_Dallwitz:from"] == 0.7 && ho["P@Moorau_Dallwitz:from"] === :row
      # a bus sum of one member carries the member sigma
      @test h["PinjMeas@bus11"] == 0.3 && ho["PinjMeas@bus11"] === :level && ho["U@Moorau_20"] === :level
      # the bus sum is the root sum of its members: four injections at B2
      # (110 kV), 600 MW gives 3 MW, 100 MW three times 1.5 MW, so
      # sqrt(3^2 + 3 * 1.5^2) = sqrt(15.75)
      shared = _shared_name_net()
      sidx = nameMeasurementKeys(shared)
      members = sort(sidx.groups[(:injection, 2)])
      @test length(members) == 4
      srows = [MeasurementRow(i, "", "", key, "", "P", i == 1 ? 600.0 : 100.0, nothing, "test", true, :none, "") for (i, key) in enumerate(members)]
      sset = only(importMeasurementTable(srows, sidx; sigma_by_voltage_level = two).sets)
      @test only(sset.measurements).sigma ≈ sqrt(15.75) rtol = 1e-15
      # a level missing from the case table: with only the 110 kV row the
      # 20 kV measurements take the default of their type
      one = [L(vn_kv = 110, p_mw = 1.5, q_mvar = 2.5, u_kv = 0.4), L(vn_kv = 380, p_mw = 2.0)]
      h1, ho1 = hset(one)
      defaults = measurementStdDevs()
      @test h1["U@Moorau_20"] == defaults[Sparlectra.VmMeas] && ho1["U@Moorau_20"] === :default
      @test h1["P@Moorau_110_20:to"] == defaults[Sparlectra.PflowMeas] && ho1["P@Moorau_110_20:to"] === :default
      @test h1["P@Moorau_110_20:from"] == 1.5 && ho1["P@Moorau_110_20:from"] === :level

      # the summary of the generated table, every sigma cell emptied except
      # one P row, under the 110 kV row alone: the 20 kV measurements count
      # as default, the configured 380 kV level is not in the case
      exact = generateMeasurementTableFromPF(net; noise = false, include_injections = true)
      keep = findfirst(r -> r.type == "P" && occursin(":from", r.terminal_mrid), exact)
      blank(rows; own = nothing) = [MeasurementRow(i, r.timestamp, r.measurement_mrid, r.terminal_mrid, r.node_mrid, r.type, r.value, i == own ? 0.7 : nothing, r.source, r.valid, :none, "") for (i, r) in enumerate(rows)]
      rows = blank(exact; own = keep)
      set = only(importMeasurementTable(rows, index; sigma_by_voltage_level = two).sets)
      set1 = only(importMeasurementTable(rows, index; sigma_by_voltage_level = one).sets)
      summ = Sparlectra._sigma_level_summary(net, set1.measurements; origins = set1.sigma_origin, levels = one)
      @test summ.unused == [380.0] && summ.unlocated == 0
      s110 = only(filter(l -> l.vn_kv == 110.0, summ.levels))
      s20 = only(filter(l -> l.vn_kv == 20.0, summ.levels))
      @test s110.configured && !s20.configured
      @test s110.row == 1 && s110.default == 0 && s110.level == s110.measurements - 1
      @test s20.default == s20.measurements && s20.level == 0
      @test s110.measurements + s20.measurements == length(set1.measurements)
      # the pu sigmas of the report: P over baseMVA, U over Vn, I unset
      @test s110.sigma_pu.p == 1.5 / net.baseMVA && s110.sigma_pu.u == 0.4 / 110.0 && s110.sigma_pu.i === nothing
      @test s20.sigma_pu.p === nothing

      # without a matching level (an empty table or one that names no
      # voltage of the case) the import and the estimate are bit for bit
      # those without the key
      base_set, base_se = begin
        s0 = only(importMeasurementTable(rows, index).sets)
        w = deepcopy(net)
        applyMeasurementSet!(w, s0)
        (s0, with_state_estimation_config(() -> runse!(w); update_net = false))
      end
      for levels in (Sparlectra.SESigmaLevel[], [L(vn_kv = 999, p_mw = 1.0, u_kv = 1.0)])
        s0 = only(importMeasurementTable(rows, index; sigma_by_voltage_level = levels).sets)
        @test [m.sigma for m in s0.measurements] == [m.sigma for m in base_set.measurements]
        w = deepcopy(net)
        applyMeasurementSet!(w, s0)
        se0 = with_state_estimation_config(() -> runse!(w); update_net = false, sigma_by_voltage_level = levels)
        @test se0.objectiveJ === base_se.objectiveJ && se0.voltages == base_se.voltages && se0.residuals == base_se.residuals
      end
      # the same on the SmallGrid table, every second sigma cell emptied so
      # the default applies to those rows: the run without the key (the
      # configuration default) against runs that set it in the active
      # configuration, import and estimate alike
      sg = _smallgrid_import()
      sg_index = cgmesMeasurementKeys(sg)
      sg_rows = [MeasurementRow((f === :sigma && iseven(i) ? nothing : getfield(r, f) for f in fieldnames(MeasurementRow))...) for (i, r) in enumerate(readMeasurementTable(_SMALLGRID_TABLE))]
      sg_run(; kw...) = with_state_estimation_config(; update_net = false, kw...) do
        s = first(importMeasurementTable(sg_rows, sg_index).sets)
        w = deepcopy(sg.net)
        applyMeasurementSet!(w, s)
        (s, runse!(w))
      end
      sg_set, sg_se = sg_run()
      @test any(m -> sg_set.sigma_origin[m.id] === :default, sg_set.measurements)
      for levels in (Sparlectra.SESigmaLevel[], [L(vn_kv = 999, p_mw = 1.0, u_kv = 1.0)])
        s0, se0 = sg_run(sigma_by_voltage_level = levels)
        @test [m.sigma for m in s0.measurements] == [m.sigma for m in sg_set.measurements]
        @test se0.objectiveJ === sg_se.objectiveJ && se0.voltages == sg_se.voltages && se0.residuals == sg_se.residuals
      end
      # the configured table is the default of the import
      set_cfg = with_state_estimation_config(() -> only(importMeasurementTable(rows, index).sets); sigma_by_voltage_level = two)
      @test [m.sigma for m in set_cfg.measurements] == [m.sigma for m in set.measurements]

      # the generator writes the level sigma (U in kV: max(0.4, 0.5 % of the
      # reading) at 110 kV, the 20 kV row without rel_pct its absolute
      # sigma) and draws its noise with it; noise 0 reproduces the state to
      # 1e-6 pu with or without the table
      gen = generateMeasurementTableFromPF(net; noise = false, include_injections = true, sigma_by_voltage_level = two)
      u110 = only(filter(r -> r.type == "U" && r.node_mrid == "Moorau_110", gen))
      @test u110.sigma == max(0.4, 0.005 * u110.value)
      @test only(filter(r -> r.type == "P" && r.terminal_mrid == "Moorau_110_20:to", gen)).sigma == 0.3
      @test only(filter(r -> r.type == "Q" && r.terminal_mrid == "Moorau_Hassel:from", gen)).sigma == 0.4
      for table in (gen, exact)
        _, se_g = _estimate_table(net, table)
        @test se_g.converged && maximum(abs.(se_g.voltages .- Vpf)) < 1e-6
      end
      noisy_two = generateMeasurementTableFromPF(net; seed = 3, sigma_by_voltage_level = two)
      noisy_def = generateMeasurementTableFromPF(net; seed = 3, sigma_by_voltage_level = Sparlectra.SESigmaLevel[])
      plain = generateMeasurementTableFromPF(net; noise = false, sigma_by_voltage_level = Sparlectra.SESigmaLevel[])
      # the same random draw, scaled by each row's written sigma
      @test all(isapprox((a.value - p.value) / a.sigma, (b.value - p.value) / b.sigma; atol = 1e-8) for (a, b, p) in zip(noisy_two, noisy_def, plain))
      @test any(a.sigma != b.sigma for (a, b) in zip(noisy_two, noisy_def))
      # pseudo rows carry the level sigma where the level has a column: the
      # 20 kV load its absolute sigmas, the 110 kV load max(1.5, 0.5 %)
      loads = Set(k for (k, t) in index.terminals if t.kind === :injection && t.detail == "load")
      cut = filter(r -> !(r.terminal_mrid in loads), exact)
      pseudo = generatePseudoMeasurementTable(net, cut; sigma = 10.0, sigma_by_voltage_level = two)
      prow(key, typ) = only(filter(r -> r.terminal_mrid == key && r.type == typ, pseudo))
      @test prow("Ld_20.0@Hassel_20", "P").sigma == 0.3 && prow("Ld_20.0@Hassel_20", "Q").sigma == 0.4
      p110 = prow("Ld_110.0@Roggau_110", "P")
      @test p110.sigma == max(1.5, 0.005 * abs(p110.value))
      @test all(r -> r.sigma == 10.0, generatePseudoMeasurementTable(net, cut; sigma = 10.0, sigma_by_voltage_level = Sparlectra.SESigmaLevel[]))

      # a 380/110 kV transformer of sp_case188: the P row at its 110 kV end
      # takes the 110 kV row, the one at its 380 kV end the 380 kV row
      net188 = load_fixture_net("sp_case188")
      vn188(b) = net188.nodeVec[b].comp.cVN
      idx188 = nameMeasurementKeys(net188)
      is_trafo(t) = t.kind === :branch && (br = net188.branchVec[t.branchIdx]; br.ratio != 0.0 && Set((vn188(br.fromBus), vn188(br.toBus))) == Set((380.0, 110.0)))
      k = minimum(t.branchIdx for (_, t) in idx188.terminals if is_trafo(t))
      ends = [key for (key, t) in idx188.terminals if t.kind === :branch && t.branchIdx == k]
      trows = [MeasurementRow(i, "", "", key, "", "P", 50.0, nothing, "test", true, :none, "") for (i, key) in enumerate(ends)]
      tset = only(importMeasurementTable(trows, idx188; sigma_by_voltage_level = [L(vn_kv = 380, p_mw = 2.0), L(vn_kv = 110, p_mw = 1.0)]).sets)
      side(m) = m.direction === :from ? net188.branchVec[k].fromBus : net188.branchVec[k].toBus
      @test sort!([(vn188(side(m)), m.sigma) for m in tset.measurements]) == [(110.0, 1.0), (380.0, 2.0)]

      # the SV generator on the SmallGrid takes the table the same way: the
      # level sigma at the configured level, its own sigma elsewhere
      result = _smallgrid_import()
      cindex = cgmesMeasurementKeys(result)
      top = maximum(nd.comp.cVN for nd in result.net.nodeVec)
      sv = generateMeasurementTableFromSV(result; noise = false, sigma_by_voltage_level = [L(vn_kv = top, p_mw = 3.0, q_mvar = 4.0, u_kv = 1.0)])
      sv0 = generateMeasurementTableFromSV(result; noise = false, sigma_by_voltage_level = Sparlectra.SESigmaLevel[])
      @test length(sv) == length(sv0)
      at_top(r) = result.net.nodeVec[isempty(r.node_mrid) ? cindex.terminals[r.terminal_mrid].busIdx : cindex.nodes[r.node_mrid]].comp.cVN == top
      @test any(at_top, sv) && all(r.sigma == (r.type == "U" ? 1.0 : r.type == "P" ? 3.0 : 4.0) for r in sv if at_top(r))
      @test all(r.sigma == r0.sigma for (r, r0) in zip(sv, sv0) if !at_top(r))

      # the Web UI measurement generator (generateMeasurementsFromPF, CSV
      # v1) takes the table of the case configuration: a P, I or U row at
      # 110 kV carries the level sigma of its noise-free value and the same
      # noise draw scaled to it; Q at 110 kV (no column), the 20 kV rows and
      # the zero-injection constraints stay as without the key
      mktempdir() do d
        case = joinpath(d, "sp_case14.scf.json")
        cp(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"), case)
        opts = SparlectraApp.MeasurementGeneratorOptions(; noise = true, gross_k = 0.0, tap_steps = 0.0, include_i = true, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.0, seed = 42)
        gen_set(name) = begin
          out = joinpath(d, name)
          g = redirect_stdout(() -> SparlectraApp._se_generate_measurement_set(case, out, opts), devnull)
          w = load_fixture_net("sp_case14")
          readMeasurementTable!(w; file = out, zero_injection = false)
          truth = Dict(String(m.captures[1]) => parse(Float64, m.captures[2]) for m in eachmatch(r"truth_value,([^,\s]+),(\S+)", read(out, String)))
          (g, Dict(m.id => m for m in w.measurements), truth, w)
        end
        g0, m0, t0, w = gen_set("plain.csv")
        write(Sparlectra.case_config_path(case), "config_version: 1\nscope: case\ncase: sp_case14.scf.json\nstate_estimation:\n  sigma_by_voltage_level:\n    110:\n      p_mw: 1.5\n      i_a: 20\n      u_kv: 0.8\n      rel_pct: 0.5\n")
        g1, m1, t1, _ = gen_set("level.csv")
        @test g0.sigma_level_rows == 0 && g1.sigma_level_rows > 0
        # the same rows, except the current magnitudes the noise drew below
        # zero, which the table does not take (the draw differs with the sigma)
        @test all(k -> startswith(k, "I@"), symdiff(Set(keys(m0)), Set(keys(m1))))
        @test all(t0[k] == t1[k] for k in intersect(keys(t0), keys(t1)))
        lr = L(vn_kv = 110, p_mw = 1.5, i_a = 20, u_kv = 0.8, rel_pct = 0.5)
        vn_of(m) = w.nodeVec[Sparlectra._sigma_level_bus(w, m)].comp.cVN
        takes_level(id, m, t) = vn_of(m) == 110.0 && Sparlectra._sigma_table_type(m.typ) in ("P", "I", "U") && haskey(t, id) && !startswith(id, "ZI")
        pairs = [(id, a, m1[id]) for (id, a) in m0 if haskey(m1, id)]
        lvl = [(id, a, b) for (id, a, b) in pairs if takes_level(id, a, t0)]
        # one row of each level type by hand: sigma from the noise-free value
        # and the noise draw scaled to it
        for typ in (Sparlectra.PflowMeas, Sparlectra.ImagMeas, Sparlectra.VmMeas)
          id, a, b = first(sort!(filter(x -> x[2].typ == typ, lvl); by = first))
          t = t0[id]
          want = typ == Sparlectra.VmMeas ? max(0.8, 0.005 * t * 110.0) / 110.0 : max(typ == Sparlectra.PflowMeas ? 1.5 : 20.0, 0.005 * abs(t))
          @test b.sigma ≈ want rtol = 1e-12
          @test (b.value - t) / b.sigma ≈ (a.value - t) / a.sigma atol = 1e-6
        end
        # the other rows stay: a Q flow at 110 kV, a 20 kV row, a
        # zero-injection constraint
        rest = [(id, a, b) for (id, a, b) in pairs if !takes_level(id, a, t0)]
        for pick in ((id, a) -> a.typ == Sparlectra.QflowMeas && vn_of(a) == 110.0, (id, a) -> vn_of(a) == 20.0, (id, a) -> startswith(id, "ZI"))
          id, a, b = first(sort!(filter(x -> pick(x[1], x[2]), rest); by = first))
          @test b.sigma == a.sigma && b.value == a.value
        end
        # the rows of the written table that take the level sigma
        @test count(takes_level(id, b, t1) for (id, b) in m1) == g1.sigma_level_rows
      end
    end)()
  end

  @testset "measurement table: the Web UI generator writes the table" begin
    (function ()
      # the generator keeps its set construction (currents, current angles,
      # gross errors, zero-injection constraints) and writes the set as a
      # table, and the SE service runs that table
      mktempdir() do d
        for (case, label) in ((joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"), "sp14"), (_SMALLGRID_DIR, "smallgrid"))
          opts = SparlectraApp.MeasurementGeneratorOptions(; noise = true, gross_k = 8.0, gross_count = 2, tap_steps = 0.0, include_i = true, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.1, passive_as_zi = true, seed = 7)
          tbl = joinpath(d, "$(label).table.csv")
          g = redirect_stdout(() -> SparlectraApp._se_generate_measurement_set(case, tbl, opts), devnull)
          @test readline(tbl) == "# sparlectra-measurement-table v1" && isMeasurementTable(tbl)
          @test g.rows == length(g.measurements) - length(g.not_written)
          @test all(p -> p.problem === :bad_value, g.not_written)
          @test occursin("# truth_value,", read(tbl, String)) && occursin("zero_injection", read(tbl, String))
          # the table carries the generated set: value, sigma and flag of
          # every written row bit for bit, in the order of the set
          imported = SparlectraApp._se_import_case(case, Sparlectra.load_sparlectra_config())
          set = first(importMeasurementTable(readMeasurementTable(tbl), SparlectraAdapters._measurement_key_index(imported)).sets)
          skipped = Set(p.line for p in g.not_written)
          written = [m for (k, m) in enumerate(g.measurements) if !(k in skipped)]
          @test length(written) == length(set.measurements)
          @test all(x.typ == y.typ && x.value === y.value && x.sigma === y.sigma && x.active == y.active for (x, y) in zip(written, set.measurements))
          # the SE service runs the table
          rb = run_with_expected_warnings(() -> SparlectraApp.to_dict(redirect_stdout(devnull) do
            SparlectraApp._run_state_estimation_service(case, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, "$(label)_table"), "$(label)_table", tbl)
          end), [r"topology precheck"])
          @test rb["status"] == "succeeded"
        end
      end
    end)()
  end


  @testset "measurement table: SE service switch" begin
    (function ()
      mktempdir() do d
        # off: the table is refused and the key is named
        cfg_off = joinpath(d, "table_off.yaml")
        write(cfg_off, "config_version: 1\nstate_estimation:\n  measurement_table: false\n")
        off = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg_off, joinpath(d, "off"), "table_off", _SMALLGRID_TABLE)
        end
        d_off = SparlectraApp.to_dict(off)
        @test d_off["status"] == "failed"
        @test occursin("state_estimation.measurement_table", d_off["message"])
        # on: the first set is estimated, the import report is an artifact.
        # The sigma table names only a level the SmallGrid does not have, so
        # the numbers stay those without it and the run reports the level
        cfg = joinpath(d, "table_on.yaml")
        write(cfg, "config_version: 1\nstate_estimation:\n  measurement_table: true\n  sigma_by_voltage_level:\n    999:\n      p_mw: 1.0\n")
        on = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "on"), "table_on", _SMALLGRID_TABLE)
        end
        d_on = SparlectraApp.to_dict(on)
        @test d_on["status"] == "succeeded"
        @test d_on["metadata"]["se_measurement_rows"] == 862
        report = read(joinpath(d, "on", "measurement_import.txt"), String)
        @test occursin("2 set(s)", report) && occursin("unknown_key 1", report)
        # per nominal voltage: the measurements and where their sigma came
        # from, in the metadata, run.log and se_diagnostics.md; the 999 kV
        # row is a note, not an error
        lvl = d_on["metadata"]["se_sigma_by_voltage_level"]
        sg_levels = sort!(unique([nd.comp.cVN for nd in _smallgrid_import().net.nodeVec]); rev = true)
        @test [r["vn_kv"] for r in lvl] == sg_levels
        @test all(r -> r["measurements"] == r["sigma_row"] + r["sigma_level"] + r["sigma_default"] && r["sigma_level"] == 0 && !r["configured"], lvl)
        @test sum(r["measurements"] for r in lvl) == 862
        @test d_on["metadata"]["se_sigma_levels_not_in_case"] == [999.0]
        on_log = read(joinpath(d, "on", "run.log"), String)
        @test occursin("999.0 kV is configured in `state_estimation.sigma_by_voltage_level`, but no bus of this case has that nominal voltage", on_log)
        @test occursin(string(sg_levels[1], " kV: "), on_log)
        @test occursin("## Measurement sigma by voltage level", read(joinpath(d, "on", "se_diagnostics.md"), String))
        # no finding of the topology pre-check, no se_topology.csv
        @test isempty(d_on["metadata"]["se_topology_findings"])
        @test !isfile(joinpath(d, "on", "se_topology.csv"))
        # state_estimation.zero_injection on (the default): the passive buses
        # without an injection row get ZI pairs, counted in the report, the
        # log and the metadata, and written to the run's measurements.csv
        # as node rows with the source token zero_injection; off adds none
        # and estimates the 862 rows of the table alone
        zi_on = d_on["metadata"]["se_zero_injection_rows"]
        @test zi_on > 0 && iseven(zi_on)
        @test occursin("zero-injection rows $(zi_on)", report)
        @test occursin("zero injection: $(zi_on) row(s) added", read(joinpath(d, "on", "run.log"), String))
        art = joinpath(d, "on", "measurements.csv")
        art_rows = readMeasurementTable(art)
        @test count(r -> r.source == "se_run;zero_injection", art_rows) == zi_on
        # the artifact is the estimated set as a table: read back with the
        # run's mRID index it gives the first set of the input table plus the
        # zero-injection rows, bitwise in value and sigma (redundant U at
        # busbar sections and bus sums of several prosumers included), and
        # an estimation on the artifact gives the same J
        @test length(unique(r.timestamp for r in art_rows)) == 1
        back = _smallgrid_import()
        back_set = readMeasurementTable!(back.net; file = art, index = cgmesMeasurementKeys(back), zero_injection = false)
        @test isempty(back_set.problems)
        ref = _smallgrid_import()
        applyMeasurementSet!(ref.net, first(importMeasurementTable(readMeasurementTable(_SMALLGRID_TABLE), cgmesMeasurementKeys(ref)).sets); zero_injection = true)
        mkey(m) = (m.id, m.typ, m.busIdx, m.branchIdx, m.direction, m.active, m.zero_injection, reinterpret(UInt64, m.value), reinterpret(UInt64, m.sigma))
        @test sort!(mkey.(ref.net.measurements)) == sort!(mkey.(back.net.measurements))
        on2 = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "on2"), "table_on2", art)
        end
        d_on2 = SparlectraApp.to_dict(on2)
        @test d_on2["status"] == "succeeded"
        @test d_on2["metadata"]["se_objective"] === d_on["metadata"]["se_objective"]
        @test d_on2["metadata"]["se_zero_injection_rows"] == 0
        # the verdict: one line per table row, joined by its line number
        verdict = run_csv(joinpath(d, "on", "measurements_verdict.csv"))
        @test length(verdict.rows) == length(art_rows)
        @test [Int(verdict.number(first(row))) for row in verdict.rows] == [r.line for r in art_rows]
        cfg_zoff = joinpath(d, "table_zi_off.yaml")
        write(cfg_zoff, "config_version: 1\nstate_estimation:\n  measurement_table: true\n  zero_injection: off\n")
        zoff = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg_zoff, joinpath(d, "zoff"), "table_zoff", _SMALLGRID_TABLE)
        end
        d_zoff = SparlectraApp.to_dict(zoff)
        @test d_zoff["status"] == "succeeded"
        @test d_zoff["metadata"]["se_measurement_rows"] == 862
        @test d_zoff["metadata"]["se_zero_injection_rows"] == 0
        @test occursin("zero-injection rows 0", read(joinpath(d, "zoff", "measurement_import.txt"), String))
        @test !any(r -> occursin("zero_injection", r.source), readMeasurementTable(joinpath(d, "zoff", "measurements.csv")))
        @test !haskey(d_on["metadata"], "se_duplicate_rows")
        # a second U row of the first set on a busbar section of a measured
        # node is redundancy the table allows: no duplicate finding for the run
        index = cgmesMeasurementKeys(_smallgrid_import())
        rows = readMeasurementTable(_SMALLGRID_TABLE)
        t1 = rows[1].timestamp
        tn_row = first(r for r in rows if r.timestamp == t1 && r.type == "U" && r.valid)
        bbs = first(sort!([k for (k, b) in index.nodes if b == index.nodes[tn_row.node_mrid] && k != tn_row.node_mrid && !any(r -> r.node_mrid == k, rows)]))
        red = joinpath(d, "redundant.table.csv")
        writeMeasurementTable(red, vcat(rows, [MeasurementRow(0, t1, "", "", bbs, "U", tn_row.value, tn_row.sigma, "test", true, :none, "")]))
        r2 = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "red"), "table_red", red)
        end)
        @test r2["status"] == "succeeded"
        @test r2["metadata"]["se_measurement_rows"] == 863
        @test !haskey(r2["metadata"], "se_duplicate_rows")
        # The same run with the voltage and balance thresholds of the
        # topology pre-check at 0.01 sigma turns the noise of the set into
        # findings: one row per finding in se_topology.csv, linked above the
        # table of the result page.
        # state_estimation.last_value on: run.log names per timestamp the
        # values filled and the oldest timestamp used (a U row of the second
        # set left out, 60 min after the first: at the limit, filled); a row
        # of the estimated set marked last_value keeps its source in
        # measurements.csv and its origin in measurements_verdict.csv
        t2 = first(r.timestamp for r in rows if r.timestamp != t1)
        u_rows = [r for r in rows if r.timestamp == t1 && r.type == "U" && r.valid && r.problem === :none]
        tagged, dropped = u_rows[1], u_rows[2]
        @test any(r -> r.timestamp == t2 && r.node_mrid == dropped.node_mrid && r.type == "U" && r.valid, rows)
        lv_rows = [r === tagged ? MeasurementRow(r.line, r.timestamp, r.measurement_mrid, r.terminal_mrid, r.node_mrid, r.type, r.value, r.sigma, "last_value;2026-01-01T11:00Z", true, :none, "", r.value_text, r.sigma_text) : r
                   for r in rows if !(r.timestamp == t2 && r.node_mrid == dropped.node_mrid && r.type == "U")]
        lv_table = joinpath(d, "last_value.table.csv")
        writeMeasurementTable(lv_table, lv_rows)
        cfg_lv = joinpath(d, "table_lv.yaml")
        write(cfg_lv, "config_version: 1\nstate_estimation:\n  measurement_table: true\n  topology_voltage_k: 0.01\n  topology_kcl_k: 0.01\n  last_value:\n    enabled: true\n")
        lv_imp = importMeasurementTable(readMeasurementTable(lv_table), index; last_value = Sparlectra.LastValueConfig(enabled = true))
        @test length(lv_imp.last_value) == 1 && lv_imp.last_value[1].filled >= 1
        lv = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg_lv, joinpath(d, "lv"), "table_lv", lv_table)
        end)
        @test lv["status"] == "succeeded"
        @test occursin("measurements: last values at $(t2): $(lv_imp.last_value[1].filled) value(s) filled, oldest from $(t1)", read(joinpath(d, "lv", "run.log"), String))
        lv_art = readMeasurementTable(joinpath(d, "lv", "measurements.csv"))
        tagged_art = only(r for r in lv_art if startswith(r.source, "last_value;2026-01-01T11:00Z"))
        lv_verdict = run_csv(joinpath(d, "lv", "measurements_verdict.csv"))
        vrow = only(row for row in lv_verdict.rows if row[1] == string(tagged_art.line))
        @test vrow[findfirst(==("origin"), lv_verdict.header)] == "last_value"
        # the second timestamp (se_timestamp), with the U row of `dropped`
        # missing there: with last_value on the U of t1 stands in (row of
        # measurements.csv at t2, source last_value;t1, origin last_value in
        # the verdict); with it off the U stays a gap. The run names the
        # set in run.log and the metadata, the default run takes the first
        # set, and naming the first set gives the same J bit for bit.
        is_dropped(r) = r.node_mrid == dropped.node_mrid && r.type == "U"
        on_t1 = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "on_t1"), "table_on_t1", _SMALLGRID_TABLE; timestamp = t1)
        end)
        @test on_t1["metadata"]["se_objective"] === d_on["metadata"]["se_objective"]
        @test on_t1["metadata"]["se_measurement_timestamp"] == d_on["metadata"]["se_measurement_timestamp"] == t1
        lv2 = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg_lv, joinpath(d, "lv2"), "table_lv2", lv_table; timestamp = t2)
        end)
        @test lv2["status"] == "succeeded"
        @test lv2["metadata"]["se_measurement_timestamp"] == t2
        lv2_log = read(joinpath(d, "lv2", "run.log"), String)
        @test occursin("estimating set $(t2): ", lv2_log)
        @test occursin("note: the other sets of the table are not estimated in this run: $(t1)", lv2_log)
        lv2_art = readMeasurementTable(joinpath(d, "lv2", "measurements.csv"))
        @test all(r -> r.timestamp == t2, lv2_art)
        filled_u = only(r for r in lv2_art if is_dropped(r))
        @test filled_u.source == "last_value;$(t1)" && filled_u.value == dropped.value
        lv2_verdict = run_csv(joinpath(d, "lv2", "measurements_verdict.csv"))
        @test only(row for row in lv2_verdict.rows if row[1] == string(filled_u.line))[findfirst(==("origin"), lv2_verdict.header)] == "last_value"
        gap2 = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "gap2"), "table_gap2", lv_table; timestamp = t2)
        end)
        @test gap2["status"] == "succeeded"
        @test !any(is_dropped, readMeasurementTable(joinpath(d, "gap2", "measurements.csv")))
        @test !any(r -> startswith(r.source, "last_value;$(t1)"), readMeasurementTable(joinpath(d, "gap2", "measurements.csv")))
        # a timestamp the table does not have is named with the ones it has
        none = SparlectraApp.to_dict(redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(_SMALLGRID_DIR, cfg, joinpath(d, "none"), "table_none", lv_table; timestamp = "2030-01-01T00:00Z")
        end)
        @test none["status"] == "failed" && occursin("no measurement set with timestamp 2030-01-01T00:00Z; the table has $(t1), $(t2)", none["message"])
        topo = lv["metadata"]["se_topology_findings"]
        @test !isempty(topo)
        topo_csv = run_csv(joinpath(d, "lv", "se_topology.csv"))
        @test topo_csv.header == ["stage", "kind", "severity", "location", "evidence"]
        @test length(topo_csv.rows) == length(topo)
        topo_page = SparlectraApp._webui_se_topology_section(Dict{String,Any}("run_id" => "table_lv", "output_dir" => joinpath(d, "lv"), "success" => true, "metadata" => lv["metadata"]))
        @test occursin("/powerflow/artifact/table_lv/se_topology.csv", topo_page)
        # A set without a timestamp behind a set with one (the shipped
        # sp_case5 table, its rows once at 12:00Z and once without a
        # timestamp). The request value "(no timestamp)" picks the second
        # set, which 1.1.0 could not name; the default takes the first. The
        # placement run records its set, so "another kind or target" on its
        # result page repeats it on that set (1.1.0 recorded none).
        scf = joinpath(pkgdir(Sparlectra), "data", "scf")
        case5 = joinpath(scf, "sp_case5.scf.json")
        lines5 = readlines(joinpath(scf, "sp_case5.measurements.csv"))
        hdr = findfirst(l -> startswith(l, "timestamp,"), lines5)
        data5 = filter(!isempty, lines5[(hdr+1):end])
        two = joinpath(d, "sp_case5.two.measurements.csv")
        write(two, join(vcat(lines5[1:hdr], ["2026-01-01T12:00Z" * l for l in data5], data5), "\n") * "\n")
        se5(tag; kw...) = SparlectraApp.to_dict(_se_run_quiet(() -> redirect_stdout(() -> SparlectraApp._run_state_estimation_service(case5, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, tag), tag, two; kw...), devnull)))
        first5 = se5("ts_first")
        none5 = se5("ts_none"; timestamp = Sparlectra.MEASUREMENT_SET_NO_TIMESTAMP)
        @test (first5["status"], first5["metadata"]["se_measurement_timestamp"]) == ("succeeded", "2026-01-01T12:00Z")
        @test (none5["status"], none5["metadata"]["se_measurement_timestamp"]) == ("succeeded", "")
        @test occursin("estimating set (no timestamp): ", read(joinpath(d, "ts_none", "run.log"), String))
        @test ("se_timestamp" => Sparlectra.MEASUREMENT_SET_NO_TIMESTAMP) in SparlectraApp._webui_se_rerun_fields(none5)
        for (tag, ts, want) in (("pl_first", "2026-01-01T12:00Z", "2026-01-01T12:00Z"), ("pl_none", Sparlectra.MEASUREMENT_SET_NO_TIMESTAMP, ""))
          pl = SparlectraApp.to_dict(redirect_stdout(() -> SparlectraApp._run_se_placement_service(case5, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, tag), tag, two; kind = :injection, target = :observable, timestamp = ts), devnull))
          @test (tag, pl["status"], pl["metadata"]["se_measurement_timestamp"]) == (tag, "succeeded", want)
          @test (tag, ("se_timestamp" => ts) in SparlectraApp._webui_se_rerun_fields(pl)) == (tag, true)
        end
        # the library reader selects with the same helper and names the
        # sets with the same label as the service
        net5 = importSCF(case5)
        @test readMeasurementTable!(net5; file = two, timestamp = Sparlectra.MEASUREMENT_SET_NO_TIMESTAMP).timestamp == ""
        miss = @test_throws ArgumentError readMeasurementTable!(net5; file = two, timestamp = "2030-01-01T00:00Z")
        @test occursin("the table has 2026-01-01T12:00Z, (no timestamp)", miss.value.msg)
        # a placement on the measurements of the case file refuses a
        # timestamp like the SE service (1.1.0 ignored it)
        plc = SparlectraApp.to_dict(redirect_stdout(() -> SparlectraApp._run_se_placement_service(case5, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, "pl_case"), "pl_case", joinpath(d, "no_such.csv"); kind = :injection, target = :observable, timestamp = "2026-01-01T12:00Z"), devnull))
        @test (plc["status"], plc["reason"]) == ("failed", "invalid_measurements")
        @test occursin("takes the measurements of the case file", plc["message"])
        # a set whose every row is inactive: the observability check throws
        # the named error, the service reports invalid_measurements
        inactive = joinpath(d, "sp_case5.inactive.measurements.csv")
        hcols = split(lines5[hdr], ',')
        kv = findfirst(==("valid"), hcols)
        @test kv !== nothing
        write(inactive, join(vcat(lines5[1:hdr], [join([k == kv ? "false" : c for (k, c) in enumerate(split(l, ','; keepempty = true))], ",") for l in data5]), "\n") * "\n")
        off5 = SparlectraApp.to_dict(_se_run_quiet(() -> redirect_stdout(() -> SparlectraApp._run_state_estimation_service(case5, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, "inactive"), "inactive", inactive), devnull)))
        @test (off5["status"], off5["reason"]) == ("failed", "invalid_measurements")
        @test occursin("no active measurements", off5["message"])
        netI = importSCF(case5)
        readMeasurementTable!(netI; file = inactive, zero_injection = false)
        @test_throws Sparlectra.SENoActiveMeasurementsError evaluate_global_observability(netI)
      end
    end)()
  end
end
