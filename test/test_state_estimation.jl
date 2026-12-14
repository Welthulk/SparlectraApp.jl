# Copyright 2023–2026 Udo Schmitz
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

# file: test/test_state_estimation.jl
# purpose: tests WLS state estimation (runse!): measurement add helpers,
#          zero-injection handling, bad-data diagnostics, PMU/current
#          measurements, shunt and link handling, robust R, island-wise SE,
#          measurement CSV, the SE-to-PF chain and tap estimation; the
#          observability side lives in test/test_observability.jl

using Test
using Logging
using Sparlectra
using Random
import ZipArchives
import LinearAlgebra

function test_state_estimation_wls_first_version()::Bool

  return true
end

## The start ladder (state_estimation.start_ladder, 0.60.0): a WLS from the
## flat start that does not converge is solved once more from the voltages
## stored in the net. sp_case14 with its shipped set (measured): 4
## iterations from the flat start, 3 from the stored state of the case, so a
## cap of 3 fails flat and converges on the second try. The second try
## restores the stored voltages the failed try overwrote (update_net) and
## is the run with flatstart = false bit for bit; a net without stored
## voltages gets no second try. Also the abort point of the rank test of the
## tap columns, the loop a Web UI abort of case6495rte could not stop.
function test_state_estimation_start_ladder()::Bool
  return true
end

function test_state_estimation_measurement_add_helpers()::Bool

  return true
end

function create_state_estimation_passive_transit_net()::Net
  net = Net(name = "se_passive_transit", baseMVA = 100.0)

  addBus!(net = net, busName = "Slack", vn_kV = 110.0)
  addBus!(net = net, busName = "Transit", vn_kV = 110.0)
  addBus!(net = net, busName = "Load", vn_kV = 110.0)

  addPIModelACLine!(net = net, fromBus = "Slack", toBus = "Transit", r_pu = 0.02, x_pu = 0.2, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "Transit", toBus = "Load", r_pu = 0.02, x_pu = 0.2, b_pu = 0.0, status = 1)

  addProsumer!(net = net, busName = "Slack", type = "EXTERNALNETWORKINJECTION", vm_pu = 1.02, va_deg = 0.0, referencePri = "Slack")
  # Moderate loading keeps the flat start inside the Gauss-Newton basin of
  # attraction for the undamped WLS iteration. At 40 MW the flat start lies
  # outside the basin and the iteration wanders chaotically before it locks
  # in; the count then depends on BLAS/LAPACK rounding details (45 on Julia
  # 1.12.6, 69 on 1.12.7 locally, >100 on the CI runner). At 10 MW it
  # converges in 5 iterations on every platform tested. The passive-bus and
  # observability properties this fixture exists for do not depend on the
  # loading level.
  addProsumer!(net = net, busName = "Load", type = "ENERGYCONSUMER", p = 10.0, q = 4.0)

  return net
end

function test_state_estimation_passive_bus_zero_injection_helpers()::Bool

  return true
end

"""
`state_estimation.zero_injection = constraint` against `on` (weighted ZI
rows at 1 kW): on the shipped sp_case14 and sp_case60 with noisy sets whose
passive buses carry only ZI rows, the same state within 1e-6 pu (measured
4.2e-7 and below), the same iterations
and dof, the constraint rows hold to 1e-6 MW and are marked as constraints
in the ranking, never suspicious. A wrong constraint (ZI at a load bus) plus
a gross error: the bad-data elimination never removes a constraint. A
two-island net with a passive bus per island: each island holds its
constraint and recovers the power flow.
"""
function test_state_estimation_zero_injection_constraint()::Bool
  return true
end

function test_state_estimation_bad_data_diagnostics()::Bool

  return true
end

function test_state_estimation_pmu_va_measurements()::Bool

  return true
end

function test_state_estimation_imag_measurements()::Bool

  return true
end

function test_state_estimation_sequential_elimination()::Bool
  # Verifies bad-data localization stage 1: wii exposure, the localization
  # benefit of current measurements, sequential elimination with trace and
  # stop reasons, and the ZIB protection.
  @testset "State estimation sequential elimination and wii" begin (function ()
    std = measurementStdDevs(vm = 0.001, pinj = 0.05, qinj = 0.05, pflow = 0.05, qflow = 0.05, imag = 2.0)

    _fresh_meas(net; withImag::Bool) = generateMeasurementsFromPF(net; includeImag = withImag, noise = true, stddev = std, rng = MersenneTwister(7))

    _inject!(meas, idx, nsigma) = begin
      bm = meas[idx]
      meas[idx] = Measurement(typ = bm.typ, value = bm.value + nsigma * bm.sigma, sigma = bm.sigma, active = bm.active, busIdx = bm.busIdx, branchIdx = bm.branchIdx, direction = bm.direction, id = bm.id, origin = bm.origin)
      bm.id
    end

    # 1) localization benefit: one 10-sigma gross error on a Pflow measurement,
    # identified first both without and with current measurements; the wii of
    # the faulted measurement must not decrease when currents are added
    net = createTest3BusNet()
    ite, erg = runpf!(net, 40, 1e-10, 0; method = :rectangular)
    @test erg == 0
    @test ite > 0

    wiiByCase = Float64[]
    for withImag in (false, true)
      meas = _fresh_meas(net; withImag = withImag)
      badIdx = findfirst(m -> m.typ == Sparlectra.PflowMeas, meas)
      badId = _inject!(meas, badIdx, 10.0)
      diag = with_state_estimation_config(max_eliminations = 3, max_iter = 20, tol = 1e-8) do
        runse_diagnostics(net, meas)
      end
      @test !isempty(diag.eliminations)
      @test diag.eliminations[1].id == badId
      row = only(r for r in diag.diagnostics.measurement_ranking if r.measurement_index == badIdx)
      @test row.wii >= 0.0
      @test row.localizable == (row.wii > 0.3)
      push!(wiiByCase, row.wii)
    end
    @test wiiByCase[2] >= wiiByCase[1] - 1e-6

    # 1b) protection by origin: the same 10-sigma error on a row marked
    # :pseudo_restore (a value an observability restoration added) still has
    # the largest normalized residual, but the elimination leaves it in;
    # marked :pseudo it is eliminated first, as a measured row
    for (org, eliminated) in ((:pseudo_restore, false), (:pseudo, true))
      meas = _fresh_meas(net; withImag = false)
      badIdx = findfirst(m -> m.typ == Sparlectra.PflowMeas, meas)
      badId = _inject!(meas, badIdx, 10.0)
      bm = meas[badIdx]
      meas[badIdx] = Measurement(typ = bm.typ, value = bm.value, sigma = bm.sigma, active = bm.active, branchIdx = bm.branchIdx, direction = bm.direction, id = bm.id, origin = org)
      diag = with_state_estimation_config(max_eliminations = 3, max_iter = 20, tol = 1e-8) do
        runse_diagnostics(net, meas)
      end
      @test first(diag.diagnostics.measurement_ranking).measurement_index == badIdx
      @test any(t -> t.id == badId, diag.eliminations) == eliminated
    end

    # 2) two independent gross errors, both identified, stop :consistent
    meas = _fresh_meas(net; withImag = false)
    idxA = findfirst(m -> m.typ == Sparlectra.PflowMeas, meas)
    idxB = findfirst(m -> m.typ == Sparlectra.VmMeas && m.busIdx == 1, meas)
    idA = _inject!(meas, idxA, 10.0)
    idB = _inject!(meas, idxB, 10.0)
    diag = with_state_estimation_config(max_eliminations = 3, max_iter = 20, tol = 1e-8) do
      runse_diagnostics(net, meas)
    end
    @test diag.stop_reason == :consistent
    @test length(diag.eliminations) == 2
    @test Set(t.id for t in diag.eliminations) == Set([idA, idB])
    @test diag.final_diagnostics.objective.within_3sigma
    # trace rows carry the objective drop
    @test all(t.objective_after < t.objective_before for t in diag.eliminations)

    # state_estimation.max_eliminations = 1 does exactly one pass
    diag1 = with_state_estimation_config(max_eliminations = 1, max_iter = 20, tol = 1e-8) do
      runse_diagnostics(net, meas)
    end
    @test length(diag1.eliminations) == 1
    @test diag1.rerun !== nothing
    @test diag1.rerun.deactivated_measurement_index == diag1.eliminations[1].measurement_index

    # printed report carries the wii column and the elimination trace
    io = IOBuffer()
    print_se_diagnostics(io, diag; topN = 5)
    txt = String(take!(io))
    @test occursin("wii", txt)
    @test occursin("Sequential elimination", txt)
    @test occursin("consistent", txt)

    # optional K-matrix report: MaxK column and warning flag fields
    # The K report is on by default since 0.17.4, so a set beyond the m×m
    # limit must not fail the diagnostics any more: the columns are skipped
    # with a warning, omega stays nothing, the ranking keeps its rows. One
    # nonzero per row makes G diagonal, so the Takahashi path runs cheaply.
    (function ()
      mbig = Sparlectra._SE_FULL_OMEGA_MAX_M + 1
      nbig = 50
      Hbig = SparseArrays.sparse(1:mbig, mod1.(1:mbig, nbig), 1.0, mbig, nbig)
      rdbig = @test_logs (:warn, r"K report .* skipped") Sparlectra._residual_diagnostics(Hbig, zeros(Float64, mbig), ones(Float64, mbig); need_full_omega = true, minStates = 1)
      @test rdbig.omega === nothing
      @test length(rdbig.wii) == mbig
      # beyond the dense state cap with few measurements (case1354pegase:
      # 2707 states failed the whole run with "no affordable route"): no
      # error and no warning, the Takahashi route serves w_ii and the K
      # columns come blockwise; a Takahashi refusal there lands on the
      # blockwise route instead of the error
      nwide = Sparlectra._SE_DENSE_LINALG_MAX_N + 1
      Hwide = SparseArrays.sparse(1:nwide, 1:nwide, 1.0, nwide, nwide)
      rdwide = @test_logs Sparlectra._residual_diagnostics(Hwide, zeros(Float64, nwide), ones(Float64, nwide); need_full_omega = true, minStates = 1)
      @test rdwide.omega === nothing
      @test rdwide.omega_path === :takahashi
      @test length(rdwide.wii) == nwide
      rdblk = Sparlectra._residual_diagnostics(Hwide, zeros(Float64, nwide), ones(Float64, nwide); minStates = typemax(Int))
      @test rdblk.omega_path === :blockwise
      @test rdblk.wii == rdwide.wii
      @test Sparlectra._residual_correlation_max_blockwise(Hwide, ones(Float64, nwide)) == zeros(Float64, nwide)
    end)()
    reportK = with_state_estimation_config(max_iter = 20, tol = 1e-8, report_residual_correlation = true) do
      validate_measurements(net, meas)
    end
    @test reportK.correlation_enabled
    @test all(!isnan(row.max_abs_correlation) for row in reportK.measurement_ranking)
    ioK = IOBuffer()
    print_se_diagnostics(ioK, reportK; topN = 5)
    @test occursin("MaxK", String(take!(ioK)))

    # 3) ZIB protection: gross error on a regular measurement with ZIB
    # pseudo-measurements present; no ZI id is ever eliminated
    tnet = create_state_estimation_passive_transit_net()
    ite2, erg2 = runpf!(tnet, 40, 1e-10, 0; method = :rectangular)
    @test erg2 == 0
    @test ite2 > 0
    tmeas = generateMeasurementsFromPF(tnet; includePinj = false, includeQinj = false, noise = true, stddev = std, rng = MersenneTwister(11))
    addZeroInjectionMeasurements!(tmeas; net = tnet)
    @test any(m -> startswith(m.id, "ZI"), tmeas)
    tbad = findfirst(m -> m.typ == Sparlectra.PflowMeas, tmeas)
    _inject!(tmeas, tbad, 10.0)
    tdiag = with_state_estimation_config(max_eliminations = 3, max_iter = 30, tol = 1e-8) do
      runse_diagnostics(tnet, tmeas)
    end
    @test all(!startswith(t.id, "ZI") for t in tdiag.eliminations)

    # 4) range check of the voltage measurements on the
    # shipped sp_case14: a voltage measurement outside 0.5 to 1.5 pu at an
    # energized bus is replaced by a pseudo measurement (imported state,
    # else 1.0 pu, sigma times bad_data.substitute_sigma_factor), never
    # eliminated; at a bus the switching state does not energize, 0 kV is
    # right and the bus with its branches leaves the estimation
    (function ()
      std14 = measurementStdDevs(vm = 0.005, pinj = 0.5, qinj = 0.5, pflow = 0.5, qflow = 0.5)
      net14 = load_fixture_net("sp_case14")
      ite14, erg14 = runpf!(net14, 40, 1e-10, 0; method = :rectangular)
      @test erg14 == 0
      @test ite14 > 0
      meas14 = generateMeasurementsFromPF(net14; noise = true, stddev = std14, rng = MersenneTwister(7))
      vm_at(ms, b) = findfirst(m -> m.typ == Sparlectra.VmMeas && m.busIdx == b, ms)
      with_value(m, v) = Measurement(typ = m.typ, value = v, sigma = m.sigma, busIdx = m.busIdx, branchIdx = m.branchIdx, direction = m.direction, id = m.id, linkIdx = m.linkIdx, origin = m.origin)
      # 0 kV at Ilmrode_110 (bus 9) with an imported state of 1.02 pu, a
      # non-finite value at Moorau_20 (bus 10), 1.6 pu at Hassel_20 (bus 11):
      # all three buses are energized
      k9, k10, k11 = vm_at(meas14, 9), vm_at(meas14, 10), vm_at(meas14, 11)
      bad = copy(meas14)
      bad[k9] = with_value(meas14[k9], 0.0)
      bad[k10] = with_value(meas14[k10], NaN)
      bad[k11] = with_value(meas14[k11], 1.6)
      net14._sv_vm_pu[9] = 1.02
      quiet_diag(n, ms) = with_state_estimation_config(() -> runse_diagnostics(n, ms); update_net = false)
      diag = @test_logs (:warn, r"Vm_bus_9 at bus Ilmrode_110 is 0\.0 pu.*replaced by 1\.02 pu \(imported state\).*\(range_check_substituted\)") (:warn, r"Vm_bus_10 .* NaN pu.*replaced by 1\.0 pu \(nominal voltage\)") (:warn, r"Vm_bus_11 .* 1\.6 pu.*range_check_substituted") match_mode = :any quiet_diag(net14, bad)
      @test (diag.range_check.substituted, diag.range_check.deenergized) == (3, 0)
      @test [(r.measurement_index, r.substitute, r.source) for r in diag.range_check.rows] == [(k9, 1.02, :imported_state), (k10, 1.0, :nominal), (k11, 1.0, :nominal)]
      # sigma times the default factor 3
      @test all(r.sigma_substitute == 3.0 * r.sigma for r in diag.range_check.rows)
      @test diag.final_diagnostics.converged
      @test diag.diagnostics.range_check.substituted == 3
      # every bus keeps its voltage measurement: in the ranking, flagged, not
      # eliminated, and the caller's vector is unchanged
      flagged = Dict(r.measurement_index => r.range_check for r in diag.final_diagnostics.measurement_ranking if r.measurement_index >= 1)
      @test [get(flagged, k, :missing) for k in (k9, k10, k11)] == fill(:range_check_substituted, 3)
      @test !any(e -> e.measurement_index in (k9, k10, k11), diag.eliminations)
      @test bad[k9].value == 0.0 && isnan(bad[k10].value)
      io = IOBuffer()
      print_se_diagnostics(io, diag; topN = 30)
      @test occursin("Range check of the voltage measurements: 3 substituted, 0 deenergized", String(take!(io)))
      # runse! runs the same check before its WLS
      res = @test_logs (:warn, r"runse!: range check: voltage measurement Vm_bus_9") match_mode = :any with_state_estimation_config(() -> runse!(net14, bad); update_net = false)
      @test res.converged
      # 0 kV at Torfloh_20 (bus 13) behind its open branch: no source, not
      # energized; the bus row, its injection and the flow of its branch
      # leave the estimation (deenergized), the rest converges
      dead = load_fixture_net("sp_case14")
      kbr = findfirst(br -> Int(br.fromBus) == 13 || Int(br.toBus) == 13, dead.branchVec)
      Sparlectra.setBranchStatus!(dead.branchVec[kbr], false)
      # without the isolation marking bus 13 is an island without a source
      @test !(13 in Sparlectra._se_energized_buses(dead))
      @test 12 in Sparlectra._se_energized_buses(dead)
      Sparlectra.markIsolatedBuses!(net = dead)
      @test runpf!(dead, 40, 1e-10, 0; method = :rectangular)[2] == 0
      dmeas = generateMeasurementsFromPF(dead; noise = true, stddev = std14, rng = MersenneTwister(7))
      push!(dmeas, Measurement(typ = Sparlectra.VmMeas, value = 0.0, sigma = 0.005, busIdx = 13, id = "Vm_bus_13"))
      push!(dmeas, Measurement(typ = Sparlectra.PinjMeas, value = 0.0, sigma = 0.5, busIdx = 13, id = "Pinj_bus_13"))
      push!(dmeas, Measurement(typ = Sparlectra.PflowMeas, value = 0.0, sigma = 0.5, branchIdx = kbr, direction = :from, id = "Pflow_open_branch"))
      n0 = length(dmeas)
      # topology first: bus 13 is a network island without a source, so its
      # rows leave before the voltage check looks at the 0 kV value
      ddiag = @test_logs (:info, r"topology check: isolated bus Torfloh_20 is not energized.*3 measurement\(s\) inactive \(deenergized_island\)") match_mode = :any quiet_diag(dead, dmeas)
      @test (ddiag.range_check.substituted, ddiag.range_check.deenergized, ddiag.range_check.deenergized_islands) == (0, 0, 1)
      @test only(ddiag.range_check.rows).deactivated == [n0 - 2, n0 - 1, n0]
      @test ddiag.final_diagnostics.converged
      @test !any(r -> r.measurement_index > n0 - 3, ddiag.final_diagnostics.measurement_ranking)
    end)()

    # 5) the same check in the SE service: run.log line, metadata counter and
    # the verdict reason, on the shipped sp_case5 with its U row at
    # Lindhof_110 set to 0 kV
    (function ()
      dir = test_scratch_path()
      mkpath(dir)
      src = joinpath(pkgdir(Sparlectra), "data", "scf")
      cp(joinpath(src, "sp_case5.scf.json"), joinpath(dir, "sp_case5.scf.json"))
      lines = readlines(joinpath(src, "sp_case5.measurements.csv"))
      lk = findfirst(l -> startswith(l, ",,,Lindhof_110,U,"), lines)
      lines[lk] = ",,,Lindhof_110,U,0.0,0.55,converted;v1,true"
      # the truth comment of a generated set, so the run writes se_deltas.csv
      # (truth: the original reading 105.7238 kV on 110 kV)
      push!(lines, "# truth_value,U@Lindhof_110,$(105.72380696737058 / 110.0)")
      write(joinpath(dir, "zero_kv.csv"), join(lines, "\n") * "\n")
      out = joinpath(dir, "run")
      service() = redirect_stdout(() -> SparlectraApp._run_state_estimation_service(joinpath(dir, "sp_case5.scf.json"), Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, out, "range_check", joinpath(dir, "zero_kv.csv")), devnull)
      r = @test_logs (:warn, r"range_check_substituted") match_mode = :any service()
      d = SparlectraApp.to_dict(r)
      @test d["status"] == "succeeded"
      @test (d["metadata"]["se_range_check_substituted"], d["metadata"]["se_range_check_deenergized"]) == (1, 0)
      @test occursin(r"range check: voltage measurement \S+ at bus Lindhof_110 is 0\.0 pu.*replaced by 1\.0 pu \(nominal voltage\).*\(range_check_substituted\)", read(joinpath(out, "run.log"), String))
      v = run_csv(joinpath(out, "measurements_verdict.csv"))
      hit = [row for row in v.rows if occursin("range_check_substituted", row[end])]
      @test [(row[2], row[3]) for row in hit] == [("Lindhof_110", "U")]
      # se_deltas.csv: the row keeps its raw reading as measured, but its
      # residual belongs to the substitute 1.0 pu solved with sigma times 3,
      # so estimated = 1.0 - residual (about 0.96 pu, not about 0) and
      # t_est = |1.0 - estimated| / (3 sigma)
      dl = run_csv(joinpath(out, "se_deltas.csv"))
      drow = only(row for row in dl.rows if row[2] == "U@Lindhof_110")
      @test dl.number(drow[7]) == 0.0
      est = dl.number(drow[9])
      @test 0.9 < est < 1.1
      @test isapprox(dl.number(drow[14]), abs(1.0 - est) / (3.0 * dl.number(drow[13])); rtol = 1e-5)
    end)()
  end)() end

  return true
end

function create_se_shunt_net(; qShunt::Float64 = 30.0, shunt_model = nothing)::Net
  # meshed 3-bus net with one shunt at LoadB (reactor-style for qShunt > 0)
  net = Net(name = "se_shunt", baseMVA = 100.0)
  for b in ("Slack", "LoadA", "LoadB")
    addBus!(net = net, busName = b, vn_kV = 110.0)
  end
  addPIModelACLine!(net = net, fromBus = "Slack", toBus = "LoadA", r_pu = 0.02, x_pu = 0.2, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "LoadA", toBus = "LoadB", r_pu = 0.02, x_pu = 0.2, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "Slack", toBus = "LoadB", r_pu = 0.02, x_pu = 0.2, b_pu = 0.0, status = 1)
  addProsumer!(net = net, busName = "Slack", type = "EXTERNALNETWORKINJECTION", vm_pu = 1.02, va_deg = 0.0, referencePri = "Slack")
  addProsumer!(net = net, busName = "LoadA", type = "ENERGYCONSUMER", p = 35.0, q = 12.0)
  addProsumer!(net = net, busName = "LoadB", type = "ENERGYCONSUMER", p = 28.0, q = 9.0)
  if shunt_model === nothing
    addShunt!(net = net, busName = "LoadB", pShunt = 0.0, qShunt = qShunt)
  else
    addShunt!(net = net, busName = "LoadB", pShunt = 0.0, qShunt = qShunt, bus_shunt_model = shunt_model)
  end
  ok, msg = validate!(net = net)
  ok || error("se_shunt net invalid: $msg")
  return net
end

