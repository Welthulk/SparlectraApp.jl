# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_observability.jl
# purpose: tests the observability side of the state estimation service:
#          network islands next to observable islands (report, estimation
#          one by one, the service under abort and observable_islands) and
#          a later run that starts from a net with NaN voltages. The
#          library checks of observability are in the core package.

using Test
using Logging
using Sparlectra
using Random

# Runs alone with test/test_runner_helpers.jl (the warning allow-list
# `SE_EXPECTED_WARNINGS` and its runner `_se_run_quiet`) included first, as
# test/runtests.jl does.

"""
    observability_fixture() -> NamedTuple

Builds the networks the observability test sets share ONCE: the solved
shipped `sp_case14` (`net14`) and the solved two-island two_islands_prio
(`net_two`). The test sets work on copies of them or call only functions
that take the measurement vector explicitly, so the sets stay order
independent.
"""
function observability_fixture()
  scf = joinpath(pkgdir(Sparlectra), "data", "scf")
  net14 = importSCF(joinpath(scf, "sp_case14.scf.json"))
  runpf!(net14, 40, 1e-8, 0; method = :rectangular)
  net_two = redirect_stdout(() -> importSCF(joinpath(scf, "two_islands_prio.scf.json")), devnull)
  redirect_stdout(() -> runpf!(net_two, 40, 1e-8, 0; method = :rectangular, islands_enabled = true), devnull)
  return (net14 = net14, net_two = net_two)
end

## Measurement sets of the observable-island tests (concept 1.1.0, block A):
## the full noise-free set of a solved net and filters on it.
_obs_full_set(net) = generateMeasurementsFromPF(net; includeVm = true, includePinj = true, includeQinj = true, includePflow = true, includeQflow = true, noise = false)
_obs_is_injection(m) = m.typ in (Sparlectra.PinjMeas, Sparlectra.QinjMeas)
_obs_cfg(f) = with_state_estimation_config(f; flatstart = true, jac_eps = 1e-6)
_obs_mode(f, mode::Symbol; zero_injection::Symbol = :on) = with_state_estimation_config(f; flatstart = true, jac_eps = 1e-6, zero_injection = zero_injection, observability = Sparlectra.ObservabilityConfig(on_unobservable = mode))

## no observable island may contradict the region: the angle of every bus
## outside the observable island of the reference bus floats against the
## reference, so it has a share in the P-theta null space (a region bus).
## The reverse does not hold: a set of injections without flows spreads the
## null space over buses the iteration keeps in the reference island. Per
## network island the observable islands are numbered in the order of
## their first bus and labeled "k.j" ("k" for one), and the island numbers
## run 1..n_islands.
function _obs_islands_consistent(net, isl)::Bool
  slack = findfirst(nd -> getNodeType(nd) == Sparlectra.Slack, net.nodeVec)
  ref = isl.island_of_bus[slack]
  floating = [b for b in eachindex(isl.island_of_bus) if isl.island_of_bus[b] != 0 && isl.island_of_bus[b] != ref && isl.network_island_of_bus[b] == isl.network_island_of_bus[slack]]
  ok = issubset(floating, isl.region_buses) && sort(unique(filter(!=(0), isl.island_of_bus))) == collect(1:isl.n_islands)
  for row in isl.network_islands
    row.measured || continue
    ids = [id for id in eachindex(isl.island_buses) if isl.network_island_of_bus[first(isl.island_buses[id])] == row.network_island]
    k = row.network_island
    labels = length(ids) == 1 ? [string(k)] : [string(k, ".", j) for j in eachindex(ids)]
    ok &= issorted([first(isl.island_buses[id]) for id in ids]) && isl.island_labels[ids] == labels && row.n_islands == length(ids)
  end
  return ok
end

## the dark buses of the report as state columns (angle of bus b in column
## b, b - 1 behind the slack; magnitude in column nb - 1 + b): the verdict
## field `unobservable_state_columns` and the report read the same null
## bases of the decoupled models with the same tolerance (concept D1, G4')
function _obs_report_columns(net, isl)::Vector{Int}
  nb = length(net.nodeVec)
  slack = findfirst(nd -> getNodeType(nd) == Sparlectra.Slack, net.nodeVec)
  return sort(vcat([b < slack ? b : b - 1 for b in isl.region_buses], [nb - 1 + b for b in isl.dark_magnitude_buses]))
