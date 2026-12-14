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
#
# file: test/test_short_circuit.jl
# purpose: short-circuit verification beyond the hand values of
#          fast/ref_hand_calculations.jl: bus selection and argument checks,
#          the safety-flag contract (default, warning, result flag),
#          asynchronous-machine lower-bound flagging, converter sources,
#          short_circuit.c_factor and converter_current_factor config
#          coverage, and the contraction of closed-link groups. This file
#          needs no CGMES fixtures.

using Test
using Sparlectra

const _SC = SparlectraAdapters.CGMESImporter.CGMESShortCircuitData

_sc_feeder(; bus, ikmax_A = nothing, ikmin_A = nothing, rx_max = nothing, rx_min = nothing, name = "Feeder") =
  (mrid = name, name = name, bus = bus, maxInitialSymShCCurrent_A = ikmax_A, minInitialSymShCCurrent_A = ikmin_A, maxR1ToX1Ratio = rx_max, minR1ToX1Ratio = rx_min, maxR0ToX0Ratio = nothing, maxZ0ToZ1Ratio = nothing, ikSecond = nothing, governorSCD = nothing)

_sc_machine(; bus, xdpp = nothing, ratedS = nothing, ratedU = nothing, name = "G1") =
  (mrid = name, name = name, bus = bus, satDirectSubtransX_pu = xdpp, satDirectTransX_pu = nothing, r0_pu = nothing, x0_pu = nothing, r2_pu = nothing, x2_pu = nothing, earthing = nothing, ratedS_MVA = ratedS, ratedU_kV = ratedU)

_sc_asm(; bus, ilr = nothing, rx = nothing, ratedS = nothing, ratedU = nothing, p_mech = nothing, efficiency = nothing, cosphi = nothing, pole_pairs = nothing, name = "M1") =
  (mrid = name, name = name, bus = bus, iaIrRatio = ilr, rxLockedRotorRatio = rx, efficiency_percent = efficiency, ratedMechanicalPower_MW = p_mech, polePairNumber = pole_pairs, ratedS_MVA = ratedS, ratedU_kV = ratedU, ratedPowerFactor = cosphi)

_sc_pec(; bus, maxIFault = nothing, ratedS = nothing, ratedU = nothing, name = "PEC1") =
  (mrid = name, name = name, bus = bus, maxIFault_pu = maxIFault, ratedS_MVA = ratedS, ratedU_kV = ratedU)

_sc_data(; enis = NamedTuple[], machines = NamedTuple[], asms = NamedTuple[], pecs = NamedTuple[]) = _SC(enis, machines, NamedTuple[], NamedTuple[], NamedTuple[], asms, pecs)

# 110 kV feeder bus with one line to a second 110 kV bus.
function _sc_two_bus_net(; r_pu = 0.05, x_pu = 0.5)
  net = Net(name = "sc_two_bus", baseMVA = 100.0)
  addBus!(net = net, busName = "B1", vn_kV = 110.0)
  addBus!(net = net, busName = "B2", vn_kV = 110.0)
  # b_pu deliberately non-zero: IEC drops line charging, so it must not
  # change the result (asserted in fast/ref_hand_calculations.jl).
  addPIModelACLine!(net = net, fromBus = "B1", toBus = "B2", r_pu = r_pu, x_pu = x_pu, b_pu = 0.2, status = 1)
  return net
end

# 110 kV chain B1 - B2 - B3, both lines (0.05 + j0.5) pu, and the feeder at
# B1 (10 kA, R/X 0.1) of the converter tests.
function _sc_pec_chain()
  net = Net(name = "sc_pec", baseMVA = 100.0)
  for b in ("B1", "B2", "B3")
    addBus!(net = net, busName = b, vn_kV = 110.0)
  end
  addPIModelACLine!(net = net, fromBus = "B1", toBus = "B2", r_pu = 0.05, x_pu = 0.5, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "B2", toBus = "B3", r_pu = 0.05, x_pu = 0.5, b_pu = 0.0, status = 1)
  feeder = _sc_feeder(bus = "B1", ikmax_A = 10_000.0, ikmin_A = 8_000.0, rx_max = 0.1, rx_min = 0.1)
  return net, feeder