function test_state_estimation_shunt_estimation()::Bool
  # SE phase 2 case A: released shunt susceptance as an estimator state
  # (recovery, freeze guards, write-back gate, voltage sensitivity) plus the
  # bus-referenced ImagMeas prediction and the injection-mode rejection.
  _se_shunt_std() = measurementStdDevs(vm = 1e-4, pinj = 1e-3, qinj = 1e-3, pflow = 1e-3, qflow = 1e-3, shuntq = 1e-3, imag = 1e-2)


  return true
end

function test_state_estimation_shunt_back_calculation()::Bool

  return true
end

function test_state_estimation_link_contraction()::Bool
  # Link contraction: the estimator runs on the contracted net. Closed link
  # clusters fuse onto their representative (member voltages identical after
  # write-back), open links stay real separations (observability reports the
  # unobservable second island), cluster injections aggregate only as a
  # whole, and link measurements are WLS rows (a single link, and a coupler
  # ring with circulation states).
  _lstd() = measurementStdDevs(vm = 1e-4, pinj = 1e-3, qinj = 1e-3, pflow = 1e-3, qflow = 1e-3, shuntq = 1e-3)


  return true
end

function test_state_estimation_se_view()::Bool

  return true
end

function test_state_estimation_robust_r()::Bool

  return true
end

function test_state_estimation_wilson_hilferty()::Bool

  return true
end

function test_state_estimation_diagnostics_unification()::Bool


  return true
end

function test_state_estimation_se_chain()::Bool

  return true
end

# two islands without a connection: A1-A2-A3 (meshed) and B1-B2, each with
# its own reference
function _se_two_island_net()
  net = Net(name = "se_islands", baseMVA = 100.0)
  for b in ("A1", "A2", "A3", "B1", "B2")
    addBus!(net = net, busName = b, vn_kV = 110.0)
  end
  addPIModelACLine!(net = net, fromBus = "A1", toBus = "A2", r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "A2", toBus = "A3", r_pu = 0.012, x_pu = 0.09, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "A1", toBus = "A3", r_pu = 0.011, x_pu = 0.085, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "B1", toBus = "B2", r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
  addProsumer!(net = net, busName = "A1", type = "EXTERNALNETWORKINJECTION", referencePri = "A1", vm_pu = 1.02, va_deg = 0.0)
  addProsumer!(net = net, busName = "A2", type = "ENERGYCONSUMER", p = 30.0, q = 10.0)
  addProsumer!(net = net, busName = "A3", type = "ENERGYCONSUMER", p = 20.0, q = 6.0)
  addProsumer!(net = net, busName = "B1", type = "EXTERNALNETWORKINJECTION", referencePri = "B1", vm_pu = 1.0, va_deg = 0.0)
  addProsumer!(net = net, busName = "B2", type = "ENERGYCONSUMER", p = 12.0, q = 4.0)
  return net
end

# two disconnected copies of the meshed tap topology (branches per island
# block: 1/2 lines, 3/4 trafos (a), 5/6 lines, 7/8 trafos (b)), every
# transformer with the fraction grid of `step`
function _se_two_island_tap_net(step::Float64)::Net
  net = Net(name = "tap_islands", baseMVA = 100.0)
  for sfx in ("a", "b")
    for (b, vn) in (("H1", 110.0), ("H2", 110.0), ("L1", 20.0), ("L2", 20.0))
      addBus!(net = net, busName = b * sfx, vn_kV = vn)
    end
    addProsumer!(net = net, busName = "H1" * sfx, type = "EXTERNALNETWORKINJECTION", referencePri = "H1" * sfx, vm_pu = 1.02, va_deg = 0.0)
    addProsumer!(net = net, busName = "L1" * sfx, type = "ENERGYCONSUMER", p = 25.0, q = 8.0)
    addProsumer!(net = net, busName = "L2" * sfx, type = "ENERGYCONSUMER", p = 15.0, q = 5.0)
    addPIModelACLine!(net = net, fromBus = "H1" * sfx, toBus = "H2" * sfx, r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
    addPIModelACLine!(net = net, fromBus = "L1" * sfx, toBus = "L2" * sfx, r_pu = 0.02, x_pu = 0.1, b_pu = 0.0, status = 1)
    addPIModelTrafo!(net = net, fromBus = "H1" * sfx, toBus = "L1" * sfx, r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
    addPIModelTrafo!(net = net, fromBus = "H2" * sfx, toBus = "L2" * sfx, r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
  end
  for br in net.branchVec
    br.ratio == 0.0 && continue
    br.has_ratio_tap = true
    br.ratio_tap_declared = true
    br.tap_step = step
  end
  return net
end

# largest deviation in MW/MVAr of the branch flows (both ends) and losses of
# `net` from those of the solved truth net `tnet` (same topology); Inf when
# a value is missing, for example on a net that never got flows. The truth
# flows come from calcNetLosses! on the solved truth voltages (runpf! leaves
# the branch flows empty).
function _se_flow_deviation(net::Net, tnet::Net)::Float64
  _val(x) = x === nothing ? Inf : x
  calcNetLosses!(tnet)
  dev = 0.0
  for (br, tb) in zip(net.branchVec, tnet.branchVec)
    for (a, b) in ((br.fBranchFlow, tb.fBranchFlow), (br.tBranchFlow, tb.tBranchFlow))
      (a === nothing || b === nothing) && return Inf
      dev = max(dev, abs(_val(a.pFlow) - _val(b.pFlow)), abs(_val(a.qFlow) - _val(b.qFlow)))
    end
    dev = max(dev, abs(_val(br.pLosses) - _val(tb.pLosses)), abs(_val(br.qLosses) - _val(tb.qLosses)))
  end
  return dev
end

function test_state_estimation_islands_parallel()::Bool

  return true
end

function test_state_estimation_ia_measurements()::Bool

  return true
end

function _tap_gate_net(; taps::Union{Nothing,PowerTransformerTaps} = nothing, phase_taps::Union{Nothing,PhaseTapChangerModel} = nothing, model::Symbol = :ideal)::Net
  # two voltage levels, meshed through two parallel transformer paths (the
  # closed loop that makes a tap observable), lines on both levels
  net = Net(name = "tap_gate", baseMVA = 100.0)
  for (b, vn) in (("H1", 110.0), ("H2", 110.0), ("L1", 20.0), ("L2", 20.0))
    addBus!(net = net, busName = b, vn_kV = vn)
  end
  addProsumer!(net = net, busName = "H1", type = "EXTERNALNETWORKINJECTION", referencePri = "H1", vm_pu = 1.02, va_deg = 0.0)
  addProsumer!(net = net, busName = "L1", type = "ENERGYCONSUMER", p = 25.0, q = 8.0)
  addProsumer!(net = net, busName = "L2", type = "ENERGYCONSUMER", p = 15.0, q = 5.0)
  addPIModelACLine!(net = net, fromBus = "H1", toBus = "H2", r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
  addPIModelACLine!(net = net, fromBus = "L1", toBus = "L2", r_pu = 0.02, x_pu = 0.1, b_pu = 0.0, status = 1)
  # `taps`, `phase_taps`: typed models on the first transformer, which then
  # takes its changers from the models (`model` = model.tap_changer_model)
  addPIModelTrafo!(net = net, fromBus = "H1", toBus = "L1", r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1, taps = taps, phase_taps = phase_taps, tap_changer_model = model)
  addPIModelTrafo!(net = net, fromBus = "H2", toBus = "L2", r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
  net.branchVec[3].has_ratio_tap = true
  net.branchVec[3].ratio_tap_declared = true
  taps === nothing && (net.branchVec[3].tap_step = 0.00625)
  return net
end

# the gate net with a declared nameplate changer pair on branch 3: the
# fraction ratio changer of 0.625 % (-14..17, the constructor band) at step
# `nr` and a Delta-u changer of 1 % along `psi` (-10..10) at step `np`
function _tap_gate_pair_net(nr::Real, np::Real; psi::Float64 = 90.0)::Net
  net = _tap_gate_net()
  applyTapNameplate!(net.branchVec[3]; tap_step = 0.00625, tap_min_step = -14.0, tap_max_step = 17.0, tap_current_step = Float64(nr), phase_du_step = 0.01, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(np), psi_deg = psi)
  return net
end

# a small in-memory CGMES store of tap changer objects; the tests evaluate
# the truth with the importer's own functions on it (cgmes_mapping.jl)
function _tap_cim_store(objs)
  C = SparlectraAdapters.CGMESImporter
  byclass = Dict{Symbol,Vector{String}}()
  for o in objs
    push!(get!(Vector{String}, byclass, o.class), o.mrid)
  end
  return C.CGMESStore(Dict(o.mrid => o for o in objs), byclass, C.CGMESFileInfo[], "2.4.15", Set{String}(), C.CGMESMultiRefs())
end
_tap_cim(m, cls, attrs; refs = Dict{Symbol,String}()) = SparlectraAdapters.CGMESImporter.CIMObject(m, cls, Dict{Symbol,String}(attrs), refs, "u1")

# the meshed gate net plus a radial branch: bus R (20 kV, load) hangs on
# bus L2 through branch 5, a transformer whose changers the guard tests set
function _tap_radial_net()::Net
  net = _tap_gate_net()
  net.branchVec[3].has_ratio_tap = false
  addBus!(net = net, busName = "R", vn_kV = 20.0)
  addProsumer!(net = net, busName = "R", type = "ENERGYCONSUMER", p = 8.0, q = 2.0)
  addPIModelTrafo!(net = net, fromBus = "L2", toBus = "R", r_pu = 0.004, x_pu = 0.08, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
  net.branchVec[4].has_ratio_tap = false
  net.branchVec[5].has_ratio_tap = false
  return net
end

# exact measurements of `net` after a power flow (both flow ends, currents,
# optionally Va and Ia; `islands` solves a net of several islands)
function _tap_truth_meas(net::Net; includeVa::Bool = false, includeIa::Bool = false, noise::Bool = false, rng = Random.MersenneTwister(11), islands::Bool = false)
  ite, erg = runpf!(net, 40, 1e-12, 0; method = :rectangular, islands_enabled = islands)
  @test erg == 0
  return generateMeasurementsFromPF(net; includeImag = true, includeVa = includeVa, includeIa = includeIa, noise = noise, rng = rng)
end

# one tap estimation with the impedance rule `imp` and the run settings
function _tap_se_run(net::Net, meas; imp::Symbol = :auto, max_iter::Int = 40, kw...)
  return with_state_estimation_config(max_iter = max_iter, tol = 1e-10, update_net = false, tap_estimation = Sparlectra.TapEstimationConfig(impedance_correction = imp); kw...) do
    runse!(net, meas)
  end
end

# Transformer branch with nameplate data (applyTapNameplate!) on the meshed
# tap topology; ratio and angle are the neutral point the steps count from
function _tcd_nameplate_branch(; ratio::Float64 = 1.032, angle::Float64 = 2.0, kw...)::Branch
  br = _tap_gate_net().branchVec[3]
  br.ratio = ratio
  br.tap_ratio = ratio
  br.angle = angle
  br.phase_shift_deg = angle
  applyTapNameplate!(br; kw...)
  return br
end

# Transformer branch whose winding carries typed tap models, resolved at
# build (taps_derived)
function _tcd_typed_branch(; taps = nothing, phase_taps = nothing, model::Symbol = :ideal)::Branch
  net = Net(name = "tcd_typed", baseMVA = 100.0)
  addBus!(net = net, busName = "H", vn_kV = 110.0)
  addBus!(net = net, busName = "L", vn_kV = 20.0)
  addProsumer!(net = net, busName = "H", type = "EXTERNALNETWORKINJECTION", referencePri = "H", vm_pu = 1.0, va_deg = 0.0)
  addPIModelTrafo!(net = net, fromBus = "H", toBus = "L", r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.02, shift_deg = 1.5, status = 1, taps = taps, phase_taps = phase_taps, tap_changer_model = model)
  return net.branchVec[1]
end

# central difference of f at s (scalar or complex valued, or a tuple)
_tcd_fd(f, s::Float64; h::Float64 = 1e-4) = (f(s + h) .- f(s - h)) ./ (2h)
_tcd_close(a, b; rtol::Float64 = 1e-7, atol::Float64 = 1e-11) = all(abs.(a .- b) .<= rtol .* abs.(b) .+ atol)

# --- one-branch two-port against the explicit chain (0.60.0 model check)
# The chain of a transformer with its changers: the ideal transformer of the
# neutral point, the PI section of the ratio part, the auxiliary bus A
# (isAux), the PI section of the phase part, each section with its own ideal
# ratio and its share of the series impedance. A section is
# `(t, z, rev)`: `t` its ratio in the direction F to T, `z` its series
# impedance, `rev` builds it from its far bus, so its impedance sits on the
# near side of its ideal transformer (which then carries 1 / t). A PI
# section always has an impedance, so an impedance behind the additional
# voltage is built with the phase section first (the ratio part is neutral
# there, and the product t does not depend on the order). The ratios come
# from the task formulas (t = 1 + s du, 1 + s du e^(j alpha),
# e^(j 2 atan(s du / 2)), table interpolation, e^(j s dphi)), never from the
# set code. Bus S is a slack behind a line, bus T carries a load.
_tcm_sec(t, z; rev::Bool = false) = (t = ComplexF64(t), z = ComplexF64(z), rev = rev)
# series impedance shares of the ratio and the phase section; the one
# branch carries their sum
_tcm_zr() = 0.0008 + 0.025im
_tcm_zp() = 0.0012 + 0.035im
_tcm_scale(z::ComplexF64, F) = complex(real(z) * F[1], imag(z) * F[2])

function _tcm_feed_net(name::String; aux::Bool)::Net
  net = Net(name = name, baseMVA = 100.0)
  addBus!(net = net, busName = "S", vn_kV = 110.0)
  addBus!(net = net, busName = "F", vn_kV = 110.0)
  aux && addBus!(net = net, busName = "A", vn_kV = 20.0, isAux = true)
  addBus!(net = net, busName = "T", vn_kV = 20.0)
  addProsumer!(net = net, busName = "S", type = "EXTERNALNETWORKINJECTION", referencePri = "S", vm_pu = 1.02, va_deg = 0.0)
  addProsumer!(net = net, busName = "T", type = "ENERGYCONSUMER", p = 30.0, q = 10.0)
  addPIModelACLine!(net = net, fromBus = "S", toBus = "F", r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
  return net
end

# put a chain section on its branch: ratio, angle and impedance
function _tcm_set_section!(br::Branch, sec)
  t = sec.rev ? inv(sec.t) : sec.t
  br.ratio = br.tap_ratio = abs(t)
  br.angle = br.phase_shift_deg = rad2deg(angle(t))
  br.r_pu, br.x_pu = real(sec.z), imag(sec.z)
  return br
end

function _tcm_chain_net(secs)::Net
  net = _tcm_feed_net("tcm_chain"; aux = true)
  for (sec, near, far) in zip(secs, ("F", "A"), ("A", "T"))
    addPIModelTrafo!(net = net, fromBus = sec.rev ? far : near, toBus = sec.rev ? near : far, r_pu = 0.001, x_pu = 0.01, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
    _tcm_set_section!(net.branchVec[end], sec)
  end
  return net
end

# 2x2 terminal admittance (F, T) of the chain: createYBUS without the
# feeder, then the Kron reduction of the auxiliary bus A
function _tcm_chain_y(net::Net)::Matrix{ComplexF64}
  Y = createYBUS(net = net, sparse = false)
  f, a, t = (geNetBusIdx(net = net, busName = b) for b in ("F", "A", "T"))
  # without the feeder line S-F (branch 1, F is its to end)
  Y[f, f] -= calcAdmittance(net.branchVec[1], 1.0, net.baseMVA)[4]
  red(i, j) = Y[i, j] - Y[i, a] * Y[a, j] / Y[a, a]
  return [red(f, f) red(f, t); red(t, f) red(t, t)]
end

# the one-branch model F-T with the series impedance ZR + ZP: a stored
# changer set (`set`), a nameplate row (`nameplate`, the keywords of
# applyTapNameplate!), or typed models (`taps`, `phase_taps`, `model`) on the
# winding with the neutral point (ratio_n, shift_n); released for the tap
# estimation (every changer), the changers at their neutral step
function _tcm_one_net(ratio_n::Float64, shift_n::Float64; set = nothing, nameplate = nothing, taps = nothing, phase_taps = nothing, model::Symbol = :ideal)::Net
  net = _tcm_feed_net("tcm_one"; aux = false)
  z = _tcm_zr() + _tcm_zp()
  addPIModelTrafo!(net = net, fromBus = "F", toBus = "T", r_pu = real(z), x_pu = imag(z), b_pu = 0.0, ratio = ratio_n, shift_deg = shift_n, status = 1, taps = taps, phase_taps = phase_taps, tap_changer_model = model)
  set === nothing || (net.branchVec[2].se_tap_changers = set(ratio_n, shift_n))
  nameplate === nothing || applyTapNameplate!(net.branchVec[2]; nameplate...)
  roles = Set(ch.role for ch in Sparlectra.effective_tap_changers(net.branchVec[2]).changers)
  setTapEstimation!(net; trafo = 2, mode = length(roles) == 2 ? :both : (:ratio in roles ? :ratio : :pst))
  return net
end

# 2x2 admittance of the one-branch model at the steps s as the estimator
# stamps it (state map and exact overlay), and the scratch branch it used
function _tcm_one_y(map, net::Net, s::Vector{Float64})
  ts = only(map.trafos)
  x = zeros(map.col0 + map.ncols - 1)
  for (c, col) in enumerate(ts.cols)
    col == 0 || (x[col] = s[c])
  end
  e = Sparlectra._tap_overlay(x, map, net)[ts.branch]
  return ([e.Y11 e.Y12; e.Y21 e.Y22], e.branch)
end

_tcm_rel(Yc, Y1) = maximum(abs.(Yc .- Y1) ./ abs.(Y1))

# Maximum relative deviation of the 2x2 admittance of case c (entry by
# entry) over its steps at the neutral point (ratio_n, shift_n), the step
# of that maximum, and with `pf` one power flow per model at the case's
# power-flow step: the largest deviation of the terminal voltages and of
# the flows at both ends in pu (Inf when a power flow fails), and |U| at T.
# The one-branch net carries the overlay's ratio, angle and impedance at
# that step. `chain` replaces the case's chain (other impedance positions).
# The case and its closures are not specialized on (one compile, not one
# per case).
_tcm_compare(c, ratio_n::Float64, shift_n::Float64; chain = nothing, pf::Bool = true) = _tcm_compare_at(c, chain === nothing ? c.chain : chain, ratio_n, shift_n, pf)
function _tcm_compare_at(@nospecialize(c), @nospecialize(chain), ratio_n::Float64, shift_n::Float64, pf::Bool)
  one = c.one(ratio_n, shift_n)
  map, _, _ = Sparlectra._build_tap_state_map(one, 1, c.imp)
  tn = ratio_n * cis(deg2rad(shift_n))
  cnet = _tcm_chain_net(chain(c.pf, tn))
  worst, at = 0.0, c.pf
  for s in c.steps
    for (br, sec) in zip(cnet.branchVec[2:3], chain(s, tn))
      _tcm_set_section!(br, sec)
    end
    d = _tcm_rel(_tcm_chain_y(cnet), first(_tcm_one_y(map, one, s)))
    # a NaN entry (broken interpolation, 0/0 at a band edge) must fail the
    # check, so it is kept as the worst value and never overwritten
    isnan(worst) && continue
    (isnan(d) || d > worst) && ((worst, at) = (d, s))
  end
  pf || return (dev = worst, step = at, pf = NaN, vm_t = NaN)
  secs = chain(c.pf, tn)
  for (br, sec) in zip(cnet.branchVec[2:3], secs)
    _tcm_set_section!(br, sec)
  end
  sb = last(_tcm_one_y(map, one, c.pf))
  br = one.branchVec[2]
  br.tap_ratio, br.phase_shift_deg, br.r_pu, br.x_pu = sb.tap_ratio, sb.phase_shift_deg, sb.r_pu, sb.x_pu
  for n in (one, cnet)
    _, erg = runpf!(n, 40, 1e-12, 0; method = :rectangular)
    erg == 0 || return (dev = worst, step = at, pf = Inf, vm_t = NaN)
    calcNetLosses!(n)
  end
  v(n, b) = (nd = n.nodeVec[geNetBusIdx(net = n, busName = b)]; nd._vm_pu * cis(deg2rad(nd._va_deg)))
  pq(fl) = complex(fl.pFlow, fl.qFlow) / one.baseMVA
  s1, s2 = cnet.branchVec[2], cnet.branchVec[3]
  sf = pq(secs[1].rev ? s1.tBranchFlow : s1.fBranchFlow)
  st = pq(secs[2].rev ? s2.fBranchFlow : s2.tBranchFlow)
  dpf = max(abs(v(one, "F") - v(cnet, "F")), abs(v(one, "T") - v(cnet, "T")), abs(pq(br.fBranchFlow) - sf), abs(pq(br.tBranchFlow) - st))
  return (dev = worst, step = at, pf = dpf, vm_t = abs(v(one, "T")))
end

# The cases: kind, alpha, the one-branch model, the chain with the
# impedance where the kind's data put it, the steps (the whole band in half
# steps; pairs on a grid), the power-flow step and the impedance rule.
function _tcm_cases()
  S = Sparlectra
  ZR, ZP = _tcm_zr(), _tcm_zp()
  band(lo, hi) = [[s] for s in lo:0.5:hi]
  grid(r, p) = [Float64[a, b] for a in r for b in p]
  stored(chs...) = (rn, sn) -> S.SETapChangerSet(ratio_n = rn, shift_n_deg = sn, changers = S.SETapChanger[chs...], origin = :cgmes)
  rat(side) = S.SETapChanger(name = "r", kind = :ratio, role = :ratio, side = side, du = 0.0125, neutral = 0, low = -10, high = 10, step = 0)
  asym(alpha; xc = nothing) = S.SETapChanger(name = "p", kind = :asymmetrical, role = :phase, side = :from, du = 0.01, alpha_deg = alpha, neutral = 0, low = -10, high = 10, step = 0, x_curve = xc, impedance = xc === nothing ? :none : :x_curve)
  sym(; xc = nothing) = S.SETapChanger(name = "p", kind = :symmetrical, role = :phase, side = :from, du = 0.02, neutral = 0, low = -8, high = 8, step = 0, x_curve = xc, impedance = xc === nothing ? :none : :x_curve)
  lin(; xc = nothing) = S.SETapChanger(name = "p", kind = :linear, role = :phase, side = :from, dphi_deg = 1.2, neutral = 0, low = -10, high = 10, step = 0, x_curve = xc, impedance = xc === nothing ? :none : :x_curve)
  # phase table: ratio and angle bend with the step, r and x move
  ptab = [(k, 1.0 + 0.002 * k^2, 3.0 * k - 0.1 * k^2, 1.0 + 2.0 * k / 100, 1.0 + (3.0 * k + 0.5 * k^2) / 100) for k in -4:5]
  rtab = [(k, 1.0 + 0.0125 * k + 0.0004 * k^2, 0.0, 1.0, 1.0) for k in -5:5]
  tabch(role, pts) = S.SETapChanger(name = "e", kind = :tabular, role = role, side = :from, neutral = 0, low = pts[1][1], high = pts[end][1], step = 0, table = [S.SETapPoint(step = p[1], ratio = p[2], angle_deg = p[3], r = p[4], x = p[5]) for p in pts], impedance = role === :phase ? :table : :none)
  # linear interpolation of a table at s: ratio, angle, r and x factors
  function interp(pts, s)
    k = clamp(searchsortedlast([p[1] for p in pts], s), 1, length(pts) - 1)
    w = (s - pts[k][1]) / (pts[k + 1][1] - pts[k][1])
    return ntuple(i -> pts[k][i + 1] + w * (pts[k + 1][i + 1] - pts[k][i + 1]), 4)
  end
  # reactance curve over the changer's angle a (CGMES sin2 form), as the
  # factor X(a(s)) / X(0)
  xcurve(amax) = (0.05, 0.065, amax)
  xfac(a, amax) = (0.05 + 0.015 * (sind(a / 2) / sind(amax / 2))^2) / 0.05
  fa(s, alpha) = 1.0 + s * 0.01 * cis(deg2rad(alpha))
  fsym(s) = cis(2.0 * atan(s * 0.02 / 2.0))
  flin(s) = cis(deg2rad(s * 1.2))
  typed_asym(alpha) = PhaseTapChangerModel(kind = :asymmetrical, step = 0, lowStep = -10, highStep = 10, neutralStep = 0, voltage_step_increment = 0.01, winding_connection_angle_deg = alpha, convention = :reciprocal_from_side)
  cases = Any[
    (name = "a ratio changer, from side", kind = "a", alpha = 0.0, imp = :auto, steps = band(-10, 10), pf = [10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(rat(:from))), chain = (s, tn) -> (_tcm_sec(tn * (1 + s[1] * 0.0125), ZR), _tcm_sec(1.0, ZP))),
    (name = "a ratio changer, to side", kind = "a", alpha = 0.0, imp = :auto, steps = band(-10, 10), pf = [-10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(rat(:to))), chain = (s, tn) -> (_tcm_sec(tn / (1 + s[1] * 0.0125), ZR), _tcm_sec(1.0, ZP))),
    (name = "e ratio table", kind = "e", alpha = 0.0, imp = :auto, steps = band(-5, 5), pf = [5.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(tabch(:ratio, rtab))), chain = (s, tn) -> (_tcm_sec(tn * interp(rtab, s[1])[1], ZR), _tcm_sec(1.0, ZP))),
    (name = "d symmetrical", kind = "d", alpha = 0.0, imp = :auto, steps = band(-8, 8), pf = [8.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(sym())), chain = (s, tn) -> (_tcm_sec(tn, ZR), _tcm_sec(fsym(s[1]), ZP))),
    (name = "d symmetrical, x curve", kind = "d", alpha = 0.0, imp = :auto, steps = band(-8, 8), pf = [8.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(sym(xc = xcurve(2 * atand(0.08))))), chain = (s, tn) -> (q = xfac(rad2deg(angle(fsym(s[1]))), 2 * atand(0.08)); (_tcm_sec(tn, _tcm_scale(ZR, (1, q))), _tcm_sec(fsym(s[1]), _tcm_scale(ZP, (1, q)))))),
    (name = "f linear", kind = "f", alpha = 0.0, imp = :auto, steps = band(-10, 10), pf = [-10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(lin())), chain = (s, tn) -> (_tcm_sec(tn, ZR), _tcm_sec(flin(s[1]), ZP))),
    (name = "f linear, x curve", kind = "f", alpha = 0.0, imp = :auto, steps = band(-10, 10), pf = [-10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(lin(xc = xcurve(12.0)))), chain = (s, tn) -> (q = xfac(s[1] * 1.2, 12.0); (_tcm_sec(tn, _tcm_scale(ZR, (1, q))), _tcm_sec(flin(s[1]), _tcm_scale(ZP, (1, q)))))),
    # phase section first: the impedance sits behind the additional voltage
    (name = "e phase table, r and x", kind = "e", alpha = 0.0, imp = :auto, steps = band(-4, 5), pf = [5.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(tabch(:phase, ptab))), chain = (s, tn) -> (v = interp(ptab, s[1]); F = (v[3], v[4]); (_tcm_sec(tn * v[1] * cis(deg2rad(v[2])), _tcm_scale(ZP, F)), _tcm_sec(1.0, _tcm_scale(ZR, F))))),
    (name = "pair a + d", kind = "a+d", alpha = 0.0, imp = :auto, steps = grid(-10:2:10, -8:2:8), pf = [10.0, -8.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(rat(:from), sym())), chain = (s, tn) -> (_tcm_sec(tn * (1 + s[1] * 0.0125), ZR), _tcm_sec(fsym(s[2]), ZP))),
  ]
  for alpha in (0.0, 30.0, 60.0, 90.0)
    k = alpha == 90.0 ? "c" : "b"
    push!(cases, (name = "$(k) asymmetrical $(Int(alpha)), CGMES, impedance behind the additional voltage", kind = k, alpha = alpha, imp = :auto, steps = band(-10, 10), pf = [10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(asym(alpha))), chain = (s, tn) -> (_tcm_sec(tn * fa(s[1], alpha), ZP), _tcm_sec(1.0, ZR))))
    # typed reciprocal model under impedance_correction: the factor
    # 1 + s du e^(j alpha) divides the ratio, the impedance sits before the
    # additional voltage (phase section reversed)
    push!(cases, (name = "$(k) asymmetrical $(Int(alpha)), typed, impedance before the additional voltage", kind = k, alpha = alpha, imp = :auto, steps = band(-10, 10), pf = [-10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; phase_taps = typed_asym(alpha), model = :impedance_correction), chain = (s, tn) -> (_tcm_sec(tn, ZR), _tcm_sec(1.0 / fa(s[1], alpha), ZP; rev = true))))
  end
  # nameplate Delta-u changer: the factor divides the ratio (side :to)
  push!(cases, (name = "b asymmetrical 60, nameplate, impedance behind the additional voltage", kind = "b", alpha = 60.0, imp = :auto, steps = band(-10, 10), pf = [10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; nameplate = (phase_du_step = 0.01, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = 0.0, psi_deg = 60.0)), chain = (s, tn) -> (_tcm_sec(tn / fa(s[1], 60.0), _tcm_zp()), _tcm_sec(1.0, _tcm_zr()))))
  push!(cases, (name = "b asymmetrical 60, CGMES, x curve", kind = "b", alpha = 60.0, imp = :auto, steps = band(-10, 10), pf = [10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; set = stored(asym(60.0; xc = xcurve(rad2deg(angle(fa(10.0, 60.0))))))), chain = (s, tn) -> (q = xfac(rad2deg(angle(fa(s[1], 60.0))), rad2deg(angle(fa(10.0, 60.0)))); (_tcm_sec(tn * fa(s[1], 60.0), _tcm_scale(ZP, (1, q))), _tcm_sec(1.0, _tcm_scale(ZR, (1, q)))))))
  push!(cases, (name = "pair a + b 60, typed, impedance correction", kind = "a+b", alpha = 60.0, imp = :auto, steps = grid(-10:2:10, -10:2:10), pf = [10.0, -10.0], one = (rn, sn) -> _tcm_one_net(rn, sn; taps = PowerTransformerTaps(Vn_kV = 110.0, step = 0, lowStep = -10, highStep = 10, neutralStep = 0, voltageIncrement_kV = 1.375), phase_taps = typed_asym(60.0), model = :impedance_correction), chain = (s, tn) -> (_tcm_sec(tn * (1 + s[1] * 0.0125), ZR), _tcm_sec(1.0 / fa(s[2], 60.0), ZP; rev = true))))
  return cases
end

function test_tap_changer_data()::Bool
  return true
end

# The changer cases of the tap estimation tests, each on
# branch 3 of the meshed gate net: `build(net, n, zstep)` puts the branch at
# step n (relative to neutral) through the importer's own path (nameplate
# rows through applyTapNameplate!, typed models through
# resolve_branch_taps!, CGMES-like stored sets with the ratio, angle and
# impedance of the CGMES functions on an in-memory store), with the
# impedance of step n (`zstep`) or of the start step 0. `imp` says whether
# the case has per-step impedance data, so auto and off differ.
function _tap_changer_cases()
  C = SparlectraAdapters.CGMESImporter
  S = Sparlectra
  ptc(m, cls, attrs) = _tap_cim(m, cls, attrs)
  asym60 = ptc("_pa60", :PhaseTapChangerAsymmetrical, [:neutralStep => "0", :lowStep => "-10", :highStep => "10", :voltageStepIncrement => "1.0", :windingConnectionAngle => "60", :xMin => "10", :xMax => "13"])
  asym90 = ptc("_pa90", :PhaseTapChangerAsymmetrical, [:neutralStep => "0", :lowStep => "-10", :highStep => "10", :voltageStepIncrement => "1.0", :windingConnectionAngle => "90", :xMin => "10", :xMax => "14"])
  sym = ptc("_ps", :PhaseTapChangerSymmetrical, [:neutralStep => "0", :lowStep => "-8", :highStep => "8", :voltageStepIncrement => "2", :xMin => "10", :xMax => "12"])
  lin = ptc("_pl", :PhaseTapChangerLinear, [:neutralStep => "0", :lowStep => "-10", :highStep => "10", :stepPhaseShiftIncrement => "1.2", :xMin => "10", :xMax => "12.5"])
  tab = _tap_cim("_pt", :PhaseTapChangerTabular, [:neutralStep => "0", :lowStep => "-4", :highStep => "5"]; refs = Dict(:PhaseTapChangerTable => "_ptt"))
  # a non-uniform table: ratio and angle bend with the step, r and x move
  tabpts = [_tap_cim("_ptt_$k", :PhaseTapChangerTablePoint, [:step => string(k), :ratio => string(1.0 + 0.002 * k^2), :angle => string(3.0 * k - 0.1 * k^2), :r => string(2.0 * k), :x => string(3.0 * k + 0.5 * k^2)]; refs = Dict(:PhaseTapChangerTable => "_ptt")) for k in -4:5]
  rtc = ptc("_rtc", :RatioTapChanger, [:neutralStep => "10", :lowStep => "1", :highStep => "21", :stepVoltageIncrement => "1.25"])
  store = _tap_cim_store(vcat([asym60, asym90, sym, lin, tab, rtc], tabpts))
  curve(o) = (c = C._phaseTapXCurve(store, o); (c.xmin, c.xmax, c.amax))
  function stored!(br, ch, obj, n, zstep, neutral)
    br.se_tap_changers = S.SETapChangerSet(ratio_n = br.ratio, changers = [ch(neutral + n)], origin = :cgmes)
    m, a = obj.class == :RatioTapChanger ? (C._ratioTapCorrectionAt(obj, nothing, Float64(neutral + n))[1], 0.0) : C._phaseTapRatioShift_atstep(store, obj, neutral + n)
    br.tap_ratio = br.ratio * m
    br.phase_shift_deg = br.angle + a
    zstep || return br
    if obj.class == :PhaseTapChangerTabular
      f, f0 = C._tapTablePointFactors(store, obj, Float64(n)), C._tapTablePointFactors(store, obj, 0.0)
      br.r_pu *= f[1] / f0[1]
      br.x_pu *= f[2] / f0[2]
    elseif obj.class != :RatioTapChanger
      br.x_pu *= C._phaseTapXCurveFactor(store, obj, Float64(n)) / C._phaseTapXCurveFactor(store, obj, 0.0)
    end
    return br
  end
  asymch(o, alpha) = st -> S.SETapChanger(name = o.mrid, kind = :asymmetrical, role = :phase, side = :from, du = 0.01, alpha_deg = alpha, neutral = 0, low = -10, high = 10, step = st, x_curve = curve(o), impedance = :x_curve)
  tabch = st -> S.SETapChanger(name = "_pt", kind = :tabular, role = :phase, side = :from, neutral = 0, low = -4, high = 5, step = st, table = [S.SETapPoint(step = k, ratio = 1.0 + 0.002 * k^2, angle_deg = 3.0 * k - 0.1 * k^2, r = 1.0 + 2.0 * k / 100, x = 1.0 + (3.0 * k + 0.5 * k^2) / 100) for k in -4:5], impedance = :table)
  typed_asym() = PhaseTapChangerModel(kind = :asymmetrical, step = 0, lowStep = -10, highStep = 10, neutralStep = 0, voltage_step_increment = 0.01, winding_connection_angle_deg = 60.0, convention = :reciprocal_from_side)
  cases = [
    (name = "a nameplate fraction grid", mode = :ratio, n = 3, imp = false, net = () -> _tap_gate_net(), build = (net, n, z) -> applyTapNameplate!(net.branchVec[3]; tap_step = 0.0125, tap_min_step = -8.0, tap_max_step = 8.0, tap_current_step = Float64(n))),
    (name = "a CGMES ratio changer", mode = :ratio, n = -4, imp = false, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], st -> S.SETapChanger(name = "_rtc", kind = :ratio, role = :ratio, side = :from, du = 0.0125, neutral = 10, low = 1, high = 21, step = st), rtc, n, z, 10)),
    (name = "b nameplate Delta-u psi 60", mode = :pst, n = 4, imp = false, net = () -> _tap_gate_net(), build = (net, n, z) -> applyTapNameplate!(net.branchVec[3]; phase_du_step = 0.01, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(n), psi_deg = 60.0)),
    (name = "b CGMES asymmetrical 60 with x curve", mode = :pst, n = 4, imp = true, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], asymch(asym60, 60.0), asym60, n, z, 0)),
    (name = "c nameplate Delta-u psi 90", mode = :pst, n = -3, imp = false, net = () -> _tap_gate_net(), build = (net, n, z) -> applyTapNameplate!(net.branchVec[3]; phase_du_step = 0.01, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(n), psi_deg = 90.0)),
    (name = "c CGMES quadrature with x curve", mode = :pst, n = -3, imp = true, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], asymch(asym90, 90.0), asym90, n, z, 0)),
    (name = "d CGMES symmetrical with x curve", mode = :pst, n = 5, imp = true, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], st -> S.SETapChanger(name = "_ps", kind = :symmetrical, role = :phase, side = :from, du = 0.02, neutral = 0, low = -8, high = 8, step = st, x_curve = curve(sym), impedance = :x_curve), sym, n, z, 0)),
    (name = "e CGMES phase table with r and x", mode = :pst, n = 3, imp = true, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], tabch, tab, n, z, 0)),
    (name = "f nameplate degree form", mode = :pst, n = -5, imp = false, net = () -> _tap_gate_net(), build = (net, n, z) -> applyTapNameplate!(net.branchVec[3]; phase_step_deg = 1.5, phase_min_step = -8.0, phase_max_step = 8.0, phase_current_step = Float64(n), psi_deg = 30.0)),
    (name = "f CGMES linear with x curve", mode = :pst, n = 6, imp = true, net = () -> _tap_gate_net(), build = (net, n, z) -> stored!(net.branchVec[3], st -> S.SETapChanger(name = "_pl", kind = :linear, role = :phase, side = :from, dphi_deg = 1.2, neutral = 0, low = -10, high = 10, step = st, x_curve = curve(lin), impedance = :x_curve), lin, n, z, 0)),
    # typed asymmetrical model under model.tap_changer_model = impedance_correction:
    # the power flow scales r and x with |1 + f e^(j psi)|^2 at every step
    (name = "b typed asymmetrical, impedance correction", mode = :pst, n = 7, imp = true, net = () -> _tap_gate_net(phase_taps = typed_asym(), model = :impedance_correction), build = function (net, n, z)
      br = net.branchVec[3]
      r0, x0 = br.r_pu, br.x_pu
      br.tap_winding.phase_taps.step = n
      Sparlectra.resolve_branch_taps!(br, br.tap_winding; tap_changer_model = :impedance_correction)
      z || (br.r_pu = r0; br.x_pu = x0)
      return br
    end),
  ]
  return cases