end

function test_observability_islands(fx)::Bool

  # Test 11 (concept N5): network islands and observable islands. In
  # two_islands_prio (network islands {1, 2, 3} and the ring 4-5-6-7,
  # branch 3-4 out of service) the branches 4-5 and 6-7 are opened as well:
  # three network islands {1, 2, 3}, {4, 7} and {5, 6}. Bus 2 floats in the
  # first (its rows, the flows on 1-2 and 2-3 and the injections at 1 and 3
  # removed), the second is measured in full, the third carries no
  # measurement. By hand: in network island 1 neither the angle nor the
  # magnitude of bus 2 appears in a row, P-theta deficit 1 and Q-V deficit
  # 1, observable islands 1.1 = {1, 3} and 1.2 = {2}; network island 2 is
  # one observable island "2" without a deficit; network island 3 is
  # reported as not measured and adds nothing. The full deficit is 2, from
  # network island 1 alone, on the dense and on the sparse path. The
  # measurements come from the power flow before the branches were opened;
  # observability reads only their structure.
  @testset "observable islands: network islands and observable islands" begin (function ()
    net = deepcopy(fx.net_two)
    full = _obs_full_set(net)
    setBranchStatus!(net.branchVec[5], false)
    setBranchStatus!(net.branchVec[7], false)
    meas = filter(m -> !(m.busIdx in (2, 5, 6)) && !(m.branchIdx !== nothing && m.branchIdx in (1, 2, 5, 6, 7)) && !(_obs_is_injection(m) && m.busIdx in (1, 3)), full)
    reports = [_obs_cfg(() -> evaluate_global_observability(net, meas; dense_max_n = dmn)) for dmn in (Sparlectra._SE_DENSE_LINALG_MAX_N, 0)]
    for obs in reports
      isl = obs.observable_islands
      @test :island_partition in obs.notes
      @test (obs.n_measured_islands, obs.n_unmeasured_islands) == (2, 1)
      @test (obs.rank_deficit, obs.angle_rank_deficit, obs.magnitude_rank_deficit) == (2, 1, 1)
      @test isl.island_buses == [[1, 3], [2], [4, 7]] && isl.island_labels == ["1.1", "1.2", "2"]
      @test isl.network_island_of_bus == [1, 1, 1, 2, 3, 3, 2]
      @test isl.island_of_bus == [1, 2, 1, 3, 0, 0, 3]
      @test isl.unmeasured_network_islands == [3]
      @test [(r.network_island, r.measured, r.n_islands, r.angle_rank_deficit, r.magnitude_rank_deficit) for r in isl.network_islands] == [(1, true, 2, 1, 1), (2, true, 1, 0, 0), (3, false, 0, 0, 0)]
      @test isl.unobservable_branches == [1, 2] && isl.region_buses == [2] && isl.dark_magnitude_buses == [2]
      @test _obs_islands_consistent(net, isl)
    end
    # the imported bus voltages follow the numbering of the island net (the
    # restore reads them per bus of a network island; with net-wide keys
    # it read the stored voltage of another bus), with and without the base
    sv = deepcopy(net)
    for b in eachindex(sv.nodeVec)
      sv._sv_vm_pu[b] = 0.9 + 0.01 * b
    end
    for row in Sparlectra.detect_ac_islands(sv; promote_generators = true).rows, base in (nothing, Sparlectra._se_island_base(sv))
      @test Sparlectra._prepare_island_net(sv, row; base = base)._sv_vm_pu == Dict(k => 0.9 + 0.01 * b for (k, b) in enumerate(row.buses))
    end
    @test reports[1].observable_islands.network_islands == reports[2].observable_islands.network_islands
    io = IOBuffer()
    print_observable_islands(io, reports[1])
    out = String(take!(io))
    @test occursin("network island 3 (2 buses): not measured", out) && occursin("observable island 1.1", out)
    # an observable set: no report in the verdict, one observable island
    # per measured network island
    @test isempty(_obs_cfg(() -> evaluate_global_observability(fx.net_two, full)).observable_islands)
    two = _obs_cfg(() -> identify_observable_islands(fx.net_two, full))
    @test two.island_of_bus == [1, 1, 1, 2, 2, 2, 2] && two.island_labels == ["1", "2"]
    # estimated one by one: bus 2 has a dark magnitude and leaves (concept
    # M1), so network island 1 keeps one unit, numbered 1.1 because it lost
    # a bus; network island 2 keeps its promoted reference (bus 4), so no
    # angle is relative; network island 3 is not measured.
    res = _obs_mode(() -> runse!(deepcopy(net), meas), :observable_islands)
    @test [(r.label, r.network_island, r.estimated, r.reason) for r in res.islands] == [("1.1", 1, true, :estimated), ("2", 2, true, :estimated), ("3", 3, false, :no_measurements)]
    @test res.observableIslands.removed_buses == [(bus = 2, reason = :dark_magnitude)]
    @test res.observableIslands.label_of_bus == ["1.1", "", "1.1", "2", "3", "3", "2"]
    @test res.observableIslands.estimated == [true, false, true, true, false, false, true]
    @test !any(res.observableIslands.relative_angle) && isequal(isnan.(res.voltages), .!res.observableIslands.estimated)
    # The SE service on a case file with these network islands. abort:
    # rejected with the islands in the metadata (1.1.0 crashed on the
    # criticality fields the merged verdict lacked); observable_islands:
    # estimated per observable island as runse! above (2 units). With P rows
    # only no magnitude has a row (Q-V deficit 7, every bus dark), no
    # observable island can be estimated, and the service rejects the set
    # like abort instead of failing with a backtrace. On the observable set
    # of two_islands_prio with weak_check_after_estimation = false the run
    # computes no weak class after the estimation.
    service(m, tag, mode; weak_check::Bool = true) = mktempdir() do d
      case_net = deepcopy(m === full ? fx.net_two : net)
      case_net.measurements = m
      case = exportSCF(case_net; file = joinpath(d, "case.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
      cfg = joinpath(d, "se.yaml")
      write(cfg, "config_version: 1\nstate_estimation:\n  observability:\n    on_unobservable: $(mode)\n    weak_check_after_estimation: $(weak_check)\n")
      r = _se_run_quiet(() -> redirect_stdout(() -> SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run"), tag, joinpath(d, "none.csv")), devnull))
      SparlectraApp.to_dict(r)
    end
    ab = service(meas, "isl_abort", "abort")
    @test (ab["status"], ab["reason"], ab["metadata"]["se_islands_total"], ab["metadata"]["se_criticality_skipped"]) == ("failed", "se_not_observable", 3, false)
    oi = service(meas, "isl_oi", "observable_islands")
    @test (oi["status"], oi["metadata"]["se_observable_islands_estimated"]) == ("succeeded", 2)
    ponly = service(filter(m -> m.typ in (Sparlectra.PinjMeas, Sparlectra.PflowMeas), meas), "isl_ponly", "observable_islands")
    @test (ponly["status"], ponly["reason"]) == ("failed", "se_not_observable")
    @test occursin("none of its observable islands can be estimated", ponly["message"])
    nowk = service(full, "isl_noweak", "abort"; weak_check = false)
    @test (nowk["status"], nowk["metadata"]["se_weak_basis"]) == ("succeeded", "not_determined")
  end)() end


  @testset "observable islands: a later run starts from a net with NaN voltages" begin (function ()
    # sp_case14 with the magnitude of the leaf bus 14 dark (its Vm, Qinj and
    # Q flows and the Qinj of its neighbour 7 removed): Q-V deficit 1. The
    # SE service with released taps runs the staged start: a pre-solve per
    # observable island writes NaN for bus 14 into the net, the released run
    # starts from the stored voltages. 1.1.0 took the NaN into the Jacobian
    # and failed with "invalid argument #4 to LAPACK call"; a NaN stored
    # voltage now starts flat.
    net = fx.net14
    b = 14
    nb = Set{Int}(br.fromBus == b ? br.toBus : br.fromBus for br in net.branchVec if b in (br.fromBus, br.toBus))
    @test nb == Set([7])
    atB(m) = m.busIdx == b || (m.branchIdx !== nothing && b in (net.branchVec[m.branchIdx].fromBus, net.branchVec[m.branchIdx].toBus))
    qv = (Sparlectra.VmMeas, Sparlectra.QinjMeas, Sparlectra.QflowMeas)
    meas = filter(m -> !(atB(m) && m.typ in qv) && !(m.typ == Sparlectra.QinjMeas && m.busIdx in nb), _obs_full_set(net))
    obs = _obs_cfg(() -> evaluate_global_observability(net, meas))
    @test (obs.quality, obs.angle_rank_deficit, obs.magnitude_rank_deficit) == (:not_observable, 0, 1)
    # the library: a second runse! from the stored state of the first
    netL = deepcopy(net)
    oc = Sparlectra.ObservabilityConfig(on_unobservable = :observable_islands)
    r1 = _se_run_quiet(() -> with_state_estimation_config(() -> runse!(netL, meas); flatstart = true, update_net = true, observability = oc))
    @test r1.converged && isnan(netL.nodeVec[b]._vm_pu)
    r2 = _se_run_quiet(() -> with_state_estimation_config(() -> runse!(netL, meas); flatstart = false, update_net = true, observability = oc))
    @test r2.converged && isnan(netL.nodeVec[b]._vm_pu) && !isnan(netL.nodeVec[1]._vm_pu)
    # the service with the staged tap start
    mktempdir() do d
      netS = deepcopy(net)
      netS.measurements = meas
      case = exportSCF(netS; file = joinpath(d, "case.scf.json"), intended_calculations = String["power_flow", "state_estimation"])
      cfg = joinpath(d, "se.yaml")
      write(cfg, "config_version: 1\nstate_estimation:\n  observability:\n    on_unobservable: observable_islands\n")
      r = SparlectraApp.to_dict(_se_run_quiet(() -> redirect_stdout(() -> SparlectraApp._run_state_estimation_service(case, cfg, joinpath(d, "run"), "nan_start", joinpath(d, "none.csv")), devnull)))
      @test (r["status"], r["metadata"]["se_tap_staged_start"], r["metadata"]["se_observable_islands_estimated"]) == ("succeeded", true, 1)
    end
    # a non-finite Jacobian entry is named, not a LAPACK argument error
    t = @test_throws ArgumentError Sparlectra._sigma_max(Sparlectra.Batch.sparse([1.0 NaN; 0.0 2.0]))
    @test occursin("non-finite entries (first at row 1, column 2)", t.value.msg)
    # also with an explicit tolerance, where _sigma_max is not called and
    # the NaN reached CHOLMOD and the SVD before
    tp = @test_throws ArgumentError Sparlectra.numeric_rank_pivots(Sparlectra.Batch.sparse([1.0 NaN; 0.0 2.0]); tol = 1e-8)
    @test occursin("non-finite entries (first at row 1, column 2)", tp.value.msg)
    # a LINKAGG aggregate (index 0 in active_measurement_indices) has no row
    # to name: the nearly critical list leaves it out instead of "#0"
    obs0 = (criticality_skipped = false, criticality_method = :omega, numerical_critical_measurement_indices = Int[], structural_critical_measurement_indices = Int[], structural_criticality_skipped = false, criticality_wii = [0.1, 0.2], active_measurement_indices = [0, 1])
    netM = deepcopy(net)
    netM.measurements = [Sparlectra.Measurement(typ = Sparlectra.VmMeas, value = 1.0, sigma = 0.01, busIdx = 1, id = "u1")]
    near0 = only(filter(l -> occursin("nearly critical", l), SparlectraApp._se_criticality_lines(netM, obs0)))
    @test occursin("u1 (0.2)", near0) && !occursin("#0", near0) && occursin(": 1: ", near0)
  end)() end

  return true
end

function run_observability_tests()

  @testset "Observability" begin (function ()
    fx = observability_fixture()
    tests = [("Observable islands", () -> test_observability_islands(fx))]

    for (name, testfn) in tests
      @testset "$name" begin (function ()
        @test _se_run_quiet(testfn) == true
      end)() end
    end
  end)() end
end