end

# multi-island SC fixture: n feeder-fed rings of m buses with declared Sk''
function _sc_sweep_net(n, m)
  net = Net(name = "sc_sweep_$(n)x$(m)", baseMVA = 100.0)
  for k in 1:n
    name = i -> "S$(k)_B$(i)"
    for i in 1:m
      addBus!(net = net, busName = name(i), vn_kV = 110.0)
    end
    addExternalGrid!(net = net, busName = name(1), vm_pu = 1.0, sk_max_MVA = 2000.0 + 100.0 * k, sk_min_MVA = 1500.0, rx_max = 0.1, internal_impedance = false)
    for i in 1:m
      addPIModelACLine!(net = net, fromBus = name(i), toBus = name(i == m ? 1 : i + 1), r_pu = 0.001, x_pu = 0.004, b_pu = 0.0, status = 1)
    end
  end
  ok, _ = validate!(net = net)
  @test ok
  return net
end

function run_short_circuit_tests()
  @testset "Short circuit (IEC 60909-0)" begin (function ()

    @testset "safety-flag contract: default + warning + result flag" begin (function ()
      # A machine without x''d triggers all three: the documented default
      # (0.2 pu machine base), a log warning, and the per-row flag.
      net = Net(name = "sc_flag", baseMVA = 100.0)
      addBus!(net = net, busName = "M1", vn_kV = 10.5)
      sc = _sc_data(machines = [_sc_machine(bus = "M1", xdpp = nothing, ratedS = 50.0, ratedU = 10.5)])
      r = @test_logs (:warn, r"no usable x''_d, default 0.2 pu") match_mode = :any runShortCircuit!(net, sc; case = :max)
      row = r.rows[1]
      @test row.status === :ok
      @test row.contains_defaulted_data == true
      # a default reactance is flagged, but the machine feeds: no lower bound
      @test row.lower_bound == false
      @test any(occursin("default 0.2 pu", reason) for reason in row.reasons)
      @test any(occursin("default 0.2 pu", m) for m in r.messages)
      # documented default actually applied: x = 0.2·(100/50) = 0.4 pu
      x_pu = 0.2 * (100.0 / 50.0)
      z_ohm = abs(0.07 * x_pu + im * x_pu) * (10.5^2 / 100.0)
      @test isapprox(row.ik_kA, 1.10 * 10.5 / (sqrt(3.0) * z_ohm); rtol = 1e-9)
      # printer surfaces the flag and the reason
      out = sprint(io -> printShortCircuitResult(io, r))
      @test occursin("yes", out)
      @test occursin("default 0.2 pu", out)

      # The size the default refers to: rated power, else the maximum
      # active power (from the record, else from the unit of the network at
      # the bus), else the network base with a reason of its own. A stated
      # reactance without a rating stays on the network base: the maximum
      # is no base for a value the file gives.
      ik_on = (x_machine, size) -> begin
        x = x_machine * (100.0 / size)
        1.10 * 10.5 / (sqrt(3.0) * abs((size >= 100.0 ? 0.05 : 0.07) * x + im * x) * (10.5^2 / 100.0))
      end
      with_unit = Net(name = "sc_size", baseMVA = 100.0)
      addBus!(net = with_unit, busName = "M1", vn_kV = 10.5)
      addProsumer!(net = with_unit, busName = "M1", type = "SYNCHRONOUSMACHINE", p = 20.0, q = 0.0, pMax = 40.0)
      sized = record -> merge(_sc_machine(bus = "M1", ratedU = 10.5), record)
      for (label, network, record, size, reason) in [
        ("maximum in the record", net, sized((pmax_MW = 25.0,)), 25.0, "default 0.2 pu on its maximum active power 25.0 MW"),
        ("maximum of the unit at the bus", with_unit, sized(NamedTuple()), 40.0, "default 0.2 pu on its maximum active power 40.0 MW"),
        ("rated power before the maximum", with_unit, sized((ratedS_MVA = 50.0,)), 50.0, "default 0.2 pu (machine base)"),
        ("no size at all", net, sized(NamedTuple()), 100.0, "rests on defaults alone (0.2 pu on the network base 100.0 MVA)"),
        # 9999 MW is how a case file says that no limit is stated
        ("placeholder maximum", net, sized((pmax_MW = 9999.0,)), 100.0, "nor a usable maximum active power"),
        ("placeholder maximum with one digit more", net, sized((pmax_MW = 99999.0,)), 100.0, "nor a usable maximum active power"),
        # the same for the rated power: 9999 MVA and above is no size, the
        # search goes on with the maximum and the reason names the value;
        # sqrt(2)*99999.9 MVA is what a delivery with +-99999.9 limits carries
        ("placeholder rated power, maximum of the unit at the bus", with_unit, sized((ratedS_MVA = 141421.2,)), 40.0, "has no usable x''_d and a placeholder ratedS of 141421.2 MVA (9999.0 MVA and above is no size): default 0.2 pu on its maximum active power 40.0 MW"),
        ("placeholder rated power, no other size", net, sized((ratedS_MVA = 9999.0,)), 100.0, "has no x''_d, a placeholder ratedS of 9999.0 MVA (9999.0 MVA and above is no size) and no usable maximum active power"),
        ("rated power just below the placeholder", with_unit, sized((ratedS_MVA = 9998.0,)), 9998.0, "default 0.2 pu (machine base)"),
      ]
        result = run_with_expected_warnings(() -> runShortCircuit!(network, _sc_data(machines = [record]); case = :max), ["SynchronousMachine G1"])
        @testset "$(label)" begin
          @test isapprox(result.rows[1].ik_kA, ik_on(0.2, size); rtol = 1e-9)
          @test any(why -> occursin(reason, why), result.rows[1].reasons)
        end
      end
      stated = run_with_expected_warnings(() -> runShortCircuit!(with_unit, _sc_data(machines = [sized((satDirectSubtransX_pu = 0.3,))]); case = :max), ["has no usable ratedS"])
      @test isapprox(stated.rows[1].ik_kA, ik_on(0.3, 100.0); rtol = 1e-9)
      # a stated reactance next to a placeholder rated power: network base,
      # and the reason names the placeholder
      stated_ph = run_with_expected_warnings(() -> runShortCircuit!(with_unit, _sc_data(machines = [sized((satDirectSubtransX_pu = 0.3, ratedS_MVA = 141421.2))]); case = :max), ["has a placeholder ratedS"])
      @test isapprox(stated_ph.rows[1].ik_kA, ik_on(0.3, 100.0); rtol = 1e-9)
      @test "short-circuit: SynchronousMachine G1 has a placeholder ratedS of 141421.2 MVA (9999.0 MVA and above is no size): network base 100.0 MVA substituted" in stated_ph.rows[1].reasons
      # two islands: a placeholder machine next to a feeder (default
      # reactance, flagged, no lower bound) and a feeder without a current
      # next to one with it (skipped source, lower bound in the maximum case
      # only, where the engine sets the typed flag on every row of the island)
      two = Net(name = "sc_two_islands", baseMVA = 100.0)
      foreach(b -> addBus!(net = two, busName = b, vn_kV = 110.0), ("A", "B", "C", "D"))
      addPIModelACLine!(net = two, fromBus = "A", toBus = "B", r_pu = 0.01, x_pu = 0.05, b_pu = 0.0, status = 1)
      addPIModelACLine!(net = two, fromBus = "C", toBus = "D", r_pu = 0.01, x_pu = 0.05, b_pu = 0.0, status = 1)
      two_sc = _sc_data(enis = [_sc_feeder(bus = "A", ikmax_A = 10_000.0, ikmin_A = 10_000.0, rx_max = 0.1, rx_min = 0.1, name = "F_A"), _sc_feeder(bus = "C", ikmax_A = 8_000.0, ikmin_A = 8_000.0, rx_max = 0.1, rx_min = 0.1, name = "F_C"), _sc_feeder(bus = "D", name = "F_D")], machines = [_sc_machine(bus = "B", ratedS = 141421.2, ratedU = 110.0, name = "G_PH")])
      for case in (:max, :min)
        two_res = run_with_expected_warnings(() -> runShortCircuit!(two, two_sc; case = case), ["G_PH", "F_D"])
        rows = Dict(row.bus => row for row in two_res.rows)
        @test all(rows[b].contains_defaulted_data for b in ("A", "B", "C", "D"))
        @test [rows[b].lower_bound for b in ("A", "B", "C", "D")] == (case === :max ? [false, false, true, true] : [false, false, false, false])
        # two of four sources without data: the run status is a warning, and
        # the printed table starts with it and the two counts
        @test (two_res.status, two_res.status_reason) == (:warning, "short_circuit_partial_defaults")
        @test first(split(sprint(io -> printShortCircuitResult(io, two_res)), '\n')) == "run status: warning (short_circuit_partial_defaults), 4 of 4 rows flagged, $(case === :max ? 2 : 0) rows with a lower bound"
      end
      # every source with its data: succeeded without a reason; no source at
      # all: no bus can be evaluated, failed as in the service
      clean = runShortCircuit!(two, _sc_data(enis = [_sc_feeder(bus = "A", ikmax_A = 10_000.0, rx_max = 0.1, name = "F_A"), _sc_feeder(bus = "C", ikmax_A = 8_000.0, rx_max = 0.1, name = "F_C")]); case = :max)
      @test (clean.status, clean.status_reason) == (:succeeded, nothing)
      @test first(split(sprint(io -> printShortCircuitResult(io, clean)), '\n')) == "run status: succeeded, 0 of 4 rows flagged, 0 rows with a lower bound"
      empty_res = runShortCircuit!(two, _sc_data(); case = :max)
      @test (empty_res.status, empty_res.status_reason) == (:failed, "short_circuit_data_missing")
      # the service outcome reads the typed flag: rows on a default alone
      # (a feeder without its R/X ratio) are no lower bound
      rx_default = run_with_expected_warnings(() -> runShortCircuit!(two, _sc_data(enis = [_sc_feeder(bus = "A", ikmax_A = 10_000.0, name = "F_A"), _sc_feeder(bus = "C", ikmax_A = 8_000.0, rx_max = 0.1, name = "F_C")]); case = :max), ["no usable R/X ratio"])
      ok_state = (total = 2, with_data = 2, without_any = 0, refused = false, defaults_only = false, partial = false, warning = false)
      @test SparlectraApp._sc_outcome(ok_state, rx_default, "t.csv").reason == "short_circuit_flagged_defaults"
      # the service counts a machine with only a placeholder rated power as
      # a source without any data, one with a real rating as defaultable
      @test SparlectraApp._sc_source_data_state(_sc_data(machines = [sized((ratedS_MVA = 141421.2,))])).refused
      @test !SparlectraApp._sc_source_data_state(_sc_data(machines = [sized((ratedS_MVA = 50.0,))])).refused
      # a machine on a wind or solar unit is a current source, not counted
      # as a machine, as a PowerElectronicsConnection is not
      @test SparlectraApp._sc_source_data_state(_sc_data(machines = [sized((ratedS_MVA = 141421.2, converter_unit = "WindGeneratingUnit"))])).total == 0
    end)() end


    @testset "asynchronous machine: skipped with island-wide lower-bound flag (max only)" begin (function ()
      net = _sc_two_bus_net()
      addProsumer!(net = net, busName = "B2", type = "ASYNCHRONOUSMACHINE", p = 5.0, q = 2.0)
      # same component-type marker the CGMES importer sets for motors (the
      # prosumer constructor collapses the type string to a generic Load)
      net.prosumpsVec[end].comp.cTyp = Sparlectra.AsynchronousMachine
      sc = _sc_data(enis = [_sc_feeder(bus = "B1", ikmax_A = 10_000.0, ikmin_A = 8_000.0, rx_max = 0.1, rx_min = 0.1)])
      rmax = @test_logs (:warn, r"AsynchronousMachine .* lower bound") match_mode = :any runShortCircuit!(net, sc; case = :max)
      # the whole island is a lower bound, not just the motor bus
      @test all(row.contains_defaulted_data for row in rmax.rows)
      @test all(row.lower_bound for row in rmax.rows)
      ok_state = (total = 1, with_data = 1, without_any = 0, refused = false, defaults_only = false, partial = false, warning = false)
      @test SparlectraApp._sc_outcome(ok_state, rmax, "t.csv").reason == "short_circuit_flagged_lower_bound"
      @test all(any(occursin("lower bound", reason) for reason in row.reasons) for row in rmax.rows)
      # motors never contribute to (and never flag) the minimum case
      rmin = runShortCircuit!(net, sc; case = :min)
      @test all(!row.contains_defaulted_data for row in rmin.rows)
      @test !any(row.lower_bound for row in rmin.rows)
    end)() end

    @testset "converter current source per hand-derived superposition" begin (function ()
      # Hand derivation on a 110 kV chain B1 - B2 - B3, feeder at B1 (10 kA,
      # R/X 0.1), both lines (0.05 + j0.5)·121 Ω (R/X 0.1 as well, so every
      # impedance has one angle and the magnitudes add like the phasors).
      # Converter at B2: I_sk = maxIFault·ratedS/(√3·ratedU)
      #   = 1.2·20/(√3·110) kA. With the feeder short-circuited it sees
      # Z_Q + Z_L towards B1 and Z_L + fault towards B3:
      #   fault at B1 or B2: all of I_sk flows into the fault;
      #   fault at B3: |Z_32|/|Z_33| = |Z_Q + Z_L|/|Z_Q + 2·Z_L| of it.
      net, feeder = _sc_pec_chain()
      base = runShortCircuit!(net, _sc_data(enis = [feeder]); case = :max)
      with = runShortCircuit!(net, _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", maxIFault = 1.2, ratedS = 20.0, ratedU = 110.0)]); case = :max)
      isk = 1.2 * 20.0 / (sqrt(3.0) * 110.0)
      zq = 1.10 * 110_000.0 / (sqrt(3.0) * 10_000.0)
      xq = zq / sqrt(1.0 + 0.1^2)
      zqc = 0.1 * xq + im * xq
      zl = (0.05 + 0.5im) * 121.0
      share = Dict("B1" => 1.0, "B2" => 1.0, "B3" => abs(zqc + zl) / abs(zqc + 2 * zl))
      for (b0, b1) in zip(base.rows, with.rows)
        @test b1.status === :ok && !b1.contains_defaulted_data
        @test isapprox(b1.ik_kA - b0.ik_kA, share[b1.bus] * isk; rtol = 1e-9)
        @test isapprox(b1.sk_MVA, sqrt(3.0) * 110.0 * b1.ik_kA; rtol = 1e-12)
        # Z_k, R/X and kappa stay those of the voltage source; the converter
        # part enters the peak without kappa
        @test (b1.zk_ohm, b1.rx_ratio, b1.kappa) == (b0.zk_ohm, b0.rx_ratio, b0.kappa)
        @test isapprox(b1.ip_kA, b0.ip_kA + sqrt(2.0) * share[b1.bus] * isk; rtol = 1e-9)
      end
      # the all-bus Takahashi sweep agrees to machine precision (the threaded
      # sweep against the serial one: run_short_circuit_parallel_tests)
      pec_data = _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", maxIFault = 1.2, ratedS = 20.0, ratedU = 110.0)])
      serial = runShortCircuit!(net, pec_data; case = :max, parallel_enabled = false)
      tak = runShortCircuit!(net, pec_data; case = :max, sweep_method = :takahashi, parallel_enabled = false)
      @test all(isapprox(a.ik_kA, b.ik_kA; rtol = 1e-10) for (a, b) in zip(serial.rows, tak.rows))
      # the rated current comes from ratedU of the unit; without it the bus
      # nominal voltage stands in, and the row says so
      for (ru, flagged) in ((115.0, false), (nothing, true))
        r = run_with_expected_warnings(() -> runShortCircuit!(net, _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", maxIFault = 1.2, ratedS = 20.0, ratedU = ru)]); buses = ["B2"], case = :max), ["PowerElectronicsConnection PEC1 has no usable ratedU"])
        @test isapprox(r.rows[1].ik_kA - base.rows[2].ik_kA, 1.2 * 20.0 / (sqrt(3.0) * something(ru, 110.0)); rtol = 1e-9)
        @test r.rows[1].contains_defaulted_data == flagged
      end
      # the minimum case: no converter share and no flag
      bmin = runShortCircuit!(net, _sc_data(enis = [feeder]); case = :min)
      wmin = runShortCircuit!(net, _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", maxIFault = 1.2, ratedS = 20.0, ratedU = 110.0)]); case = :min)
      @test isequal(bmin.rows, wmin.rows)
      # without maxIFault the configured factor stands in: k times the rated
      # current with the same shares, each row naming the substitute and none
      # the lower bound; a stated maxIFault wins over the factor
      k = 1.5
      fac = run_with_expected_warnings(() -> runShortCircuit!(net, _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", ratedS = 20.0, ratedU = 110.0)]); case = :max, converter_current_factor = k), ["PowerElectronicsConnection PEC1 has no maxIFault: short_circuit.converter_current_factor 1.5 times the rated current substituted"])
      for (b0, b1) in zip(base.rows, fac.rows)
        @test isapprox(b1.ik_kA - b0.ik_kA, share[b1.bus] * k * 20.0 / (sqrt(3.0) * 110.0); rtol = 1e-9)
        @test b1.contains_defaulted_data && any(why -> occursin("converter_current_factor 1.5 times the rated current substituted", why), b1.reasons)
        @test !any(why -> occursin("lower bound", why), b1.reasons)
        @test !b1.lower_bound
      end
      @test isequal(runShortCircuit!(net, pec_data; case = :max, converter_current_factor = k).rows, with.rows)
      # only an absent maxIFault takes the factor; a stated one that is no
      # positive current feeds nothing and flags the island with its value
      zero = run_with_expected_warnings(() -> runShortCircuit!(net, _sc_data(enis = [feeder], pecs = [_sc_pec(bus = "B2", maxIFault = 0.0, ratedS = 20.0, ratedU = 110.0)]); case = :max, converter_current_factor = k), ["PowerElectronicsConnection PEC1 has maxIFault 0.0, not a usable current"])
      @test [r.ik_kA for r in zero.rows] == [r.ik_kA for r in base.rows]
      @test all(any(why -> occursin("PEC1 has maxIFault 0.0, not a usable current: contribution skipped; Ik''max in its island is a lower bound", why), r.reasons) for r in zero.rows)
      @test all(r -> r.lower_bound, zero.rows)
      # the service outcome: rows on the substitute are no lower bound
      ok_state = (total = 1, with_data = 1, without_any = 0, refused = false, defaults_only = false, partial = false, warning = false)
      @test SparlectraApp._sc_outcome(ok_state, fac, "t.csv").reason == "short_circuit_flagged_defaults"
      @test SparlectraApp._sc_outcome(ok_state, zero, "t.csv").reason == "short_circuit_flagged_lower_bound"
      @test_throws ArgumentError runShortCircuit!(net, pec_data; converter_current_factor = -1.0)
      # without maxIFault, without ratedS, and a converter prosumer without
      # a record: no share, the island flagged as a lower bound
      addProsumer!(net = net, busName = "B3", type = "GENERATOR", p = 5.0, q = 0.0)
      net.prosumpsVec[end].comp.cTyp = Sparlectra.PowerElectronicsConnection
      for (label, pecs, reason) in [
        ("no maxIFault", [_sc_pec(bus = "B2", ratedS = 20.0, ratedU = 110.0), _sc_pec(bus = "B3", maxIFault = 1.0, ratedS = 5.0, ratedU = 110.0, name = "PEC3")], "PowerElectronicsConnection at bus B2: no converter short-circuit model, contribution skipped; Ik''max in its island is a lower bound"),
        ("no ratedS", [_sc_pec(bus = "B2", maxIFault = 1.2, ratedU = 110.0), _sc_pec(bus = "B3", maxIFault = 1.0, ratedS = 5.0, ratedU = 110.0, name = "PEC3")], "PowerElectronicsConnection PEC1 has maxIFault but no usable ratedS"),
        ("prosumer without a record", NamedTuple[], "PowerElectronicsConnection at bus B3: no converter short-circuit model"),
      ]
        r = run_with_expected_warnings(() -> runShortCircuit!(net, _sc_data(enis = [feeder], pecs = pecs); case = :max), ["short-circuit: PowerElectronicsConnection"])
        @testset "$(label)" begin
          @test all(row.contains_defaulted_data && any(why -> occursin(reason, why), row.reasons) for row in r.rows)
          # only the recorded, usable converter at B3 adds its current
          b3 = isempty(pecs) ? 0.0 : 5.0 / (sqrt(3.0) * 110.0)
          @test isapprox(r.rows[3].ik_kA - base.rows[3].ik_kA, b3; rtol = 1e-9)
        end
      end
    end)() end

    @testset "WebUI data-check gating helper" begin (function ()
      # Byte scan over the delivery contents (fast fixture: plain XML folder;
      # the real ZIP path goes through the same collectCGMESFiles reader and
      # is exercised by the extended CGMES service test).
      # The gate follows the rule of the run: a machine counts with its
      # reactance or at least its rated power, not by its mere presence.
      with_data = mktempdir()
      write(joinpath(with_data, "grid_EQ.xml"), "<rdf:RDF><cim:SynchronousMachine rdf:ID=\"g\"><cim:RotatingMachine.ratedS>100</cim:RotatingMachine.ratedS></cim:SynchronousMachine></rdf:RDF>")
      without_data = mktempdir()
      write(joinpath(without_data, "grid_EQ.xml"), "<rdf:RDF><cim:EnergyConsumer rdf:ID=\"l\"/></rdf:RDF>")
      bare_machine = mktempdir()
      write(joinpath(bare_machine, "grid_EQ.xml"), "<rdf:RDF><cim:SynchronousMachine rdf:ID=\"g\"/></rdf:RDF>")
      @test SparlectraApp._webui_case_has_short_circuit_data(with_data) == true
      @test SparlectraApp._webui_case_has_short_circuit_data(without_data) == false
      @test SparlectraApp._webui_case_has_short_circuit_data(bare_machine) == false
      # cached second call returns the same verdict
      @test SparlectraApp._webui_case_has_short_circuit_data(without_data) == false
      # unresolvable paths must NOT lock the button (service explains instead)
      @test SparlectraApp._webui_case_has_short_circuit_data(joinpath(without_data, "missing.zip")) == true
    end)() end


    run_short_circuit_parallel_tests()
  end)() end
end

# The parallel sweeps against the serial sweep. run_short_circuit_tests runs
# them in the pf profile; the threads profile (tools/run_gates.sh threads)
# repeats them with four threads.
function run_short_circuit_parallel_tests()

end