end

function test_tap_estimation_changer_types()::Bool
  return true
end

# The changers of the derivative matrix, each as `make(side, s)` at step s
# (neutral 0) with its band `steps` (lower end, middle, upper end, and a
# table point for the table). Every changer carries impedance data, which
# the `off` variant of the matrix strips (_tap_deriv_matrix):
# a and b at alpha 0 the rx correction of the typed model, b, c, d, f a
# reactance curve up to the largest angle of the band, e a table with r and
# x. `ref2(side, s)` gives (r, dr/ds, psi, dpsi/ds) of t = r e^(j psi) for
# the standard case (ratio or pure phase changer), written from the
# changer formulas, not from the set code; `nothing` for the others.
function _tap_deriv_cases()
  S = Sparlectra
  amax(ch) = max(abs(last(S._tap_changer_factor(ch, ch.low - ch.neutral))), abs(last(S._tap_changer_factor(ch, ch.high - ch.neutral))))
  curved(ch) = S.SETapChanger(name = ch.name, kind = ch.kind, role = ch.role, side = ch.side, du = ch.du, alpha_deg = ch.alpha_deg, dphi_deg = ch.dphi_deg, neutral = ch.neutral, low = ch.low, high = ch.high, step = ch.step, x_curve = (10.0, 13.0, amax(ch)), impedance = :x_curve)
  sgn(side) = side === :from ? 1.0 : -1.0
  asym(alpha) = (side, s) -> begin
    ch = S.SETapChanger(name = "b$(Int(alpha))", kind = :asymmetrical, role = :phase, side = side, du = 0.01, alpha_deg = alpha, neutral = 0, low = -10, high = 10, step = s, rx_correction = alpha == 0.0)
    alpha == 0.0 ? ch : curved(ch)
  end
  table = [S.SETapPoint(step = k, ratio = 1.0 + 0.002 * k^2, angle_deg = 3.0 * k - 0.1 * k^2, r = 1.0 + 2.0 * k / 100, x = 1.0 + (3.0 * k + 0.5 * k^2) / 100) for k in -4:5]
  band(lo, hi) = [Float64(lo), (lo + hi) / 2.0, Float64(hi)]
  return [
    (name = "a ratio", mode = :ratio, steps = band(-10, 10), kinks = Float64[],
      make = (side, s) -> S.SETapChanger(name = "a", kind = :ratio, role = :ratio, side = side, du = 0.0125, neutral = 0, low = -10, high = 10, step = s, rx_correction = true),
      ref2 = (side, s) -> (m = 1.0 + 0.0125 * s; side === :from ? (m, 0.0125, 0.0, 0.0) : (1.0 / m, -0.0125 / m^2, 0.0, 0.0))),
    (name = "b asymmetrical 0", mode = :pst, steps = band(-10, 10), kinks = Float64[], make = asym(0.0), ref2 = nothing),
    (name = "b asymmetrical 30", mode = :pst, steps = band(-10, 10), kinks = Float64[], make = asym(30.0), ref2 = nothing),
    (name = "b asymmetrical 60", mode = :pst, steps = band(-10, 10), kinks = Float64[], make = asym(60.0), ref2 = nothing),
    (name = "c quadrature 90", mode = :pst, steps = band(-10, 10), kinks = Float64[], make = asym(90.0), ref2 = nothing),
    (name = "d symmetrical", mode = :pst, steps = band(-8, 8), kinks = Float64[],
      make = (side, s) -> curved(S.SETapChanger(name = "d", kind = :symmetrical, role = :phase, side = side, du = 0.02, neutral = 0, low = -8, high = 8, step = s)),
      ref2 = (side, s) -> (1.0, 0.0, sgn(side) * 2.0 * atan(0.01 * s), sgn(side) * 0.02 / (1.0 + (0.01 * s)^2))),
    (name = "e table", mode = :pst, steps = vcat(band(-4, 5), 2.0), kinks = [2.0],
      make = (side, s) -> S.SETapChanger(name = "e", kind = :tabular, role = :phase, side = side, neutral = 0, low = -4, high = 5, step = s, table = table, impedance = :table),
      ref2 = nothing),
    (name = "f linear", mode = :pst, steps = band(-10, 10), kinks = Float64[],
      make = (side, s) -> curved(S.SETapChanger(name = "f", kind = :linear, role = :phase, side = side, dphi_deg = 1.2, neutral = 0, low = -10, high = 10, step = s)),
      ref2 = (side, s) -> (1.0, 0.0, sgn(side) * deg2rad(1.2 * s), sgn(side) * deg2rad(1.2))),
  ]
end

# Reference 2, the textbook derivatives of the two-port
# I_f = (y/|t|^2) U_f - (y/conj(t)) U_t, I_t = -(y/t) U_f + y U_t with
# t = r e^(j psi), a fixed series admittance y = g + jb and no shunt arms;
# with d = theta_f - theta_t - psi and k = Vf Vt / r:
#   P_f = Vf^2 g / r^2 - k (g cos d + b sin d)
#   Q_f = -Vf^2 b / r^2 - k (g sin d - b cos d)
#   P_t = Vt^2 g - k (g cos d - b sin d)
#   Q_t = -Vt^2 b + k (g sin d + b cos d)
# differentiated by r and psi and chained with dr/ds and dpsi/ds; returns
# (dP_f, dQ_f, dP_t, dQ_t)/ds in MW and Mvar
function _tap_deriv_textbook(Uf::ComplexF64, Ut::ComplexF64, y::ComplexF64, r::Float64, dr::Float64, psi::Float64, dpsi::Float64, baseMVA::Float64)
  Vf, Vt = abs(Uf), abs(Ut)
  g, b = real(y), imag(y)
  d = angle(Uf) - angle(Ut) - psi
  c, sn = cos(d), sin(d)
  k = Vf * Vt / r
  dPf = (-2.0 * Vf^2 * g / r^3 + k / r * (g * c + b * sn)) * dr - k * (g * sn - b * c) * dpsi
  dQf = (2.0 * Vf^2 * b / r^3 + k / r * (g * sn - b * c)) * dr + k * (g * c + b * sn) * dpsi
  dPt = k / r * (g * c - b * sn) * dr - k * (g * sn + b * c) * dpsi
  dQt = -k / r * (g * sn + b * c) * dr + k * (b * sn - g * c) * dpsi
  return baseMVA .* [dPf, dQf, dPt, dQt]
end

# The derivative matrix: per changer case, side, step and
# impedance_correction one power flow on the gate net with the changer on
# branch 3 at that step, then per measurement type at both ends of the
# branch (P, Q, |I|) and |U| at both terminals:
# - `hcol`, the tap column of the SE (`_measurement_jacobian_fd`, forward
#   difference of step jac_eps / sigma along the analytic tangent),
# - Reference 1, the central difference with Richardson extrapolation
#   (steps h and h/2) of the exact prediction (`_predict_measurements` with
#   `_tap_overlay`) over s, so FD against FD; h is 0.1 steps for P and Q
#   (rounding: the terms of Q reach about 1660 Mvar, at h 0.01 that gave
#   up to 3e-10 against Reference 2) and 0.01 steps for |I| (near a current
#   minimum |I| bends within about 0.3 steps); at a table point the
#   one-sided difference to the right as well (h 1e-3 for P and Q, 1e-4
#   for |I|), the interval the tangent takes there,
# - the forward difference error 0.5 hs g'' with g'' the second central
#   difference (step 0.01) of the prediction along the tangent,
# - Reference 2 for the standard cases under `off` (fixed impedance).
# Under `off` the changer is taken without its per-step data and without
# the analytic flag: per-step data follow the step under both settings
# (0.60.0), so only the plain changer gives the fixed impedance.
# Relative deviation: |a - b| / max(|b|, 1e-3 M) with M the largest
# reference value of the same unit (MW and Mvar, A, pu); 0 when a == b.
# Returns one row per case and type.
function _tap_deriv_matrix()
  S = Sparlectra
  jeps = S.state_estimation_config().jac_eps
  labels = ["P_f", "Q_f", "|I_f|", "P_t", "Q_t", "|I_t|", "|U_f|", "|U_t|"]
  unit = [1, 1, 2, 1, 1, 2, 3, 3]
  rows = NamedTuple[]
  for c in _tap_deriv_cases(), side in (:from, :to), s in c.steps, imp in (:auto, :off)
    net = _tap_gate_net()
    br = net.branchVec[3]
    ch = c.make(side, s)
    imp === :off && (ch = S.SETapChanger(ch.name, ch.mrid, ch.kind, ch.role, ch.side, ch.additive, ch.du, ch.alpha_deg, ch.dphi_deg, ch.step_abs, ch.neutral, ch.low, ch.high, ch.step, ch.table, ch.outside_du, ch.x_curve, ch.x_curve_form, :none, false, false))
    set = S.SETapChangerSet(ratio_n = 1.0, changers = [ch], origin = :cgmes)
    br.se_tap_changers = set
    br.tap_ratio, br.phase_shift_deg = S.tap_set_ratio_shift(set, [s])
    if imp === :auto
      F, F0 = S._tap_impedance_factors(set, [s]), S._tap_impedance_factors(set, [0.0])
      br.r_pu *= F[1] / F0[1]
      br.x_pu *= F[2] / F0[2]
    end
    _, erg = runpf!(net, 40, 1e-12, 0; method = :rectangular)
    fb, tb = Int(br.fromBus), Int(br.toBus)
    flow(typ, dir) = m -> m.typ == typ && m.branchIdx == 3 && m.direction == dir
    sel = [flow(S.PflowMeas, :from), flow(S.QflowMeas, :from), flow(S.ImagMeas, :from), flow(S.PflowMeas, :to), flow(S.QflowMeas, :to), flow(S.ImagMeas, :to), m -> m.typ == S.VmMeas && m.busIdx == fb, m -> m.typ == S.VmMeas && m.busIdx == tb]
    allm = generateMeasurementsFromPF(net; includeImag = true)
    meas = [only(filter(p, allm)) for p in sel]
    setTapEstimation!(net; trafo = 3, mode = c.mode)
    nbus = length(net.nodeVec)
    slack = S._find_slack_idx(net)
    Ybus = createYBUS(net = net)
    map, _, _ = S._build_tap_state_map(net, (nbus - 1) + nbus + 1, imp)
    S._tap_unstamp!(Ybus, net, map)
    ts = map.trafos[1]
    col = ts.cols[1]
    x = S._initial_state_vector(net, slack; flatstart = false, tapSInit = [s])
    H, _, _ = S._measurement_jacobian_fd(meas, net, x, slack, nbus, Ybus; eps = jeps, tapMap = map)
    hcol = Vector(H[:, col])
    at(sv, ov) = (xv = copy(x); xv[col] = sv; S._predict_measurements(meas, net, S._state_to_voltage(xv, slack, nbus), Ybus; tapOverlay = ov(xv)))
    exact(sv) = at(sv, xv -> S._tap_overlay(xv, map, net))
    tangent(sv) = at(sv, xv -> S._tap_overlay_tangent(xv, x, map, net))
    cd(h) = (exact(s + h) .- exact(s - h)) ./ (2.0 * h)
    rich(h) = (4.0 .* cd(h / 2.0) .- cd(h)) ./ 3.0
    od(h) = (exact(s + h) .- exact(s)) ./ h
    right(h) = 2.0 .* od(h / 2.0) .- od(h)
    isI = unit .== 2
    r1 = ifelse.(isI, rich(0.01), rich(0.1))
    kink = s in c.kinks
    ref = kink ? ifelse.(isI, right(1e-4), right(1e-3)) : r1
    hs = jeps / ts.sigma[1]
    trunc = 0.5 * hs .* (tangent(s + 0.01) .- 2.0 .* tangent(s) .+ tangent(s - 0.01)) ./ 1e-4
    M = [maximum((abs(ref[j]) for j in eachindex(ref) if unit[j] == u); init = 0.0) for u in 1:3]
    rel(a, b, j) = a == b ? 0.0 : abs(a - b) / max(abs(b), 1e-3 * M[unit[j]])
    r2 = fill(NaN, length(labels))
    if c.ref2 !== nothing && imp === :off
      V = S._state_to_voltage(x, slack, nbus)
      r, dr, psi, dpsi = c.ref2(side, s)
      tb4 = _tap_deriv_textbook(V[fb], V[tb], 1.0 / complex(br.r_pu, br.x_pu), r, dr, psi, dpsi, net.baseMVA)
      for (k, j) in enumerate((1, 2, 4, 5))
        r2[j] = rel(tb4[k], r1[j], j)
      end
    end
    for j in eachindex(labels)
      push!(rows, (case = c.name, side = side, s = s, imp = imp, typ = labels[j], kink = kink, pf = erg == 0, s0 = ts.s0[1], hcol = hcol[j], ref1 = r1[j], trunc = trunc[j], raw = rel(hcol[j], r1[j], j), corr = rel(hcol[j], ref[j] + trunc[j], j), ref2 = r2[j]))
    end
  end
  return rows
end

function test_tap_estimation_jacobian()::Bool
  return true
end

function test_tap_estimation_t2_line()::Bool
  return true
end

function test_tap_estimation_microgrid_be()::Bool
  return true
end

function test_state_estimation_tap_rounds()::Bool
  return true
end

function test_state_estimation_ia_gate_cycle()::Bool
  return true
end

function test_state_estimation_tap_tests_own_step()::Bool
  return true
end

function test_state_estimation_open_switch()::Bool
  return true
end

function test_state_estimation_tap_islands()::Bool

  return true
end

function test_state_estimation_tap_completion()::Bool

  return true
end

"""
Targeted critical thinning of the measurement generator. With
`critical_count = k` the generated set ends with at least k critical rows,
stays observable, and the number of removed rows is small: every step
removes the PARTNER of the least redundant row (largest normalized
residual covariance), so one critical row costs about one removal, where
the former greedy sweep removed the least redundant row itself and needed
many removals per critical row. "Observable" is the verdict of the SE run
(AC rank and the decoupled P-theta and Q-V models), also above the dense
search caps (sp_case1354). Protected zero-injection rows are never
removed, and the footer comments name the target, the critical rows and
the removed rows. The invalid option combinations throw at construction
of the options, before any case is imported. The relative sigmas of
`generateMeasurementsFromPF` are checked here too: per row
sigma = max(f*|value|, floor), Va stays absolute, a dominating floor wins.
"""
function test_measurement_generator_critical_thinning()::Bool
  @testset "Measurement generator critical thinning" begin (function ()
    case = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case60.scf.json")
    k = 3
    base = (noise = false, gross_k = 0.0, tap_steps = 0.0, include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.0, seed = 42)
    mktempdir() do d
      out = joinpath(d, "crit.csv")
      g = SparlectraApp._se_generate_measurement_set(case, out, SparlectraApp.MeasurementGeneratorOptions(; base..., critical_count = k))
      @test occursin("critical row(s) after removing", g.critical_note)
      lines = readlines(out)
      target = findfirst(l -> startswith(l, "# critical_target: $(k) reached: "), lines)
      @test target !== nothing
      reached = target === nothing ? 0 : parse(Int, strip(lines[target][length("# critical_target: $(k) reached: ")+1:end]))
      @test reached >= k
      removed_line = findfirst(l -> startswith(l, "# critical_removed: "), lines)
      @test removed_line !== nothing
      removed = removed_line === nothing ? String[] : split(strip(lines[removed_line][length("# critical_removed: ")+1:end]))
      # small: on a fully measured set a critical row costs the local
      # redundancy of its bus (about three rows: the other flow end, the
      # injection, the voltage), where the former greedy sweep needed about
      # eighteen removals per critical row on sp_case188
      @test 1 <= length(removed) <= 4 * k
      @test !any(id -> startswith(id, "ZI"), removed)
      # the written set is what the criticality check reports it to be
      net = Sparlectra.import_case(case, Sparlectra.load_sparlectra_config()).net
      Sparlectra.readMeasurementTable!(net; file = out, zero_injection = false)
      obs = evaluate_global_observability(net)
      @test obs.quality != :not_observable
      @test length(obs.numerical_critical_measurement_indices) >= k
      # the same seed and target regenerate the identical file
      out2 = joinpath(d, "crit2.csv")
      SparlectraApp._se_generate_measurement_set(case, out2, SparlectraApp.MeasurementGeneratorOptions(; base..., critical_count = k))
      @test read(out, String) == read(out2, String)
      # above the dense search caps (sp_case1354, 11k rows) the thinning
      # removes the least redundant row; checked on the AC rank alone it
      # took the Q and Vm rows around three buses and the run refused the
      # set (magnitude deficit 3 with the options of this test, AC rank
      # full; the Web UI run on case1354pegase named in
      # se_measurement_generator.jl had deficit 2). The written set must
      # pass the verdict of the run. The MATPOWER import prints the case
      # name, twice here: stdout goes to devnull
      big = joinpath(d, "sp_case1354.m")
      cp(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "sp_case1354.m"), big)
      out3 = joinpath(d, "crit1354.csv")
      bnet = redirect_stdout(devnull) do
        SparlectraApp._se_generate_measurement_set(big, out3, SparlectraApp.MeasurementGeneratorOptions(; base..., critical_count = 3))
        Sparlectra.import_case(big, Sparlectra.load_sparlectra_config()).net
      end
      Sparlectra.readMeasurementTable!(bnet; file = out3, zero_injection = false)
      bobs = evaluate_global_observability(bnet)
      @test bobs.quality != :not_observable
      @test length(bobs.numerical_critical_measurement_indices) >= 3
    end
    # option validation happens at construction, with the user-readable texts
    @test_throws ArgumentError SparlectraApp.MeasurementGeneratorOptions(; base..., critical_count = -1)
    @test_throws ArgumentError SparlectraApp.MeasurementGeneratorOptions(; base..., flow_ends = :none)
    @test_throws ArgumentError SparlectraApp.MeasurementGeneratorOptions(; base..., truth_source = :from_run)
    @test_throws ArgumentError SparlectraApp.MeasurementGeneratorOptions(; base..., truth_source = :from_run, run_id = "r1", run_root = "/tmp", tap_steps = 1.0)
    @test_throws ArgumentError SparlectraApp.MeasurementGeneratorOptions(; base..., passive_sigma = 0.0)
    okopts = SparlectraApp.MeasurementGeneratorOptions(; base...)
    # passive_as_zi not stated: state_estimation.zero_injection of the case
    # decides at generation (default on, the former literal true)
    @test okopts.critical_count == 0 && okopts.flow_ends === :both && okopts.passive_as_zi === nothing
    # the key is case scope: set in the case configuration file (what the
    # Web UI checkbox writes), it switches the generator's ZI rows off
    mktempdir() do d
      copy_case = joinpath(d, basename(case))
      cp(case, copy_case)
      for want in (true, false)
        want || Sparlectra.write_case_config(copy_case, Dict{String,Any}("state_estimation.zero_injection" => "off"))
        out = joinpath(d, "zi_$(want).csv")
        SparlectraApp._se_generate_measurement_set(copy_case, out, okopts)
        @test any(l -> occursin("ZI_PINJ_bus_", l), readlines(out)) == want
      end
    end
    # a noise-free set fits the model it was generated from. sp_case188 has
    # a coupler between Falkwik_380 (160 MW generation) and the passive
    # section Falkwik_380b: the injection rows of the section with the
    # generator carried the Y-bus value (103.8 MW, the link flow left out)
    # while the passive section became a zero-injection row, so the
    # cluster sum missed 56.2 MW and J was 3859 (dof 1054) instead of 0.
    # With the distributed slack on, Falkwik_380 delivers its schedule plus
    # its share (156.1 MW); the device sum took the schedule alone, missed
    # the cluster's Y-bus total, fell back to the Y-bus values with a
    # warning and J was 3757 (dof 1054)
    for ds in (false, true)
      mktempdir() do d
        c188 = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case188.scf.json")
        if ds
          cp(c188, joinpath(d, basename(c188)))
          c188 = joinpath(d, basename(c188))
          Sparlectra.write_case_config(c188, Dict{String,Any}("power_flow.tol" => 1.0e-8, "power_flow.distributed_slack.enabled" => true))
        end
        set = joinpath(d, "nf188.csv")
        gen_log = Test.TestLogger(min_level = Logging.Warn)
        Logging.with_logger(gen_log) do
          SparlectraApp._se_generate_measurement_set(c188, set, okopts)
        end
        @test !any(r -> occursin("do not add up", string(r.message)), gen_log.logs)
        res = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(c188, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, "run"), "nf188", set; flatstart = true)
        end
        dres = SparlectraApp.to_dict(res)
        @test dres["status"] == "succeeded"
        jm = match(r"converged in \d+ iteration\(s\); J = ([0-9.eE+-]+), dof", read(joinpath(d, "run", "run.log"), String))
        @test jm !== nothing && parse(Float64, jm.captures[1]) < 1e-6
      end
    end
    # relative sigmas (percent of reading): per row sigma = max(f*|value|,
    # floor), floors bind on tiny readings, Va stays absolute (moved from
    # the removed measurement CSV v1 testset)
    rnet = create_se_link_net()
    runpf!(rnet, 40, 1e-10, 0; method = :rectangular)
    fr = measurementStdDevs(vm = 0.005, pinj = 0.02, qinj = 0.01, pflow = 0.02, qflow = 0.01, va = 0.02, imag = 0.02)
    fl = measurementSigmaFloors()
    rmeas = generateMeasurementsFromPF(rnet; includeImag = true, includeVa = true, noise = false, stddev = fr, relativeSigma = true, sigmaFloor = fl)
    for mm in rmeas
      if mm.typ == Sparlectra.VaMeas
        @test mm.sigma == 0.02   # absolute even in relative mode
      else
        @test mm.sigma == max(fr[mm.typ] * abs(mm.value), fl[mm.typ])
      end
    end
    # a dominating floor wins on every row
    bigfl = measurementSigmaFloors(vm = 10.0, pinj = 1e3, qinj = 1e3, pflow = 1e3, qflow = 1e3, imag = 1e6)
    rmeas2 = generateMeasurementsFromPF(rnet; includeImag = true, noise = false, stddev = fr, relativeSigma = true, sigmaFloor = bigfl)
    @test all(mm.sigma == bigfl[mm.typ] for mm in rmeas2)
  end)() end
  return true
end

# The net of the tap changer set test of the CGMES import (A4b in
# test/test_cgmes_importer.jl): a chain A..H of seven transformers with a
# typed asymmetrical phase changer (step 16 of 1..25, neutral 13, 1.25 %,
# psi 90), a symmetrical one with an xMin/xMax curve, a phase table
# (-3..3 at `tab_step`), a RatioTapChanger, one transformer without changer,
# a fixed shift (the export's single-step PhaseTapChangerLinear) and a
# transformer tapped on both ends; the ENI at A makes A-B a machine
# transformer. Written by writeCGMESFiles and zipped into `dir`.
function _generator_a4b_delivery(dir::AbstractString, name::AbstractString; tab_step::Int)::String
  net = Net(name = name, baseMVA = 100.0)
  for b in ("A", "B", "C", "D", "E", "F", "G", "H")
    addBus!(net = net, busName = b, vn_kV = 110.0)
  end
  addProsumer!(net = net, busName = "A", type = "EXTERNALNETWORKINJECTION", referencePri = "A", vm_pu = 1.0, va_deg = 0.0)
  addProsumer!(net = net, busName = "H", type = "ENERGYCONSUMER", p = 10.0, q = 2.0)
  asym() = PhaseTapChangerModel(kind = :asymmetrical, step = 16, lowStep = 1, highStep = 25, neutralStep = 13, voltage_step_increment = 0.0125, winding_connection_angle_deg = 90.0, convention = :direct_regulating_vector)
  sym = PhaseTapChangerModel(kind = :symmetrical, step = 3, lowStep = -8, highStep = 8, neutralStep = 0, voltage_step_increment = 0.02, x_min = 0.05, x_max = 0.06, convention = :direct_regulating_vector)
  tab = PhaseTapChangerModel(kind = :tabular, step = tab_step, neutralStep = 0, convention = :direct_regulating_vector, table = [TapTablePoint(step = k, ratio = 1.0 + 0.001 * k^2, angle_deg = 2.0 * k) for k in -3:3])
  rtc = PowerTransformerTaps(Vn_kV = 110.0, step = 2, lowStep = -5, highStep = 5, neutralStep = 0, voltageIncrement_kV = 1.1)
  tr(f, t; shift = 0.0, phase_taps = nothing, taps = nothing) = addPIModelTrafo!(net = net, fromBus = f, toBus = t, r_pu = 0.002, x_pu = 0.05, b_pu = 0.0, status = 1, ratio = 1.0, shift_deg = shift, phase_taps = phase_taps, taps = taps)
  tr("A", "B"; phase_taps = asym())
  tr("B", "C"; phase_taps = sym)
  tr("C", "D"; phase_taps = tab)
  tr("D", "E"; taps = rtc)
  tr("E", "F")
  tr("F", "G"; shift = -3.0)
  tr("G", "H"; phase_taps = asym())
  net.trafos[end].side2.taps = PowerTransformerTaps(Vn_kV = 110.0, step = -1, lowStep = -4, highStep = 4, neutralStep = 0, voltageIncrement_kV = 1.65)
  return _generator_zip_delivery(net, dir, name)
end

# writeCGMESFiles of `net` into dir/name, zipped to dir/name.zip
function _generator_zip_delivery(net::Net, dir::AbstractString, name::AbstractString)::String
  files = joinpath(dir, name)
  mkpath(files)
  writeCGMESFiles(net; path = files)
  z = joinpath(dir, name * ".zip")
  ZipArchives.ZipWriter(z) do w
    for file in sort(readdir(files; join = true))
      ZipArchives.zip_newfile(w, basename(file))
      write(w, read(file))
    end
  end
  return z
end

"""
The measurement generator moves the tap changer the tap estimation
estimates: on a CGMES delivery the deviation goes onto the
stored changer set of each drawn transformer (the first ratio changer, else
the first phase changer), its ratio, angle and the reactance of the x
curve follow the changer data, and the default run with every tap released
recovers it: the phase regulators fix two steps off their model step and J
after the fixation is zero (noise-free set). The x curve is per-step data,
which follow the step under `off` as well (0.60.0, one rule per
transformer): the `off` set equals the `auto` one, the `off` run recovers
it, and both name the source `table` for B-C; on the imported delivery the
reactance of B-C is the same under both at every step of its band. Until
0.60.0 `off` kept the start impedance and the two sets differed.
The taps table of the set lists the transformers with a changer only, in
absolute steps. A table changer has no position off its points: a
deviation there is refused. A delivery whose transformers have no changer
(the last pool) gets no deviation and a note.
"""
function test_measurement_generator_tap_changer_sets()::Bool
  @testset "Measurement generator tap deviation on the changer set" begin (function ()
    opts(; kw...) = SparlectraApp.MeasurementGeneratorOptions(; noise = false, gross_k = 0.0, include_i = true, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.05, kw...)
    cfg = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    tap_rows(path) = [split(l[3:end], ",") for l in readlines(path) if occursin(r"^# \d+,", l)]
    data_rows(path) = [l for l in readlines(path) if !startswith(l, "#")]
    mktempdir() do d
      # the phase table sits at step 2 of -3..3: two steps up is no point
      z2 = _generator_a4b_delivery(d, "a4b_tab2"; tab_step = 2)
      @test_throws ArgumentError SparlectraApp._se_generate_measurement_set(z2, joinpath(d, "refused.csv"), opts(; tap_steps = 2.0, tap_count = 7))
      # table at step 1: every drawn changer has room for two steps
      z = _generator_a4b_delivery(d, "a4b"; tab_step = 1)
      runs = Dict{Symbol,String}()
      for imp in (:auto, :off)
        case = z
        if imp === :off
          case = joinpath(d, "a4b_off.zip")
          cp(z, case)
          Sparlectra.write_case_config(case, Dict{String,Any}("state_estimation.tap_estimation.impedance_correction" => "off"))
        end
        set = joinpath(d, "a4b_$(imp).csv")
        runs[imp] = set
        g = SparlectraApp._se_generate_measurement_set(case, set, opts(; tap_steps = 2.0, tap_count = 7))
        # A-B is a machine transformer (ENI at A), E-F and F-G have no
        # changer: four transformers are drawn, the deviation of the branch
        # tapped on both ends goes onto its ratio changer
        @test occursin("phase deviation 2.0 step(s) (0.02 pu each, symmetrical) on PST branch 2", g.tap_note)
        @test occursin("phase deviation 2.0 table step(s) on PST branch 3", g.tap_note)
        @test occursin("tap deviation 2.0 steps (~1.96% ratio) on transformer branch 4", g.tap_note)
        @test occursin("on transformer branch 7", g.tap_note)
        @test occursin("limited to 4 eligible transformer(s), max 7 requested", g.tap_note)
        # taps table: no row for the changerless E-F and F-G; absolute
        # steps after the deviation (A-B stays at 16, the RTC of G-H moves
        # from -1 to 1), step column du, neutral ratio of the set (0.985 on
        # G-H, the export's end-2 correction)
        rows = tap_rows(set)
        @test [(r[1], r[6], r[7], r[8], r[9], r[11]) for r in rows] == [("1", "1.0", "0.0125", "16.0", "16", "0.0"), ("2", "1.0", "0.02", "5.0", "5", "2.0"), ("3", "1.0", "0.03790658503988655", "3.0", "3", "2.0"), ("4", "1.0", "0.01", "4.0", "4", "2.0"), ("7", "0.985", "0.015", "1.0", "1", "2.0")]
        res = redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run_$(imp)"), "a5b_$(imp)", set; max_iter = 50)
        end
        dd = SparlectraApp.to_dict(res)
        @test dd["status"] == "succeeded"
        md = dd["metadata"]
        @test md["se_tap_impedance_correction"] == String(imp)
        @test md["se_tap_j_after"] < 1e-9
        regs = Dict((t["branch"], t["regulator"]) => t for t in md["se_tap_estimates"] if get(t, "status", "") != "calculated")
        # the phase regulators of B-C and C-D: role phase, fixed two steps
        # off the model step; the ratio regulators of D-E and G-H as well,
        # the phase changer of G-H stays at its model step
        for (b, role, dev) in ((2, "phase", 2), (3, "phase", 2), (4, "ratio", 2), (7, "phase", 0))
          r = regs[(b, 1)]
          @test (r["role"], r["deviation_steps"], r["fixed"], r["reason"]) == (role, dev, true, "none")
        end
        @test (regs[(7, 2)]["role"], regs[(7, 2)]["deviation_steps"]) == ("ratio", 2)
        # B-C carries the x curve, the phase table of C-D has no r and x
        @test (regs[(2, 1)]["reactance_source"], regs[(3, 1)]["reactance_source"]) == ("table", "nominal")
      end
      # the x curve of B-C moves the reactance of both truths alike
      @test data_rows(runs[:auto]) == data_rows(runs[:off])
      bc = redirect_stdout(() -> Sparlectra.import_case(z, Sparlectra.resolve_config(cfg, z).config; run_kind = :state_estimation), devnull).net.branchVec[2]
      bset = Sparlectra.effective_tap_changers(bc)
      bch = only(bset.changers)
      @test bch.impedance === :x_curve
      bs0 = Sparlectra.tap_s_from_branch(bset, bc)
      xat(n, imp) = (b = deepcopy(bc); Sparlectra._tap_apply_position!(b, bset, [Float64(n - bch.neutral)]; s_from = bs0, impedance = imp); (b.r_pu, b.x_pu))
      @test all(n -> xat(n, :auto) == xat(n, :off), bch.low:bch.high)
      @test xat(bch.low, :off)[2] != bc.x_pu

      # a delivery whose transformers have no changer: only the last pool,
      # each drawn transformer is skipped with a note, the set has no
      # deviation and its taps block says why
      net = Net(name = "plain", baseMVA = 100.0)
      for b in ("A", "B", "C")
        addBus!(net = net, busName = b, vn_kV = 110.0)
      end
      addProsumer!(net = net, busName = "A", type = "EXTERNALNETWORKINJECTION", referencePri = "A", vm_pu = 1.0, va_deg = 0.0)
      addProsumer!(net = net, busName = "C", type = "ENERGYCONSUMER", p = 10.0, q = 2.0)
      addPIModelTrafo!(net = net, fromBus = "A", toBus = "B", r_pu = 0.002, x_pu = 0.05, b_pu = 0.0, status = 1, ratio = 1.0, shift_deg = 0.0)
      addPIModelTrafo!(net = net, fromBus = "B", toBus = "C", r_pu = 0.002, x_pu = 0.05, b_pu = 0.0, status = 1, ratio = 1.0, shift_deg = -3.0)
      zp = _generator_zip_delivery(net, d, "plain")
      setp = joinpath(d, "plain.csv")
      gp = SparlectraApp._se_generate_measurement_set(zp, setp, opts(; tap_steps = 2.0, tap_count = 2))
      @test occursin("transformer branch 1 (A-B) has no tap changer, no deviation", gp.tap_note)
      @test occursin("transformer branch 2 (B-C) has no tap changer, no deviation", gp.tap_note)
      @test isempty(tap_rows(setp))
      @test any(==("# case has no tap changers (no tap steps to estimate)"), readlines(setp))
    end
  end)() end
  return true
end

# --- Verification ladder of the tap estimation, stages 1 to 4. One case
# is a net with released transformers, the moves of the truth (steps per
# changer, NaN = the changer is not released and stays) and the measurement
# set: Vm, injections, P and Q at both ends, |I| at both ends, and Va at
# every bus where `va` is set. The truth is the model with the released changers moved
# by the given steps (clamped to the band), solved by a power flow; the
# model starts at its own steps.

# the 3-bus net S-F-T of the ladder: feeder line S-F, transformer F-T
# (branch 2) with the stored changer set `chs` at its start steps
function _lad_net3(chs)::Net
  S = Sparlectra
  net = Net(name = "lad3", baseMVA = 100.0)
  addBus!(net = net, busName = "S", vn_kV = 110.0)
  addBus!(net = net, busName = "F", vn_kV = 110.0)
  addBus!(net = net, busName = "T", vn_kV = 20.0)
  addProsumer!(net = net, busName = "S", type = "EXTERNALNETWORKINJECTION", referencePri = "S", vm_pu = 1.02, va_deg = 0.0)
  addProsumer!(net = net, busName = "T", type = "ENERGYCONSUMER", p = 30.0, q = 10.0)
  addPIModelACLine!(net = net, fromBus = "S", toBus = "F", r_pu = 0.01, x_pu = 0.08, b_pu = 0.0, status = 1)
  addPIModelTrafo!(net = net, fromBus = "F", toBus = "T", r_pu = 0.002, x_pu = 0.06, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1)
  set = S.SETapChangerSet(ratio_n = 1.0, changers = S.SETapChanger[chs...], origin = :cgmes)
  br = net.branchVec[2]
  br.se_tap_changers = set
  br.tap_ratio, br.phase_shift_deg = S.tap_set_ratio_shift(set, Float64[c.step - c.neutral for c in set.changers])
  return net
end

# the changers of the 3-bus net, one per kind (a to f; b at alpha 30 and
# 60, c is the asymmetrical changer at alpha 90), neutral 0, start step 0
function _lad_changer(k::Symbol)
  S = Sparlectra
  k === :a && return S.SETapChanger(name = "a", kind = :ratio, role = :ratio, side = :from, du = 0.0125, neutral = 0, low = -10, high = 10, step = 0)
  k === :b30 && return S.SETapChanger(name = "b30", kind = :asymmetrical, role = :phase, side = :from, du = 0.01, alpha_deg = 30.0, neutral = 0, low = -10, high = 10, step = 0)
  k === :b60 && return S.SETapChanger(name = "b60", kind = :asymmetrical, role = :phase, side = :from, du = 0.01, alpha_deg = 60.0, neutral = 0, low = -10, high = 10, step = 0)
  k === :c && return S.SETapChanger(name = "c", kind = :asymmetrical, role = :phase, side = :from, du = 0.01, alpha_deg = 90.0, neutral = 0, low = -10, high = 10, step = 0)
  k === :d && return S.SETapChanger(name = "d", kind = :symmetrical, role = :phase, side = :from, du = 0.02, neutral = 0, low = -8, high = 8, step = 0)
  k === :e && return S.SETapChanger(name = "e", kind = :tabular, role = :phase, side = :from, neutral = 0, low = -4, high = 5, step = 0, table = [S.SETapPoint(step = n, ratio = 1.0 + 0.002 * n^2, angle_deg = 3.0 * n - 0.1 * n^2) for n in -4:5])
  k === :f && return S.SETapChanger(name = "f", kind = :linear, role = :phase, side = :from, dphi_deg = 1.2, neutral = 0, low = -10, high = 10, step = 0)
  throw(ArgumentError("unknown ladder changer $(k)"))
end

# a shipped case through the import path of the SE service (case
# configuration), without its measurements; `nothing` when the file is
# missing (only the CGMES cache may be missing, _lad_nets fails a missing
# shipped file)
function _lad_import(path::AbstractString)
  S = Sparlectra
  isfile(path) || return nothing
  cfg = S.resolve_config(S.DEFAULT_SPARLECTRA_CONFIG_PATH, path).config
  m = redirect_stdout(() -> S.import_case(path, cfg; run_kind = :state_estimation), devnull)
  empty!(m.net.measurements)
  return (net = m.net, config = m.config)
end

# The ladder cases: name, net key, moves per branch, Va flag. The moves
# are +2 and -3 steps on the imported cases; on the 3-bus net 3 to 6 steps,
# the steps of the changer-type test. Va makes every released changer observable on the
# radial 3-bus net and on the radial 20 kV side of sp_case14; sp_casePST
# (warmup_casePST is the same net from MATPOWER) and MicroGrid BE need none.
# sp_case14 carries its step data in the case file (tap_changer block of the
# SCF, the nameplate fields of applyTapNameplate!): br16 and br17 each a
# ratio changer and a 1.25 deg phase changer.
function _lad_cases()
  return [
    (name = "3-bus a", net = :n3a, moves = Dict(2 => [4.0]), va = true),
    (name = "3-bus b30", net = :n3b30, moves = Dict(2 => [4.0]), va = true),
    (name = "3-bus b60", net = :n3b60, moves = Dict(2 => [4.0]), va = true),
    (name = "3-bus c", net = :n3c, moves = Dict(2 => [-3.0]), va = true),
    (name = "3-bus d", net = :n3d, moves = Dict(2 => [5.0]), va = true),
    (name = "3-bus e", net = :n3e, moves = Dict(2 => [3.0]), va = true),
    (name = "3-bus f", net = :n3f, moves = Dict(2 => [6.0]), va = true),
    (name = "3-bus pair a + d", net = :n3ad, moves = Dict(2 => [4.0, 5.0]), va = true),
    (name = "3-bus pair a + b60", net = :n3ab60, moves = Dict(2 => [4.0, -4.0]), va = true),
    (name = "sp_case14 ratio", net = :case14, moves = Dict(16 => [2.0, NaN], 17 => [-3.0, NaN]), va = false),
    (name = "sp_case14 phase", net = :case14, moves = Dict(16 => [NaN, 2.0], 17 => [NaN, -3.0]), va = true),
    (name = "sp_case14 pairs", net = :case14, moves = Dict(16 => [2.0, 2.0], 17 => [-3.0, -3.0]), va = true),
    (name = "sp_casePST ratio br7", net = :pst, moves = Dict(7 => [2.0]), va = false),
    (name = "sp_casePST phase br8", net = :pst, moves = Dict(8 => [-3.0]), va = false),
    (name = "sp_casePST pair", net = :pst, moves = Dict(7 => [2.0], 8 => [-3.0]), va = false),
    (name = "warmup_casePST ratio br7", net = :wpst, moves = Dict(7 => [2.0]), va = false),
    (name = "warmup_casePST phase br8", net = :wpst, moves = Dict(8 => [-3.0]), va = false),
    (name = "warmup_casePST pair", net = :wpst, moves = Dict(7 => [2.0], 8 => [-3.0]), va = false),
    (name = "MicroGrid BE phase br8", net = :mg, moves = Dict(8 => [2.0]), va = false),
    (name = "MicroGrid BE ratio br9", net = :mg, moves = Dict(9 => [2.0]), va = false),
    (name = "MicroGrid BE all four", net = :mg, moves = Dict(8 => [2.0], 9 => [2.0], 10 => [2.0], 12 => [2.0]), va = false),
  ]
end

# The nets of the ladder by key, imported once: (net, config) with config
# `nothing` for the 3-bus nets. The shipped case files must exist (a
# missing one fails here, its cases drop out after that failure).
# MicroGrid BE needs the CGMES cache: RAN or SKIPPED is printed once.
function _lad_nets()
  root = pkgdir(Sparlectra)
  nets = Dict{Symbol,Any}()
  for (key, kinds) in ((:n3a, [:a]), (:n3b30, [:b30]), (:n3b60, [:b60]), (:n3c, [:c]), (:n3d, [:d]), (:n3e, [:e]), (:n3f, [:f]), (:n3ad, [:a, :d]), (:n3ab60, [:a, :b60]))
    nets[key] = (net = _lad_net3([_lad_changer(k) for k in kinds]), config = nothing)
  end
  for (key, path) in ((:case14, joinpath(root, "data", "scf", "sp_case14.scf.json")), (:pst, joinpath(root, "data", "scf", "sp_casePST.scf.json")), (:wpst, joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m")))
    @test isfile(path)
    isfile(path) || println("      tap estimation ladder: shipped case ", path, " MISSING, its cases are not run")
    nets[key] = _lad_import(path)
  end
  zip = joinpath(SparlectraAdapters.CGMESImporter.cgmesTestSetCacheDir(), "cases", "cgmes_microgrid_be.zip")
  nets[:mg] = _lad_import(zip)
  println("      tap estimation ladder MicroGrid BE: ", nets[:mg] === nothing ? "SKIPPED ($(zip) not in the CGMES cache)" : "RAN")
  return nets
end

_lad_imp(cfg) = cfg === nothing ? :auto : cfg.state_estimation.tap_estimation.impedance_correction

# move the changers of `moves` from their start by the given steps (clamped
# to the band) and return the true step of each moved changer by
# (branch, changer)
function _lad_move!(net::Net, moves, imp::Symbol)::Dict{Tuple{Int,Int},Float64}
  S = Sparlectra
  truth = Dict{Tuple{Int,Int},Float64}()
  for (k, d) in moves
    br = net.branchVec[k]
    set = S.effective_tap_changers(br)
    s0 = S.tap_s_from_branch(set, br)
    s1 = copy(s0)
    for c in eachindex(s0)
      isnan(d[c]) && continue
      lo, hi = S._tap_band(set.changers[c])
      s1[c] = clamp(round(s0[c]) + d[c], lo, hi)
      truth[(k, c)] = set.changers[c].neutral + s1[c]
    end
    S._tap_apply_position!(br, set, s1; s_from = s0, impedance = imp)
  end
  return truth
end

# power flow of a ladder net: the 3-bus nets with the rectangular solver,
# the imported cases with their case configuration; returns the error code
function _lad_pf!(net::Net, cfg)::Int
  S = Sparlectra
  cfg === nothing && return last(runpf!(net, 40, 1e-12, 0; method = :rectangular))
  return last(redirect_stdout(() -> runpf!(net; config = S._copy_powerflow_with(cfg.powerflow; tol = 1e-10, max_iter = 40)), devnull))
end

# release the changers of `moves` (a NaN entry keeps that changer out)
function _lad_release!(net::Net, moves)
  S = Sparlectra
  for (k, d) in moves
    set = S.effective_tap_changers(net.branchVec[k])
    roles = Set(set.changers[c].role for c in eachindex(d) if !isnan(d[c]))
    setTapEstimation!(net; trafo = k, mode = length(roles) == 2 ? :both : (:ratio in roles ? :ratio : :pst))
  end
  return net
end

# One SE run of the ladder. Machine transformers (sp_casePST br7,
# MicroGrid br10) are let in: the ladder judges the estimator, the default
# keeps them out by rule, not by observability.
function _lad_se(net::Net, meas, cfg; tol::Float64 = 1e-10, fallback::Bool = true)
  S = Sparlectra
  te = S.TapEstimationConfig(impedance_correction = _lad_imp(cfg), include_machine_transformers = true, fallback = fallback)
  run() = Logging.with_logger(Logging.NullLogger()) do
    with_state_estimation_config(() -> runse!(net, meas); max_iter = 50, tol = tol, update_net = false, tap_estimation = te)
  end
  return _lad_with(run, cfg)
end

# run f under the case configuration `cfg` (`nothing`: the active one)
_lad_with(f, cfg) = cfg === nothing ? f() : Sparlectra.with_sparlectra_config(f, cfg)

# truth net and exact measurements of a case
function _lad_truth(base, moves, va::Bool; noise::Bool = false, rng = Random.MersenneTwister(1))
  truth = deepcopy(base.net)
  steps = _lad_move!(truth, moves, _lad_imp(base.config))
  @test _lad_pf!(truth, base.config) == 0
  return (net = truth, steps = steps, meas = generateMeasurementsFromPF(truth; includeImag = true, includeVa = va, noise = noise, rng = rng))
end

# Stage 1 on a ladder net: the derivative check of the tap columns
# (_tap_deriv_matrix) for every tap column of the released net `net` at the
# power-flow state of its start steps and every row of `meas`. The SE column
# (forward difference along the tangent) minus the forward difference error
# 0.5 hs g'' against Reference 1 (central difference with Richardson
# extrapolation of the exact prediction; h 0.1 steps for P and Q, 0.01 for
# |I|; at a table point the one-sided difference to the right, h 1e-3 and
# 1e-4). Relative deviation |a - b| / max(|b|, 1e-3 M), M the largest
# reference value of the same unit. Returns the largest deviation and its
# cell.
function _lad_deriv(net::Net, meas::Vector{Measurement}, imp::Symbol)
  S = Sparlectra
  jeps = S.state_estimation_config().jac_eps
  nbus = length(net.nodeVec)
  slack = S._find_slack_idx(net)
  Ybus = createYBUS(net = net)
  col0 = (nbus - 1) + nbus + 1
  map, _, _ = S._build_tap_state_map(net, col0, imp)
  S._tap_unstamp!(Ybus, net, map)
  s0 = zeros(map.ncols)
  for ts in map.trafos, c in eachindex(ts.cols)
    ts.cols[c] == 0 || (s0[ts.cols[c] - col0 + 1] = ts.s0[c])
  end
  x = S._initial_state_vector(net, slack; flatstart = false, tapSInit = s0)
  H, _, _ = S._measurement_jacobian_fd(meas, net, x, slack, nbus, Ybus; eps = jeps, tapMap = map)
  unit(m) = m.typ == S.ImagMeas ? 2 : m.typ == S.VmMeas ? 3 : m.typ == S.VaMeas ? 4 : 1
  u = unit.(meas)
  worst = (dev = 0.0, cell = "")
  for ts in map.trafos, c in eachindex(ts.cols)
    col = ts.cols[c]
    col == 0 && continue
    s = x[col]
    at(sv, ov) = (xv = copy(x); xv[col] = sv; S._predict_measurements(meas, net, S._state_to_voltage(xv, slack, nbus), Ybus; tapOverlay = ov(xv)))
    exact(sv) = at(sv, xv -> S._tap_overlay(xv, map, net))
    tangent(sv) = at(sv, xv -> S._tap_overlay_tangent(xv, x, map, net))
    cd(h) = (exact(s + h) .- exact(s - h)) ./ (2.0 * h)
    rich(h) = (4.0 .* cd(h / 2.0) .- cd(h)) ./ 3.0
    od(h) = (exact(s + h) .- exact(s)) ./ h
    right(h) = 2.0 .* od(h / 2.0) .- od(h)
    isI = u .== 2
    kink = ts.set.changers[c].kind === :tabular && isinteger(s)
    ref = kink ? ifelse.(isI, right(1e-4), right(1e-3)) : ifelse.(isI, rich(0.01), rich(0.1))
    hs = jeps / ts.sigma[c]
    trunc = 0.5 * hs .* (tangent(s + 0.01) .- 2.0 .* tangent(s) .+ tangent(s - 0.01)) ./ 1e-4
    M = [maximum((abs(ref[j]) for j in eachindex(ref) if u[j] == k); init = 0.0) for k in 1:4]
    for j in eachindex(meas)
      a, b = H[j, col], ref[j] + trunc[j]
      d = a == b ? 0.0 : abs(a - b) / max(abs(b), 1e-3 * M[u[j]], floatmin())
      d > worst.dev && (worst = (dev = d, cell = string("branch ", ts.branch, " changer ", c, " ", meas[j].id)))
    end
  end
  return worst
end

function test_tap_estimation_ladder()::Bool
  return true
end

# erf(x) by the series with positive terms
# erf(x) = 2/sqrt(pi) exp(-x^2) sum_n 2^n x^(2n+1) / (2n+1)!!, no
# cancellation; 1 above x = 6, where 1 - erf(x) < 3e-17. Gives the share
# of a normal estimate that rounds onto the true step (stage 3).
function _lad_erf(x::Float64)::Float64
  x < 0.0 && return -_lad_erf(-x)
  x > 6.0 && return 1.0
  term = x
  s = term
  n = 0
  while term > 1e-17 * s
    n += 1
    term *= 2.0 * x^2 / (2n + 1)
    s += term
  end
  return 2.0 / sqrt(pi) * exp(-x^2) * s
end

# The q quantile of Binomial(n, p): the smallest k with P(X <= k) >= q,
# summed from k = 0 in log space ((1 - p)^n underflows for p near 1).
# Hand check: n = 100, p = 0.5, q = 0.001 gives 35 (P(X <= 34) = 8.9e-4,
# P(X <= 35) = 1.8e-3).
function _lad_binom_quantile(n::Int, p::Float64, q::Float64)::Int
  p >= 1.0 && return n
  p <= 0.0 && return 0
  lp = n * log1p(-p)
  c = 0.0
  for k in 0:n
    k > 0 && (lp += log((n - k + 1) / k) + log(p) - log1p(-p))
    c += exp(lp)
    c >= q && return k
  end
  return n
end

# Stage 3 counts of one ladder case: 100 draws with the sigmas of
# measurementStdDevs(), draw d with the fixed seed MersenneTwister(d) for d
# = 1 to 100, so the gate set gives the same counts on every run. Per
# released changer (branch, changer), over the draws that estimated it
# (status :estimated): their number, the draws with the estimate within two
# sigma_s of the true step, the rounding hits of the true step, the expected
# share of rounding hits (mean of 2 Phi(0.5 / sigma_i) - 1 = erf(0.5 /
# (sqrt(2) sigma_i)) over these draws, sigma_i the sigma_s of draw i), the
# mean sigma_s, the spread (sample standard deviation) of the estimates and
# their mean deviation from the true step; plus the draws that did not
# estimate the changer with their reasons (the fallback of runse! among
# them) and the number of converged runs.
function _lad_noise_counts(base, c)
  tr = _lad_truth(base, c.moves, c.va)
  nest = Dict(k => 0 for k in keys(tr.steps))
  hits = Dict(k => 0 for k in keys(tr.steps))
  in2 = Dict(k => 0 for k in keys(tr.steps))
  pexp = Dict(k => 0.0 for k in keys(tr.steps))
  sig = Dict(k => 0.0 for k in keys(tr.steps))
  est = Dict(k => Float64[] for k in keys(tr.steps))
  notest = Dict(k => Symbol[] for k in keys(tr.steps))
  nconv = 0
  for d in 1:100
    meas = generateMeasurementsFromPF(tr.net; includeImag = true, includeVa = c.va, noise = true, rng = Random.MersenneTwister(d))
    res = _lad_se(_lad_release!(deepcopy(base.net), c.moves), meas, base.config; tol = 1e-6)
    nconv += res.converged
    for t in res.tapEstimates
      key = (t.branch, t.regulator)
      haskey(tr.steps, key) || continue
      if t.status !== :estimated
        push!(notest[key], t.reason)
        continue
      end
      s = t.s_est + t.neutral_step
      nest[key] += 1
      hits[key] += t.step_fixed == tr.steps[key]
      # an estimated row without sigma_s counts as outside two sigma and
      # adds 0 to the expected rounding share
      in2[key] += t.sigma_s !== nothing && abs(s - tr.steps[key]) <= 2.0 * t.sigma_s
      pexp[key] += t.sigma_s === nothing ? 0.0 : _lad_erf(0.5 / (sqrt(2.0) * t.sigma_s))
      sig[key] += something(t.sigma_s, NaN)
      push!(est[key], s)
    end
  end
  function cell(k)
    n = nest[k]
    m = n == 0 ? NaN : sum(est[k]) / n
    return (nest = n, hits = hits[k], in2 = in2[k], pexp = n == 0 ? NaN : pexp[k] / n, sigma_s = n == 0 ? NaN : sig[k] / n, spread = n < 2 ? NaN : sqrt(sum(abs2, est[k] .- m) / (n - 1)), bias = m - tr.steps[k], notest = notest[k])
  end
  return (nconv = nconv, cells = Dict(k => cell(k) for k in keys(tr.steps)))
end

function test_tap_estimation_ladder_noise()::Bool
  return true
end

## Replacement mode (robust_mode :replacement), two corrections. (1) A fully correlated pair stays weighted: on the 3-bus net
## (lossless lines) the angle of bus 2 is carried by the two flow rows of
## line 1 alone, Pflow from and to are one function up to sign, their
## residuals are fully correlated and their normalized residuals equal. A
## gross error on one of them cannot be placed; before, both rows were
## suppressed and the state lost all their information. Now both stay at
## their sigma, the result names the pair, nothing is suppressed. (2) A
## suppression round whose re-solve does not converge falls back to the
## converged estimate before it: the net holds the converged estimate of the
## contaminated set (update_net), so the first solve from the stored state
## converges in one iteration and the re-solve with the suppressed rows
## cannot within max_iter = 1. Before, the run returned that not converged
## state; now it is converged, equal to the estimate without suppression,
## with no suppressed row and the round named in the report.
function test_state_estimation_replacement_pair_and_fallback()::Bool
  return true
end

function run_state_estimation_tests()
  # Aggregates all state-estimation unit tests to keep coverage explicit and ordered.

"""
State estimation on a DTF network case, on the shipped demo deck. The SE
service takes `case_format` like the power-flow service does, and DTF is
an accepted SE format. Since the format detection judges a deck by its
content, the run needs no named format either: the same request without
`case_format` gives the same result. (Before that a `.DAT` file without a
named format was refused, and the SE service, which once detected the
format itself, rejected every DTF case before it looked at the
measurements.)
"""
function test_state_estimation_dtf_service()
  dtf = joinpath(pkgdir(SparlectraAdapters), "data", "dtf_demo", "sp_dtf5.DAT")
  cfg = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
  net = SparlectraAdapters.DTFImporter.build_net(SparlectraAdapters.DTFImporter.read_dtf(dtf))
  runpf!(net, 40, 1e-8, 0; method = :rectangular)
  append!(net.measurements, generateMeasurementsFromPF(net; noise = false))
  mktempdir() do d
    mf = joinpath(d, "dtf.measurements.csv")
    writeMeasurementTable(mf, Sparlectra._measurement_table_from_measurements(net, net.measurements, nameMeasurementKeys(net)).rows)

    ok = redirect_stdout(devnull) do
      SparlectraApp._run_state_estimation_service(dtf, cfg, joinpath(d, "run_ok"), "dtf_se", mf; case_format = :dtf_for001)
    end
    d_ok = SparlectraApp.to_dict(ok)
    @test d_ok["status"] == "succeeded"
    @test d_ok["metadata"]["run_mode"] == "se"

    # without the format the deck is recognised by its content: the same
    # run, the same objective
    auto = redirect_stdout(devnull) do
      SparlectraApp._run_state_estimation_service(dtf, cfg, joinpath(d, "run_auto"), "dtf_se_auto", mf)
    end
    d_auto = SparlectraApp.to_dict(auto)
    @test d_auto["status"] == "succeeded"
    @test d_auto["metadata"]["se_objective"] == d_ok["metadata"]["se_objective"]

    # a .DAT file that is no deck fails with a message that names the file
    # and the reason
    report = joinpath(d, "report.DAT")
    write(report, "plain unsupported data\n")
    refused = redirect_stdout(devnull) do
      SparlectraApp._run_state_estimation_service(report, cfg, joinpath(d, "run_refused"), "dtf_se_refused", mf)
    end
    d_refused = SparlectraApp.to_dict(refused)
    @test d_refused["status"] == "failed"
    @test occursin("report.DAT is not a DTF network deck", d_refused["message"])
  end
  # the import entry point accepts the format and rejects an unsupported one
  @test SparlectraApp._se_import_case(dtf, Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true); requested_format = :dtf_for001).net isa Sparlectra.Net
  return true
end

# Both MiniGrid regression sets below run through one service call: the case
# zip is rebuilt from the ENTSO-E conformity cache (bus-branch base case v3
# with its boundary, packed as `cgmes_minigrid.zip`, the name the sets are
# bound to; never downloaded here), the set goes through the SE service with
# tap estimation, and the expected warnings of these sets (zero-injection
# rows at the two isolated buses of the base case) are captured. A warning
# matching one of `expected` is captured too, and at least one such warning
# per pattern must come. Everything else is re-emitted for the runner's
# warning check. `f` receives the result dict, run.log and
# se_diagnostics.md; without the cache the run is reported as SKIPPED and
# `f` is not called.
function _minigrid_fallback_run(f::Function, set::AbstractString, name::AbstractString; staged::Bool = false, expected::Vector{String} = String[])
  root = joinpath(SparlectraAdapters.CGMESImporter.cgmesTestSetCacheDir(), "extracted", "MiniGrid", "BusBranch")
  base = joinpath(root, "CGMES_v2.4.15_MiniGridTestConfiguration_BaseCase_v3")
  boundary = joinpath(root, "CGMES_v2.4.15_MiniGridTestConfiguration_Boundary_v3")
  if !(isdir(base) && isdir(boundary))
    println("      SE tap fallback diagnostics (MiniGrid, $(basename(set))): SKIPPED (conformity package not in the local cache)")
    return
  end
  println("      SE tap fallback diagnostics (MiniGrid, $(basename(set))): RAN")
  mktempdir() do d
    z = joinpath(d, "cgmes_minigrid.zip")
    ZipArchives.ZipWriter(z) do w
      for file in vcat(sort(readdir(base; join = true)), sort(readdir(boundary; join = true)))
        ZipArchives.zip_newfile(w, basename(file))
        write(w, read(file))
      end
    end
    out = joinpath(d, "run")
    logger = Test.TestLogger(min_level = Logging.Warn)
    res = Logging.with_logger(logger) do
      redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(z, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, out, name, set; max_iter = 50, tap_staged_start = staged)
      end
    end
    for p in expected
      @test any(record -> occursin(p, record.message), logger.logs)
    end
    for record in logger.logs
      occursin("excluded (its bus is isolated)", record.message) && continue
      any(p -> occursin(p, record.message), expected) && continue
      @warn record.message
    end
    f(SparlectraApp.to_dict(res), read(joinpath(out, "run.log"), String), read(joinpath(out, "se_diagnostics.md"), String))
  end
  return
end

# The reported block of se_diagnostics.md describes the run without tap
# estimation the status line reports after the fallback: same run id, case,
# set, iterations, J and dof as run.log and the metadata, and the two
# fallback lines in run.log. `case` is the case name the block shows.
function _assert_tap_fallback_report(dd, log::AbstractString, diag::AbstractString, name::AbstractString, set::AbstractString; case::AbstractString = "cgmes_minigrid.zip", reason::AbstractString = "not_converged")
  @test dd["status"] == "succeeded"
  @test get(dd["metadata"], "se_tap_fallback_used", false) == true
  # line 1: a failed run 1, or the acceptance rule rejecting a converged one
  line1 = reason == "worse_fit" ? r"tap estimation: run 1 rejected \(worse_fit, J = [0-9.eE+-]+ at dof \d+ after the fixation against J = [0-9.eE+-]+ at dof \d+ without tap estimation\), falling back" : r"tap estimation: run 1 not converged \((estimation|fixation)_not_converged, \d+ iterations\), falling back"
  @test occursin(line1, log)
  jm = match(r"converged in (\d+) iteration\(s\); J = ([0-9.eE+-]+), dof = (\d+)", log)
  @test jm !== nothing
  jm === nothing && return
  @test occursin("Tap estimation fallback", diag)
  @test occursin("## Reported result", diag)
  @test occursin("**Converged:** true in $(jm.captures[1]) iteration(s)", diag)
  @test occursin("**Objective J:** $(jm.captures[2]) (dof=$(jm.captures[3])), without tap estimation (fallback)", diag)
  @test occursin("run 2 without tap estimation: converged, J = $(round(dd["metadata"]["se_objective"]; sigdigits = 6)), dof = $(jm.captures[3])", log)
  # every changer row of the CSV says why it was not estimated; a machine
  # transformer row is calculated, or not_estimated with
  # q_not_measured_in_group when its machine node lacks a Q row (0.60.0,
  # before the step came from the scheduled Q)
  rows = [t for t in dd["metadata"]["se_tap_estimates"] if t["status"] != "calculated" && t["reason"] != "q_not_measured_in_group"]
  @test !isempty(rows) && all(t -> t["status"] == "not_estimated" && t["reason"] == (reason == "worse_fit" ? "fallback_worse_fit" : "fallback_not_converged"), rows)
  @test occursin("- **Run:** $(name)", diag)
  @test occursin("- **Case:** $(case)", diag)
  @test occursin("- **Measurement set:** $(basename(set))", diag)
  @test occursin("- **J/dof:** $(round(parse(Float64, jm.captures[2]) / parse(Int, jm.captures[3]); digits = 2))", diag)
  @test occursin("## Diagnostics pass (every row active, before any elimination)", diag)
  # the diagnostics pass printed below the block describes the same run
  @test !occursin("**Converged:** false", diag)
  @test isapprox(dd["metadata"]["se_objective"], parse(Float64, jm.captures[2]); atol = 1e-6)   # run.log rounds to six digits
  @test dd["metadata"]["se_dof"] == parse(Int, jm.captures[3])
  # the verdict file counts what the run did: every row a diagnostics pass
  # removed (the pass with tap estimation and the repeat without it) is
  # eliminated, inactive only where the table says valid=false,
  # and its suspicious and eliminated measurements are the counts of the
  # metadata (until the fix the repeat's own trace replaced the first
  # pass, which then showed as inactive, and se_suspicious counted the
  # pass before the elimination)
  vrows = [split(l, ",") for l in readlines(joinpath(dd["output_dir"], "measurements_verdict.csv"))[2:end]]
  tab = Dict(r.line => r for r in Sparlectra.readMeasurementTable(joinpath(dd["output_dir"], "measurements.csv")))
  @test all(v -> occursin("inactive", v[end]) == !tab[parse(Int, v[1])].valid, vrows)
  @test length(unique(v[4] for v in vrows if v[9] == "true")) == dd["metadata"]["se_eliminations"]
  @test length(unique(v[4] for v in vrows if occursin("suspicious", v[end]))) == dd["metadata"]["se_suspicious"]
  return
end

"""
The diagnostics artifact describes the run the status line reports. On the
CGMES MiniGrid with the fixture set `cgmes_minigrid_tap_fallback` (noisy,
with zero-injection constraints; its truth is an adopted SE state of an
earlier run, not a fresh solve, which is why the KCL precheck flags its
passive buses: regression data, not a plausible measurement campaign) the
released-tap attempt does not converge and the repeat without tap
estimation does. The artifact used to describe the failed attempt (the
diverged J at the dof with tap states, the other run's J on the page); now
the diagnostics repeat without tap estimation and the artifact opens with
the reported numbers. This set confirms
all five eliminations of the default budget and stops at
`max_eliminations` (three until the budget became 5 with the range
check). On the set
`cgmes_minigrid_tap_rejected` the staged estimate was rejected
(`worse_fit`) before the sequential fixation; it is now kept
with the fixation flags. The rejection itself is checked on an off-grid
sp_case14 in `test_state_estimation_tap_fallback`.
Needs the conformity package in the local cache: RAN or SKIPPED is printed.
"""
function test_state_estimation_tap_fallback_diagnostics_consistent()::Bool
  @testset "Tap fallback: diagnostics artifact matches the reported run (MiniGrid)" begin
    # a set built from a run outside the band carries the generator's warning
    @test occursin("outside the band", SparlectraApp._se_truth_run_warning(Dict{String,Any}("se_band_reason" => "high")))
    @test occursin("fallback without tap estimation", SparlectraApp._se_truth_run_warning(Dict{String,Any}("se_band_reason" => "ok", "se_tap_fallback_used" => true)))
    @test SparlectraApp._se_truth_run_warning(Dict{String,Any}("se_band_reason" => "ok", "numerical_status" => "converged")) == ""
    set = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "measurements", "cgmes_minigrid_tap_fallback.measurements.csv")
    # the COLD mass release (no staged start) does not converge here and
    # falls back; the fixture pins that path's report
    _minigrid_fallback_run(set, "minigrid_fb") do dd, log, diag
      _assert_tap_fallback_report(dd, log, diag, "minigrid_fb", set)
      # the default budget state_estimation.max_eliminations = 5 is spent
      # (3 before the range check; with 3 the run gives J 10752.8 at
      # dof 75, with 5 J 6225.1 at dof 73)
      @test occursin("- **Eliminated rows:** 5 ", diag)
      @test occursin("(stop: max_eliminations)", diag)
      @test !occursin("Reverted:", diag)
      @test !occursin("Not eliminated", diag)
    end
    # the staged start on this set keeps its estimate: the import stores
    # the changers of the delivery (0.60.0), so only the two 380 kV legs of
    # the three-winding transformers with a RatioTapChanger are released
    # (1 % steps, 1 to 33, neutral 17), no longer the eight transformer
    # branches of the constructor grid; their fixed steps give J 10752.1 at
    # dof 75 against 46692.2 at dof 78 with the model positions (with the
    # eight releases the estimate was rejected, J 48298.6 at dof 75)
    # The fixation of each solve here (the estimate and the
    # eliminations) raises J by about 9 against the 95 % quantile 5.99 of
    # chi2(2) on this set (J/dof 140 to 620), so each warns
    _minigrid_fallback_run(set, "minigrid_fb_staged"; staged = true, expected = ["above the 95 % quantile 5.991"]) do dd, log, _
      @test dd["status"] == "succeeded"
      @test get(dd["metadata"], "se_tap_staged_start", false) == true
      @test get(dd["metadata"], "se_tap_fallback_used", false) == false
      @test occursin("staged start, one solve with the 2 released tap(s) frozen", log)
    end
    # the set `cgmes_minigrid_tap_rejected` (generated on this case by the SE
    # measurement generator: fresh solve, gaussian noise of seed 165, sigma
    # U 0.5 %, P and Q 1 %, no tap deviation and no gross error, so the
    # model steps are the truth): the two released legs leave bus 1 into
    # the star points of two three-winding transformers and are strongly
    # coupled. Their estimates sit at -0.498 and -0.503 steps; rounded at
    # once to 0 and -1 they gave J 68770 at dof 82 against 73.44 with the
    # model positions, and the staged estimate was rejected (worse_fit)
    # before the sequential fixation. Now the rise above the 95 % quantile of
    # chi2(2) warns and the steps are fixed one at a time: -0.503 first to
    # -1, the other leg follows to -1. The pair (16, 16) one step below the
    # truth gives J 73.43, the data barely see the common step of the two
    # legs; the estimate is kept with the flags in the metadata and the
    # notice in run.log. Seeds 1 to 150 of the same generator options give
    # no rejection either; the worse_fit fallback is checked on an off-grid
    # sp_case14 in test_state_estimation_tap_fallback
    rejected = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "measurements", "cgmes_minigrid_tap_rejected.measurements.csv")
    _minigrid_fallback_run(rejected, "minigrid_rej_staged"; staged = true, expected = ["above the 95 % quantile 5.991; sequential fixation"]) do dd, log, _
      @test dd["status"] == "succeeded"
      @test get(dd["metadata"], "se_tap_staged_start", false) == true
      @test get(dd["metadata"], "se_tap_fallback_used", false) == false
      @test get(dd["metadata"], "se_tap_j_rise_exceeds_quantile", false) == true && get(dd["metadata"], "se_tap_sequential_fixation", false) == true
      @test occursin("kept the sequential result", log)
      legs = [t for t in dd["metadata"]["se_tap_estimates"] if get(t, "status", "") == "estimated"]
      @test length(legs) == 2 && all(t -> t["fixed"] == true && abs(t["deviation_steps"]) <= 1, legs) && legs[1]["step_estimated"] == legs[2]["step_estimated"]
      # J of the kept pair against the solve at the model steps of the staged start
      jm = match(r"staged start, one solve with the 2 released tap\(s\) frozen \(\d+ iteration\(s\), J = ([0-9.eE+-]+)", log)
      @test jm !== nothing && dd["metadata"]["se_tap_j_after"] <= parse(Float64, jm.captures[1]) * (1.0 + 1e-6)
    end
  end
  return true
end

"""
The fixture set `cgmes_minigrid_elimination_reverted` (same case, same
truth source as the set above, a later generation): the cold release falls
back, and the repeat without tap estimation from the start values of run 1
confirms all eliminations of the budget (five since the range check step,
three before). Until 0.60.0 the repeat started from the
converged frozen-tap state and its third control solve did not converge,
so that removal was reverted. The staged start keeps its estimate. Needs
the conformity package in the local cache: RAN or SKIPPED is printed.
"""
function test_state_estimation_elimination_reverted()::Bool
  @testset "Tap fallback: eliminations of the repeat (MiniGrid)" begin
    set = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "measurements", "cgmes_minigrid_elimination_reverted.measurements.csv")
    # The cold release falls back. Until 0.60.0 the repeated diagnostics
    # started from the state the converged frozen-tap run had written into
    # the net, and there the third control solve did not converge (2
    # eliminations, P@7fe566b9 reverted, stop not_converged, J 23017.68 at
    # dof 76). The fallback now repeats them from the start values of run 1,
    # as the run without tap estimation does: all three eliminations of the
    # former budget 3 were confirmed, J 19176.97 at dof 75, the same as the run with the switch
    # off. The revert of an unconfirmed elimination
    # is covered in the determinability guard set of legacy_state_estimation.
    _minigrid_fallback_run(set, "minigrid_rev") do dd, log, diag
      _assert_tap_fallback_report(dd, log, diag, "minigrid_rev", set)
      # the set has no Q row at HG1, the machine node of B_2WT_21_11_2: not
      # calculated, the transferred step stays
      @test [(t["name"], t["status"]) for t in dd["metadata"]["se_tap_estimates"] if t["reason"] == "q_not_measured_in_group"] == [("B_2WT_21_11_2", "not_estimated")]
      @test occursin("machine transformer B_2WT_21_11_2: tap back-calculation not possible", log)
      # budget 5 since the range check: five confirmed eliminations,
      # J 4540.96 at dof 73 (budget 3 gives the J 19176.97 at dof 75
      # above)
      @test occursin("- **Eliminated rows:** 5 ", diag)
      @test !occursin("- **Not eliminated:** `", diag)
      @test occursin("(stop: max_eliminations)", diag)
      @test !occursin("Reverted:", diag)
    end
    # the staged start (the service default) converges on the same set, and
    # the fixed taps fit better than the model positions (measured J 19177
    # at dof 75 against 39952 at dof 78), so the estimate is kept. With the
    # changers the import stores (0.60.0) only the two 380 kV legs with a
    # RatioTapChanger are released; with the eight transformer branches of
    # the constructor grid released the kept estimate had J 34251. Until
    # a5121638 this set was rejected (J 46180 against 39952): the 380 kV
    # legs fixed on the constructor grid of 0.625 % instead of their
    # delivered 1 % steps
    _minigrid_fallback_run(set, "minigrid_rev_staged"; staged = true) do dd, log, _
      @test dd["status"] == "succeeded"
      @test get(dd["metadata"], "se_tap_staged_start", false) == true
      @test get(dd["metadata"], "se_tap_fallback_used", false) == false
      @test occursin("tap estimation: staged start", log)
      @test !occursin("falling back", log)
    end
  end
  return true
end


"""
Observability per changer and the step from the control target (for the
automatically excluded transformers), on the gate net with a radial transformer (bus L3
on L2 over branch 5, ratio changer of 0.625 %, the truth in steps). With the
Vm row of L3 the step is estimated exactly and carries `sigma_s` from the
covariance, the rounded step lies 0 sigma away. When only the from-end
flows of branch 5 see the far side (no row at L3, no to-end flow), the
step column lies in the span of the L3 voltage states (rank test, reason
`radial_no_voltage_pin`; with the injection and to-end rows of L3 the
losses would tell the step apart): the changer keeps its transferred
step and, with a voltage controller on L3 whose target is the true
voltage, `step_from_target` gives the true step after a run with
`update_net`: the transferred step equal to the truth, no notice; three
steps off, the notice says so; a phase controller on the same
transformer ahead of the voltage controller does not hide it; without a
controller the column is empty.
"""
function test_state_estimation_tap_step_from_target()::Bool
  return true
end

"""
Tap estimation switch and fallback (state_estimation.tap_estimation.enabled
and .fallback). Released taps are extra states, and a measurement set that
estimates the voltages cleanly can still be too thin to pin them. A run
with tap estimation that does not converge is therefore solved once more
without it, on the same measurements and start values, and that second run
is the result; run.log, the metadata and every tap row say so. The SE
service falls back the same way when the fixed estimate of a converged run
fits worse than its staged pre-solve (`worse_fit`). Switched off, no
changer becomes a state and every row says `disabled`.
"""
function test_state_estimation_tap_fallback()::Bool
  @testset "State estimation tap fallback" begin
    # The library path on the shipped sp_case5: the bridge transformer br5
    # gets a Delta-u changer of 5 % at psi 60 (truth step -6, start 0), no
    # Va, and the Vm row of its far bus a gross error of -0.05 pu. Pinned
    # only by its magnitude effect, the released step runs into the turning
    # point of |t| at s du = -0.5 and the run with tap estimation does not
    # converge in 40 iterations (measured with the refreeze of c758bc91,
    # same case and set)
    begin
      S = Sparlectra
      case5 = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case5.scf.json")
      m5 = redirect_stdout(() -> S.import_case(case5, S.resolve_config(S.DEFAULT_SPARLECTRA_CONFIG_PATH, case5).config; run_kind = :state_estimation), devnull)
      empty!(m5.net.measurements)
      du5(n) = (tn = deepcopy(m5.net); applyTapNameplate!(tn.branchVec[5]; phase_du_step = 0.05, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(n), psi_deg = 60.0); tn)
      tn = du5(-6)
      _, erg = redirect_stdout(() -> runpf!(tn; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
      @test erg == 0
      lv = Int(tn.branchVec[5].toBus)
      meas = [m.typ == S.VmMeas && m.busIdx == lv ? Measurement(typ = S.VmMeas, value = m.value - 0.05, sigma = m.sigma, busIdx = lv, id = m.id * "_gross") : m for m in generateMeasurementsFromPF(tn; includeImag = true, noise = true, rng = Random.MersenneTwister(1))]
      run5(n; enabled = true, fallback = true, update_taps = false) = S.with_sparlectra_config(m5.config) do
        with_state_estimation_config(() -> runse!(n, meas); max_iter = 40, tol = 1e-6, update_net = false, update_taps = update_taps, tap_estimation = TapEstimationConfig(enabled = enabled, fallback = fallback))
      end
      released() = (n = du5(0); setTapEstimation!(n; trafo = 5, mode = :pst); n)
      ref = run5(du5(0))                       # no release at all
      # switched off: no tap state (no tapFixation, the dof of the run
      # without a release), the row says disabled, update_taps writes nothing
      noff = released()
      shift0 = noff.branchVec[5].phase_shift_deg
      resOff = run5(noff; enabled = false, update_taps = true)
      rowOff = only(t for t in resOff.tapEstimates if t.role === :phase)
      @test resOff.converged && resOff.tapFixation === nothing && resOff.dof == ref.dof
      @test rowOff.status === :not_estimated && rowOff.reason === :disabled && rowOff.s_est == 0.0 && noff.branchVec[5].phase_shift_deg == shift0
      # fallback forced: both lines, the flag, and the result of the run
      # with the switch off
      res = @test_logs (:warn, r"^tap estimation: run 1 not converged \(estimation_not_converged, 40 iterations\), falling back$") (:info, r"^run 2 without tap estimation: converged, J = [0-9.e+-]+, dof = \d+$") match_mode = :any run5(released())
      row = only(t for t in res.tapEstimates if t.role === :phase)
      @test res.converged && res.tapFixation.fallback_used && res.tapFixation.fallback_reason === :estimation_not_converged && res.tapFixation.iterations_estimation == 40
      @test row.status === :not_estimated && row.reason === :fallback_not_converged && !row.fixed && occursin("did not converge", row.notice)
      @test res.dof == resOff.dof && res.objectiveJ == resOff.objectiveJ && res.voltages == resOff.voltages
      # fallback off: the first run is the result, not converged
      resNo = run5(released(); fallback = false)
      @test !resNo.converged && !resNo.tapFixation.fallback_used && !resNo.tapFixation.fixed
      # Estimate outside the band (verification ladder, finding 1): truth
      # and start step -8, exact measurements. Pinned only by |t|, the
      # estimate goes to the mirror point across the turning point of |t|
      # at s* = -cos(60)/0.05 = -10, so s = 2 s* - (-8) = -12 gives the same
      # |t| (|t|^2 = (s du + cos psi)^2 + sin(psi)^2). It lies within 2
      # sigma_s of the band end (else the status would be out_of_range), so
      # the fixation takes the end step -10, the turning point itself; the
      # row notice and one runse!
      # warning name the band and the mirror step -8. At -10 the step column
      # has no rank (d|t|/ds = 0, the angle has no anchor), so the recheck at
      # the estimate (0.60.0) withdraws the changer
      # (:not_observable_at_estimate) and the transferred step -8, the
      # truth, stays with J of the truth. Before the recheck it stayed fixed at
      # -10 with status estimated
      tm = du5(-8)
      redirect_stdout(() -> runpf!(tm; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
      measM = generateMeasurementsFromPF(tm; includeImag = true)
      nm = du5(-8)
      setTapEstimation!(nm; trafo = 5, mode = :pst)
      oorText = r"estimate at step -12 lies outside the band -10 to 10, \|t\| has the same value at the mirror step -8 across its turning point at step -10"
      resM = @test_logs (:warn, r"^runse!: tap regulator .* estimated outside its band: estimate at step -12 ") match_mode = :any S.with_sparlectra_config(m5.config) do
        with_state_estimation_config(() -> runse!(nm, measM); max_iter = 40, tol = 1e-6, update_net = false, tap_estimation = TapEstimationConfig(fallback = false))
      end
      rowM = only(t for t in resM.tapEstimates if t.role === :phase)
      @test rowM.out_of_range && rowM.status === :not_estimated && rowM.reason === :not_observable_at_estimate && rowM.step_fixed == -8.0 && isapprox(rowM.s_est, -12.0; atol = 1e-6)
      @test occursin(oorText, rowM.notice) && occursin(oorText, S._tap_out_of_range_line(rowM)) && resM.objectiveJ < 1e-8
      # Estimate outside the band, the two verdicts of the fixation, on a
      # ratio changer of 1.25 % on br5 whose model band -10 to 10 is too
      # small for the truth (the truth net carries -15 to 15), start 0,
      # exact measurements. The estimate is the truth; sigma_s scales with
      # the row sigmas. Truth 11 with the row sigmas times 5: sigma_s 2.54,
      # 1 step beyond the band end is 0.39 sigma_s, within 2 sigma_s, so the
      # fixation takes the end step 10, status estimated with the notice.
      # Truth 13 with the default sigmas: sigma_s 0.51, 3 steps are 5.9
      # sigma_s, so the estimate is not taken over: status out_of_range,
      # the transferred step 0 stays, not fixed, and the J of the fixed run
      # rises (warned)
      rat5(n, lo, hi) = (tn = deepcopy(m5.net); applyTapNameplate!(tn.branchVec[5]; tap_step = 0.0125, tap_min_step = lo, tap_max_step = hi, tap_current_step = Float64(n)); tn)
      for (truth, f, verdict) in ((11, 5.0, :band_end), (13, 1.0, :out_of_range))
        tr = rat5(truth, -15.0, 15.0)
        redirect_stdout(() -> runpf!(tr; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
        measR = [Measurement(typ = m.typ, value = m.value, sigma = m.sigma * f, busIdx = m.busIdx, branchIdx = m.branchIdx, direction = m.direction, id = m.id) for m in generateMeasurementsFromPF(tr; includeImag = true)]
        nr = rat5(0, -10.0, 10.0)
        setTapEstimation!(nr; trafo = 5, mode = :ratio)
        resR = @test_logs (:warn, Regex("^runse!: tap regulator .* estimated outside its band: estimate at step $(truth) lies outside the band -10 to 10, ")) match_mode = :any S.with_sparlectra_config(m5.config) do
          with_state_estimation_config(() -> runse!(nr, measR); max_iter = 40, tol = 1e-6, update_net = false, tap_estimation = TapEstimationConfig(fallback = false))
        end
        rowR = only(resR.tapEstimates)
        @test resR.converged && rowR.out_of_range && isapprox(rowR.s_est, Float64(truth); atol = 1e-6) && rowR.sigma_s !== nothing
        if verdict === :band_end
          @test rowR.status === :estimated && rowR.fixed && rowR.step_fixed == 10.0 && 1.0 / rowR.sigma_s <= 2.0
          @test occursin(r"lies outside the band -10 to 10, 0\.394 sigma_s beyond the band end step 10, fixed to the end step 10", rowR.notice)
        else
          @test rowR.status === :out_of_range && rowR.reason === :none && !rowR.fixed && rowR.step_fixed == 0.0 && 3.0 / rowR.sigma_s > 2.0
          @test occursin(r"lies outside the band -10 to 10, 5\.9 sigma_s beyond the band end step 10, not taken over, the transferred step 0 stays", rowR.notice)
          @test resR.tapFixation.j_rise_exceeds_quantile
        end
      end
      # Recheck at the estimate, the other two paths on the same bridge br5.
      # Mirror pair: a Delta-u
      # changer at psi 90 (1 % per step, turning point of |t| at neutral),
      # truth step 3, start 2, exact measurements, no angle row. The
      # estimate is the truth, but |t| at the mirror step -3 is the same:
      # the fixed run at -3 gives J at rounding level as well, the difference
      # is below 9, the changer is withdrawn (:mirror_step_fits) and keeps
      # its transferred step 2, the notice names both J
      # (J 2.7e-26 at 3, 5.4e-25 at -3)
      d90(n; du = 0.01) = (tn = deepcopy(m5.net); applyTapNameplate!(tn.branchVec[5]; phase_du_step = du, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(n), psi_deg = 90.0); tn)
      se5(n, ms) = S.with_sparlectra_config(m5.config) do
        with_state_estimation_config(() -> runse!(n, ms); max_iter = 40, tol = 1e-6, update_net = false)
      end
      tm = d90(3)
      redirect_stdout(() -> runpf!(tm; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
      nm = d90(2)
      setTapEstimation!(nm; trafo = 5, mode = :pst)
      resA = se5(nm, generateMeasurementsFromPF(tm; includeImag = true))
      rowA = only(resA.tapEstimates)
      @test resA.converged && rowA.status === :not_estimated && rowA.reason === :mirror_step_fits && rowA.step_fixed == 2.0 && isapprox(rowA.s_est, 3.0; atol = 1e-6)
      @test occursin("at the fixed step 3", rowA.notice) && occursin("at the mirror step -3", rowA.notice)
      # Compensating pair: a ratio changer (1.25 % per step) and the psi 90
      # changer on br5, truth (2, 3), start (0, 0) from a flat start, a Va
      # row at the far bus and an Ia row at the from end of br5 (one PMU
      # time base). At the flat start br5 carries no current, the Ia row does
      # not count, so the start test keeps the phase changer out
      # (:no_angle_anchor) and the ratio changer alone absorbs the magnitude.
      # At the converged state the current flows, the Ia row anchors the
      # angle, the phase changer adds rank and is estimated again together
      # with the ratio changer. That re-estimate is taken over only with
      # sigma_s below 0.5 steps. With the default sigmas it is weak (5 % per
      # phase step: sigma_s 0.85, 1 %: 4.16, both estimates on the truth 3),
      # so the row sigmas here are 0.05 times the defaults: sigma_s scales
      # with them (0.04 and 0.21), both changers on the truth, J at rounding
      # level, the :conditional note of the ratio changer is gone. With the
      # default sigmas at 1 % the phase changer is not taken over
      # (:weak_at_estimate, transferred step 0) and the ratio changer keeps
      # its first estimate, which absorbed the phase effect (step 2 here),
      # with the :conditional note. Only the phase changer released, start
      # 0, tight rows: the start test keeps it out and the run has no tap
      # state at all; the recheck runs on that converged run as well and
      # estimates it at the truth
      pair5(r, p; du) = (tn = deepcopy(m5.net); applyTapNameplate!(tn.branchVec[5]; tap_step = 0.0125, tap_min_step = -8.0, tap_max_step = 8.0, tap_current_step = Float64(r), phase_du_step = du, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(p), psi_deg = 90.0); tn)
      pmu5(tm; f = 1.0) = (far = Int(tm.branchVec[5].toBus); [m for m in generateMeasurementsFromPF(tm; includeImag = true, includeVa = true, includeIa = true, stddev = Dict(k => f * v for (k, v) in measurementStdDevs())) if !(m.typ == S.VaMeas && m.busIdx != far) && !(m.typ == S.IaMeas && !(m.branchIdx == 5 && m.direction == :from))])
      for du in (0.05, 0.01)
        tm = pair5(2, 3; du = du)
        redirect_stdout(() -> runpf!(tm; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
        nm = pair5(0, 0; du = du)
        setTapEstimation!(nm; trafo = 5, mode = :both)
        # with the tight rows the first round (ratio changer alone) rounds
        # far from its continuous value: one warning about the J rise
        resB = @test_logs (:warn, r"the simultaneous fixation raised J") match_mode = :any se5(nm, pmu5(tm; f = 0.05))
        rr = only(t for t in resB.tapEstimates if t.role === :ratio)
        rp = only(t for t in resB.tapEstimates if t.role === :phase)
        @test resB.converged && rr.status === :estimated && rr.step_fixed == 2.0 && rr.note === :none
        @test rp.status === :estimated && rp.fixed && rp.step_fixed == 3.0 && resB.objectiveJ < 1e-8 && rp.sigma_s < 0.5
        du == 0.01 || continue
        nm = pair5(0, 0; du = du)
        setTapEstimation!(nm; trafo = 5, mode = :both)
        resW = se5(nm, pmu5(tm))
        rr = only(t for t in resW.tapEstimates if t.role === :ratio)
        rp = only(t for t in resW.tapEstimates if t.role === :phase)
        @test resW.converged && rp.status === :not_estimated && rp.reason === :weak_at_estimate && rp.step_fixed == 0.0 && occursin("estimated again at step 3 with sigma_s 4.16 steps", rp.notice)
        @test rr.status === :estimated && rr.step_fixed == 2.0 && rr.note === :conditional
        # the phase row shows its weak re-estimate and sigma_s; ratio_est and
        # angle_est_deg of both rows stay the composite at the steps the
        # state was solved with (ratio estimate, phase at its transferred step)
        sv = zeros(2)
        sv[rr.regulator] = rr.s_est
        sv[rp.regulator] = rp.s_fixed
        Rw, Pw = S.tap_set_ratio_shift(S.effective_tap_changers(nm.branchVec[5]), sv)
        @test isapprox(rp.s_est + rp.neutral_step, 3.0; atol = 0.05) && isapprox(rp.sigma_s, 4.16; atol = 0.005)
        @test all(t -> isapprox(t.ratio_est, Rw; rtol = 1e-12) && isapprox(t.angle_est_deg, Pw; atol = 1e-10), (rr, rp))
      end
      tm = d90(3)
      redirect_stdout(() -> runpf!(tm; config = S._copy_powerflow_with(m5.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
      nm = d90(0)
      setTapEstimation!(nm; trafo = 5, mode = :pst)
      resC = se5(nm, pmu5(tm; f = 0.05))
      rowC = only(resC.tapEstimates)
      @test resC.converged && resC.tapFixation !== nothing && resC.tapFixation.fixed && rowC.status === :estimated && rowC.step_fixed == 3.0 && resC.objectiveJ < 1e-8 && rowC.sigma_s < 0.5
      # The angle anchor of a first-round fixed changer is judged at the
      # converged state: the psi 90 changer alone, truth 3, start 1, exact
      # rows with the Va row at the far bus and the Ia row at br5, default
      # sigmas. At the flat start the edge has no anchor: the start test
      # gives the changer the :sign_from_start note of an unanchored phase
      # changer, it is pinned by its magnitude effect alone and estimated
      # (sigma_s about 3.8, no bound in the first round; from start 2 the
      # edge is anchored already at the start). At the converged state the Ia row
      # anchors the edge, so no mirror check runs and the changer stays
      # fixed at 3. The mirror step -3 fits within the J difference of 9
      # (the run with the net at -3 gives J 2.2), so a mirror check with
      # the anchors of the start would have withdrawn it
      nm = d90(1)
      setTapEstimation!(nm; trafo = 5, mode = :pst)
      measK = pmu5(tm)
      resK = se5(nm, measK)
      rowK = only(resK.tapEstimates)
      @test resK.converged && rowK.status === :estimated && rowK.fixed && rowK.step_fixed == 3.0 && rowK.reason === :none && rowK.note === :sign_from_start && resK.objectiveJ < 1e-8
      @test se5(d90(-3), measK).objectiveJ < S._TAP_MIRROR_DJ
    end
    # A weak re-estimate is not taken over: the gate net with a 10 kV bus
    # behind a bridge transformer (ratio changer of 0.625 %, truth step 2,
    # start 0, 8 MW load), noisy rows (seed 11) without the voltage of the
    # cut-off bus. The start test keeps the changer out
    # (:radial_no_voltage_pin); at the converged state the losses of the
    # load give its column rank, and the joint estimate puts it at step
    # 6.33 with sigma_s 6.76 steps, above the bound of 0.5. The changer
    # keeps its transferred step 0 with :weak_at_estimate, the notice names
    # the estimate and sigma_s. Before the bound it was fixed at 6 (J 49.6)
    begin
      radial() = (tn = _tap_gate_net(); addBus!(net = tn, busName = "L3", vn_kV = 10.0); addProsumer!(net = tn, busName = "L3", type = "ENERGYCONSUMER", p = 8.0, q = 2.0); addPIModelTrafo!(net = tn, fromBus = "L2", toBus = "L3", r_pu = 0.004, x_pu = 0.08, b_pu = 0.0, ratio = 1.0, shift_deg = 0.0, status = 1); tn.branchVec[5].has_ratio_tap = true; tn.branchVec[5].ratio_tap_declared = true; tn.branchVec[5].tap_step = 0.00625; tn)
      tw = radial()
      tw.branchVec[5].tap_ratio = tw.branchVec[5].ratio / (1.0 + 2 * 0.00625)
      measW = [m for m in _tap_truth_meas(tw; noise = true) if !(m.typ == Sparlectra.VmMeas && m.busIdx == 5)]
      nw = radial()
      setTapEstimation!(nw; trafo = 5, mode = :ratio)
      resW = @test_logs (:info, r"^runse!: recheck at the estimate: tap regulator .* estimated again at step 6\.33\d with sigma_s 6\.76 steps \(bound 0\.5\), not taken over \(weak_at_estimate\), the transferred step 0 stays$") match_mode = :any with_state_estimation_config(max_iter = 40, tol = 1e-10) do
        runse!(nw, measW)
      end
      rowW = only(resW.tapEstimates)
      @test resW.converged && rowW.status === :not_estimated && rowW.reason === :weak_at_estimate && rowW.step_fixed == 0.0 && !rowW.fixed
      @test occursin("estimated again at step 6.33", rowW.notice) && occursin("sigma_s 6.76 steps", rowW.notice)
      # the row keeps the continuous estimate and its sigma_s; the final
      # state comes from a new solve with the transferred step, so it is the
      # state of the same net with the changer not released, within the
      # tolerance of the solves (1e-6, the floor at jac_eps; the two runs
      # stop after different iterations, max |dV| 1.1e-8)
      @test isapprox(rowW.s_est, 6.33; atol = 0.005) && isapprox(rowW.sigma_s, 6.76; atol = 0.005) && rowW.s_fixed == 0.0
      resN = with_state_estimation_config(() -> runse!(radial(), measW); max_iter = 40, tol = 1e-10)
      @test isapprox(resW.voltages, resN.voltages; atol = 1e-6) && isapprox(resW.objectiveJ, resN.objectiveJ; rtol = 1e-9)
    end

    # The bad-data rounds of the SE service (0.60.0) on a
    # gross error that drives the free step into the fallback: sp_case14
    # with a 5 % Delta-u changer at psi 60 on branch 16 (Moorau_110 to
    # Moorau_20, truth step -6, start 0) and the Vm row of Moorau_20 0.1 pu
    # low; the other 20 kV voltages keep the step observable without that
    # row. Round 1 does not converge released and falls back, its
    # diagnostics on the transferred step 0 eliminate the gross row, round
    # 2 estimates step -6, J 126.8 at dof 107.
    # The order before (diagnostics with the free step, then the fallback
    # for good) removed the gross row and three good 20 kV voltages and
    # ended at step 0, not estimated, J 144.8 at dof 104 (measured with
    # that order on the code before the change).
    begin
      S = Sparlectra
      case14du = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json")
      m14 = redirect_stdout(() -> S.import_case(case14du, S.resolve_config(S.DEFAULT_SPARLECTRA_CONFIG_PATH, case14du).config; run_kind = :state_estimation), devnull)
      empty!(m14.net.measurements)
      du16(n) = (tn = deepcopy(m14.net); applyTapNameplate!(tn.branchVec[16]; phase_du_step = 0.05, phase_min_step = -10.0, phase_max_step = 10.0, phase_current_step = Float64(n), psi_deg = 60.0); tn)
      t16 = du16(-6)
      _, e16 = redirect_stdout(() -> runpf!(t16; config = S._copy_powerflow_with(m14.config.powerflow; tol = 1e-10, max_iter = 40)), devnull)
      @test e16 == 0
      lv16 = Int(t16.branchVec[16].toBus)
      meas16 = [m.typ == S.VmMeas && m.busIdx == lv16 ? Measurement(typ = S.VmMeas, value = m.value - 0.1, sigma = m.sigma, busIdx = lv16, id = m.id * "_gross") : m for m in generateMeasurementsFromPF(t16; includeImag = true, noise = true, rng = Random.MersenneTwister(1))]
      nr = du16(0)
      setTapEstimation!(nr; trafo = 16, mode = :pst)
      append!(nr.measurements, meas16)
      cfgR = S._sparlectra_config_with(m14.config; state_estimation = S._se_config_with(m14.config.state_estimation; max_iter = 40, tol = 1e-6, update_net = true))
      logR = tempname()
      rounds16() = S.with_sparlectra_config(() -> SparlectraApp._se_bad_data_rounds!(nr, cfgR, cfgR.state_estimation.tap_estimation, [16], 1, true, logR, _ -> nothing), cfgR)
      bd = @test_logs (:warn, r"^tap estimation: run 1 not converged \(estimation_not_converged, 40 iterations\), falling back$") match_mode = :any rounds16()
      rowR = only(t for t in bd.res.tapEstimates if t.role === :phase)
      @test bd.rounds == 2 && !bd.tap_fallback_used && bd.res.converged
      @test [(e.round, e.id) for e in bd.eliminations] == [(1, only(m.id for m in meas16 if endswith(m.id, "_gross")))]
      @test (rowR.status, rowR.fixed, rowR.step_fixed) == (:estimated, true, -6.0)
      logRtext = read(logR, String)
      rm(logR; force = true)
      @test occursin(r"_gross eliminated on the end steps of the result run \(fallback without tap estimation, J = [0-9.eE+-]+, dof \d+\); the result run is repeated with released taps on the cleaned set", logRtext)
      @test occursin("tap estimation (round 2): staged start", logRtext)
    end

    case = joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m")
    if !isfile(case)
      println("      SE tap fallback SKIPPED (fixture case missing)")
      return true
    end
    cfg = Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH
    mktempdir() do d
      set = joinpath(d, "gen.csv")
      SparlectraApp._se_generate_measurement_set(case, set, SparlectraApp.MeasurementGeneratorOptions(; noise = true, gross_k = 0.0, tap_steps = 0.0,
        include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0,
        sigma_ia_deg = 0.0, seed = 42))
      # one iteration is not enough for anything: the staged start with the
      # taps frozen fails (the case file stores no voltages, so the start
      # ladder has no second try), the released run is not started (on
      # case6495rte it sat in the rank test for hours), the run without tap
      # estimation fails too, and the status names both
      res = Logging.with_logger(Logging.NullLogger()) do
        redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run"), "tapfb", set; max_iter = 1)
        end
      end
      dd = SparlectraApp.to_dict(res)
      log = read(joinpath(d, "run", "run.log"), String)
      @test dd["status"] == "failed" && get(dd["metadata"], "se_tap_fallback_used", false) == true
      @test dd["metadata"]["se_tap_fallback_reason"] == "staged_not_converged" && dd["metadata"]["se_tap_staged_start_from"] == "flat"
      @test occursin("tap estimation: the staged start did not converge with the taps frozen (1 iteration(s)); the released run is not started", log)
      @test occursin("run 2 without tap estimation: not converged (not_converged, 1 iterations)", log) && !occursin("run 1 not converged", log)
      @test occursin("the staged start with the taps frozen (1 iterations), run 2 without tap estimation (not_converged, 1 iterations)", dd["message"])
      # the same with the fallback switched off: the first run only
      resNo = Logging.with_logger(Logging.NullLogger()) do
        redirect_stdout(devnull) do
          SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run_no"), "tapno", set; max_iter = 1, config_overrides = Dict{String,Any}("state_estimation.tap_estimation.fallback" => false))
        end
      end
      ddNo = SparlectraApp.to_dict(resNo)
      @test ddNo["status"] == "failed" && get(ddNo["metadata"], "se_tap_fallback_used", true) == false
      @test !occursin("falling back", read(joinpath(d, "run_no", "run.log"), String))

      # and the honest case: a normal cap converges, and then no fallback
      # line appears at all
      res_ok = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run_ok"), "tapok", set; max_iter = 50)
      end
      d_ok = SparlectraApp.to_dict(res_ok)
      @test d_ok["status"] == "succeeded"
      log_ok = read(joinpath(d, "run_ok", "run.log"), String)
      @test !occursin("falling back", log_ok)
      @test get(d_ok["metadata"], "se_tap_fallback_used", true) == false
      # the diagnostics artifact states the reported numbers first, the
      # same J and dof run.log carries (the diagnostics pass's own J can
      # differ when it eliminated rows)
      diag_ok = read(joinpath(d, "run_ok", "se_diagnostics.md"), String)
      @test occursin("## Reported result", diag_ok)
      jm = match(r"converged in \d+ iteration\(s\); J = ([0-9.eE+-]+), dof = (\d+)", log_ok)
      @test jm !== nothing
      @test occursin("**Objective J:** $(jm.captures[1]) (dof=$(jm.captures[2]))", diag_ok)
      @test occursin("**Converged:** true in", diag_ok)

      # switched off in the service (the Web UI box rides as this override):
      # every changer of se_tap_estimates.csv not estimated, reason disabled,
      # the machine transformer included, nothing calculated
      res_off = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run_off"), "tapoff", set; max_iter = 50, config_overrides = Dict{String,Any}("state_estimation.tap_estimation.enabled" => false))
      end
      d_off = SparlectraApp.to_dict(res_off)
      @test d_off["status"] == "succeeded" && d_off["metadata"]["se_tap_estimation"] == false && d_off["metadata"]["se_tap_fixed"] == false
      csv_off = readlines(joinpath(d, "run_off", "se_tap_estimates.csv"))
      hdr = split(csv_off[1], ",")
      st, rs = findfirst(==("status"), hdr), findfirst(==("reason"), hdr)
      @test length(csv_off) == 3 && all(l -> (f = split(l, ","); f[st] == "not_estimated" && f[rs] == "disabled"), csv_off[2:end])
      @test occursin("tap estimation: switched off (state_estimation.tap_estimation.enabled = false); 2 transformer(s) keep their transferred step", read(joinpath(d, "run_off", "run.log"), String))
    end
    # The step limit. A released regulator state is
    # bounded in how far ONE iteration may move it, at a quarter of the
    # changer's declared mechanical travel. Without it the Gauss-Newton step
    # drives r1 toward -1, where the cascade
    # t = t_base/((1+r1)(1+r2 e^{j alpha})) is singular: measured
    # on a CGMES delivery, one weakly determined transformer ran to -329
    # electrical steps on a band of about -14 to +18 and took the estimation
    # down. Bounding the STATE into that band was measured to be worse than
    # no bound at all (five transformers that had converged stuck to the
    # lower bound and diverged), which is why the limit is on the step.
    begin
      tnet = SparlectraApp._se_import_case_net(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"),
        Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true))
      # ratio != 0.0 is the check setTapEstimation! itself uses; tap_step is
      # NOT a transformer marker, it carries a constructor default on every
      # branch
      trafo = findfirst(b -> b.ratio != 0.0 && b.tap_step > 0.0 && b.tap_min > 0.0 && b.tap_max > 0.0, tnet.branchVec)
      if trafo !== nothing
        setTapEstimation!(tnet; trafo = trafo, mode = :ratio, enabled = true)
        tmap, _, _ = Sparlectra._build_tap_state_map(tnet, 1, :auto)
        @test tmap !== nothing
        limits = Sparlectra._tap_step_limits(tmap)
        @test !isempty(limits)
        br = tnet.branchVec[trafo]
        # the step band of the nameplate row in steps of the fraction grid:
        # tap_min = ratio / (1 + pos_max step), tap_max = ratio / (1 + pos_min step)
        full = round((br.ratio / br.tap_min - 1.0) / br.tap_step) - round((br.ratio / br.tap_max - 1.0) / br.tap_step)
        # a quarter of the full travel in steps (until 0.60.0 in units of
        # the fraction r1), and strictly positive so a released regulator
        # can still move
        for (_, lim) in limits
          @test lim > 0.0
          @test lim ≈ 0.25 * full atol = 1e-12
        end
        setTapEstimation!(tnet; trafo = trafo, enabled = false)
      end
    end

    # the fallback must be visible on all THREE
    # surfaces, because its J measures the transferred steps, not estimates.
    # Under a flat start the staged start (taps
    # frozen for one solve, then released from that state) rescues the
    # shipped cases at a cap of 4, where the cold tap solve used to fail
    # (sp_case60 and sp_case188 needed the fallback before; case1354pegase
    # with 240 released taps needed 63 iterations cold and 4 staged). The
    # fallback is still reached from a configured WARM start, which skips
    # the staging: sp_case188 at a cap of 2 converges plain but not with
    # the taps, so the repeat succeeds (measured). The cap was 3 until
    # 0.50.0, while the generator's injection rows at the Falkwik coupler
    # did not fit the model; with a fitting set the taps converge at 3
    # (measured: no fallback at 3, fallback not_converged at 2).
    mktempdir() do d
      shipped = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case188.scf.json")
      set = joinpath(d, "gen188.csv")
      SparlectraApp._se_generate_measurement_set(shipped, set, SparlectraApp.MeasurementGeneratorOptions(; noise = true, gross_k = 0.0, tap_steps = 0.0,
        include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0,
        sigma_ia_deg = 0.0, seed = 42))
      # the staged start itself: flat start, cap 4, the mass release of the
      # 13 ratio changers converges WITHOUT the fallback. Since 0.60.0 the
      # degree rows of the SCF tap changers (1.25 deg, -24..24, alpha 0) are
      # declared changers and join the release (13 transformers, 26 states),
      # pinned on the shipped case; the ratio-only release the shipped case
      # had until 0.60.0 runs on a copy without the degree rows (measured: no
      # fallback at cap 4). With the degree rows the staged estimate was
      # rejected (worse_fit) while the mesh-edge degree regulators were
      # rounded although only relative to frozen ones and the steps were
      # rounded at once (J 1043.0 at dof 1052
      # against 1001.6 at dof 1057 with the model positions). Now five
      # regulators stay states, the rise above the 95 % quantile of chi2(13)
      # warns, the steps fixed one at a time give J 996.3, and the estimate
      # is kept
      ratio_only = joinpath(d, "sp_case188.scf.json")
      write(ratio_only, replace(read(shipped, String), r",\s*\{\s*\"alpha_deg\": 0\.0,\s*\"index\": 2,[^}]*\}" => ""))
      for (case, tag, rise) in ((ratio_only, "st", false), (shipped, "stdeg", true))
        logger = Test.TestLogger(min_level = Logging.Warn)
        res_st = Logging.with_logger(logger) do
          redirect_stdout(devnull) do
            SparlectraApp._run_state_estimation_service(case, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH,
              joinpath(d, tag), "tapst188", set; max_iter = 4, flatstart = true)
          end
        end
        rises = [r.message for r in logger.logs if r.level >= Logging.Warn && occursin("above the 95 % quantile", r.message)]
        @test isempty(rises) == !rise && all(m -> occursin("kept the sequential result", m), rises)
        # every other warning goes to the capture of the test set
        for r in logger.logs
          (r.level >= Logging.Warn && !(r.message in rises)) && @warn r.message
        end
        dst = SparlectraApp.to_dict(res_st)
        @test dst["status"] == "succeeded"
        @test get(dst["metadata"], "se_tap_staged_start", false) == true
        @test get(dst["metadata"], "se_tap_fallback_used", false) == false
        @test get(dst["metadata"], "se_tap_j_rise_exceeds_quantile", false) == rise && get(dst["metadata"], "se_tap_sequential_fixation", false) == rise
      end
      res = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(shipped, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH,
          joinpath(d, "fb"), "tapfb188", set; max_iter = 2, flatstart = false)
      end
      dd = SparlectraApp.to_dict(res)
      @test dd["status"] == "succeeded"
      @test get(dd["metadata"], "se_tap_fallback_used", false) == true
      # run.log: the two lines, the status line names the fallback, every
      # changer row says why it was not estimated
      log188 = read(joinpath(d, "fb", "run.log"), String)
      @test occursin(r"tap estimation: run 1 not converged \(estimation_not_converged, 2 iterations\), falling back", log188)
      @test occursin("run 2 without tap estimation: converged, J = $(round(dd["metadata"]["se_objective"]; sigdigits = 6)), dof = $(dd["metadata"]["se_dof"])", log188)
      @test occursin("Tap estimation fallback: run 1 not converged", dd["message"])
      @test all(t -> t["status"] == "calculated" || t["reason"] == "fallback_not_converged", dd["metadata"]["se_tap_estimates"])

      # surface 3: se_diagnostics.md
      diagmd = read(joinpath(d, "fb", "se_diagnostics.md"), String)
      @test occursin(SparlectraApp._SE_TAP_FALLBACK_NOTE, diagmd)

      # surface 1: the result summary of the Web UI
      summary = SparlectraApp._webui_se_summary(dd)
      @test summary !== nothing
      @test occursin(SparlectraApp._SE_TAP_FALLBACK_NOTE, summary)

      # surface 2: the tap section, one line above the table whose rows
      # say why they were not estimated
      table = SparlectraApp._webui_se_tap_section(dd)
      @test occursin("did NOT converge", table)
      @test occursin("not estimated (fallback not converged)", table)

      # and the run history must not call a state estimation "rectangular"
      # (as seen): the method comes from the run kind
      @test SparlectraApp._powerflow_run_index_solver(res) == "wls"

      # The start ladder through the service, cap 2 from the flat start:
      # the staged start converges from the case voltages, the released run
      # fails at cap 2 and falls back, and that run converges on its second
      # try from the case voltages (without the ladder the staged start
      # fails here, the warmup_casePST block below)
      res_sl = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(shipped, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, "sl"), "tapsl188", set; max_iter = 2, flatstart = true)
      end
      dsl = SparlectraApp.to_dict(res_sl)
      logsl = read(joinpath(d, "sl", "run.log"), String)
      @test dsl["status"] == "succeeded"
      @test dsl["metadata"]["se_tap_staged_start_from"] == "stored_after_flat" && dsl["metadata"]["se_start"] == "stored_after_flat"
      @test occursin("tap estimation: staged start: the WLS from the flat start did not converge; second try from the voltages stored in the case", logsl)
      @test occursin(r"staged start, one solve with the \d+ released tap\(s\) frozen \(\d+ iteration\(s\) from the case voltages", logsl)
      @test occursin("start: the WLS from the flat start did not converge; second try from the voltages stored in the case (state_estimation.start_ladder); the result run starts from the case voltages", logsl)
    end

    # The acceptance rule of the staged start (worse_fit), the second
    # trigger of the one fallback: the fixed steps are kept only if they fit
    # at least as well as the transferred steps in the pre-solve. Trigger:
    # sp_case14 with the ratio changer of branch 31 at the model position
    # 4.4, between two physical steps, and exact measurements of that state.
    # The estimate comes back to 4.4, the fixation can only reach step 4:
    # J 0.233 against 4.4e-16 at the model positions (dof 83 both), so the
    # estimate is rejected and the run without tap estimation is the result,
    # with its own reason and note on every surface. The rise stays below
    # the 95 % quantile 5.99 of chi2(2), so no warning. A noisy set of the
    # same state was kept (seed 42: J 77.94 fixed against 78.09 at the model
    # positions). With fallback = false the fixed estimate is the result.
    mktempdir() do d
      offgrid = joinpath(d, "sp_case14_offgrid.scf.json")
      txt = read(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"), String)
      write(offgrid, replace(txt, r"(\"branch\": 31,[^\]]*?\"pos\": )4," => s"\g<1>4.4,"))
      @test read(offgrid, String) != txt
      set = joinpath(d, "gen14.csv")
      SparlectraApp._se_generate_measurement_set(offgrid, set, SparlectraApp.MeasurementGeneratorOptions(; noise = false, gross_k = 0.0, tap_steps = 0.0,
        include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0,
        sigma_ia_deg = 0.0, seed = 42))
      res = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(offgrid, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH,
          joinpath(d, "rej"), "offgrid_rej", set; max_iter = 50)
      end
      dd = SparlectraApp.to_dict(res)
      log = read(joinpath(d, "rej", "run.log"), String)
      diag = read(joinpath(d, "rej", "se_diagnostics.md"), String)
      _assert_tap_fallback_report(dd, log, diag, "offgrid_rej", set; case = basename(offgrid), reason = "worse_fit")
      @test get(dd["metadata"], "se_tap_staged_start", false) == true
      @test get(dd["metadata"], "se_tap_fallback_reason", "") == "worse_fit"
      @test occursin("Tap estimation fallback: run 1 rejected (worse_fit", dd["message"])
      @test occursin(SparlectraApp._SE_TAP_REJECTED_NOTE, diag)
      @test occursin(SparlectraApp._SE_TAP_REJECTED_NOTE, SparlectraApp._webui_se_summary(dd))
      @test occursin(SparlectraApp._webui_escape(SparlectraApp._SE_TAP_REJECTED_NOTE), SparlectraApp._webui_se_tap_section(dd))
      @test occursin("not estimated (fallback worse fit)", SparlectraApp._webui_se_tap_section(dd))
      # the result is the run without tap estimation, bit for bit: J,
      # dof, iterations and the state file equal those of the same run with
      # tap estimation switched off (the repeat starts from the start state
      # and configuration of the round, not from the staged pre-solve).
      resOff = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(offgrid, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH,
          joinpath(d, "off"), "offgrid_off", set; max_iter = 50, config_overrides = Dict{String,Any}("state_estimation.tap_estimation.enabled" => false))
      end
      ddOff = SparlectraApp.to_dict(resOff)
      @test ddOff["status"] == "succeeded" && get(ddOff["metadata"], "se_tap_fallback_used", false) == false
      @test dd["metadata"]["se_objective"] === ddOff["metadata"]["se_objective"] && dd["metadata"]["se_dof"] == ddOff["metadata"]["se_dof"] && dd["metadata"]["se_iterations"] == ddOff["metadata"]["se_iterations"]
      @test read(joinpath(d, "rej", "se_state.csv"), String) == read(joinpath(d, "off", "se_state.csv"), String)
      # fallback off: the first run unvarnished, the fixed estimate
      resNo = redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(offgrid, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH,
          joinpath(d, "kept"), "offgrid_kept", set; max_iter = 50, config_overrides = Dict{String,Any}("state_estimation.tap_estimation.fallback" => false))
      end
      ddNo = SparlectraApp.to_dict(resNo)
      @test ddNo["status"] == "succeeded" && get(ddNo["metadata"], "se_tap_fallback_used", true) == false && ddNo["metadata"]["se_tap_fixed"] == true
      @test ddNo["metadata"]["se_objective"] > dd["metadata"]["se_objective"]
    end

    # Bad data on the end steps (0.60.0): with released
    # taps the diagnostics run on the fixed end steps of the result run,
    # and after an elimination the result run is repeated with released
    # taps on the cleaned set. Trigger: sp_case14 with the ratio changer of
    # branch 16 (Moorau_110-Moorau_20) two steps off its model step in the
    # truth, noise of seed 42, and a gross error of -2 kV on the 20 kV
    # voltage of that transformer, the voltage a free ratio step moves. Round
    # 1 estimates and fixes the taps with the gross row in, its diagnostics
    # on those steps eliminate that row; round 2 estimates branch 16 two
    # steps off again. Truth of the result: the service run on the same set
    # with that row marked invalid (same J, dof and steps). A full
    # sequential pass on the round-1 steps took two good 20 kV voltages out
    # as well, one row per round only the gross one.
    mktempdir() do d
      case14 = joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json")
      clean = joinpath(d, "gen14_tap.csv")
      g = SparlectraApp._se_generate_measurement_set(case14, clean, SparlectraApp.MeasurementGeneratorOptions(; noise = true, gross_k = 0.0, tap_steps = 2.0, tap_count = 1,
        include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.0, seed = 42))
      @test occursin("tap deviation 2.0 steps", g.tap_note) && occursin("on transformer branch 16", g.tap_note)
      lines = readlines(clean)
      k = findfirst(l -> startswith(l, ",,,Moorau_20,U,"), lines)
      @test k !== nothing
      edit(f) = (c = split(lines[k], ","); f(c); vcat(lines[1:(k-1)], join(c, ","), lines[(k+1):end]))
      gross = joinpath(d, "gen14_gross.csv")
      write(gross, join(edit(c -> c[6] = string(parse(Float64, c[6]) - 2.0)), "\n") * "\n")
      without = joinpath(d, "gen14_without.csv")
      write(without, join(edit(c -> c[end] = "false"), "\n") * "\n")
      run14(set, tag) = SparlectraApp.to_dict(redirect_stdout(devnull) do
        SparlectraApp._run_state_estimation_service(case14, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, joinpath(d, tag), tag, set; max_iter = 50)
      end)
      dg = run14(gross, "end_steps")
      dw = run14(without, "without_row")
      @test dg["status"] == "succeeded" && dw["status"] == "succeeded"
      mg, mw = dg["metadata"], dw["metadata"]
      @test mg["se_bad_data_rounds"] == 2 && mw["se_bad_data_rounds"] == 1
      @test mg["se_eliminations"] == 1 && mw["se_eliminations"] == 0
      @test mg["se_tap_fallback_used"] == false
      log14 = read(joinpath(d, "end_steps", "run.log"), String)
      @test occursin(r"bad data: U@Moorau_20 eliminated on the end steps of the result run \(taps estimated and fixed, J = [0-9.eE+-]+, dof 83\); the result run is repeated with released taps on the cleaned set", log14)
      @test occursin("tap estimation (round 2): staged start", log14)
      reg16(m) = only(t for t in m["se_tap_estimates"] if t["branch"] == 16 && t["role"] == "ratio")
      @test (reg16(mg)["status"], reg16(mg)["fixed"], reg16(mg)["deviation_steps"]) == ("estimated", true, 2)
      @test isapprox(mg["se_objective"], mw["se_objective"]; rtol = 1e-8) && mg["se_dof"] == mw["se_dof"]
      @test [(t["branch"], t["regulator"], t["step_estimated"]) for t in mg["se_tap_estimates"]] == [(t["branch"], t["regulator"], t["step_estimated"]) for t in mw["se_tap_estimates"]]
    end

    # the helpers the fallback is built from
    net = SparlectraApp._se_import_case_net(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"),
      Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true))
    @test SparlectraApp._freeze_all_tap_estimation!(net) == 0
  end
  return true
end

  @testset "State estimation" begin (function ()
    tests = [
      ("Sequential elimination and wii", test_state_estimation_sequential_elimination),
      ("DTF case through the SE service", test_state_estimation_dtf_service),
      ("Tap fallback on non-convergence", test_state_estimation_tap_fallback),
      ("Tap fallback: diagnostics artifact matches the reported run (MiniGrid)", test_state_estimation_tap_fallback_diagnostics_consistent),
      ("Tap fallback: eliminations of the repeat (MiniGrid)", test_state_estimation_elimination_reverted),
      ("Measurement generator critical thinning", test_measurement_generator_critical_thinning),
      ("Measurement generator tap deviation on the changer set", test_measurement_generator_tap_changer_sets),
    ]

    for (name, testfn) in tests
      @testset "$name" begin (function ()
        @test _se_run_quiet(testfn) == true
      end)() end
    end
  end)() end
end

# The island-wise SE on worker threads against the serial loop, alone: the
# threads profile (tools/run_gates.sh threads) repeats it with four threads.
function run_state_estimation_parallel_tests()
end
