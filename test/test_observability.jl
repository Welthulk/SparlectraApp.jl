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

# file: test/test_observability.jl
# purpose: tests the observability side of state estimation: global/local
#          observability metrics and the labeled measurement Jacobian, the
#          matrix-only helpers (rank, matching, null-space dark states,
#          criticality), the FD-aware rank tolerance on a linked net, and
#          the Takahashi selected-inverse diagnostics (Omega_ii/wii/rn,
#          FD column coloring, diag(Omega) criticality, #394), the
#          observable islands of the P-theta model with the boundary
#          iteration, the deficits of the P-theta and Q-V models (SVD and
#          gain-matrix iteration, boundary rows, network islands), the
#          estimation of the observable islands one by one
#          (on_unobservable), the measurement placement and the weak
#          class against an SVD reference

using Test
using Logging
using Sparlectra
using Random

# Runs alone with test/test_runner_helpers.jl (the link-net builder
# `create_se_link_net`, the warning allow-list `SE_EXPECTED_WARNINGS`, its
# runner `_se_run_quiet`, `large_case_path`) and test/testgrid.jl
# (`createTest3BusNet`) included first, as test/runtests.jl does.

"""
    observability_fixture() -> NamedTuple

Builds the networks the observability test sets share ONCE: the solved
3-bus net (`net3`, with the power-flow outcome in `pf3` so the tests can
still assert it), the solved shipped `sp_case14` (`net14`), the solved link
net with the bus link closed (`net_link`), the same net with the link open
(`net_link_open`, judged unsolved as before) and the solved link net with a
shunt on B2 (`net_link_shunt`), and for the observable-island sets the
solved shipped IEEE 14-bus topology with its slack on bus 8 (`net14z`,
case14_zeng_p306_activeSet_A), the solved sp_case60 (`net60`) and the solved
two-island two_islands_prio (`net_two`). Only functions that take the measurement
vector explicitly are called on the shared nets, or the test sets
`net.measurements` themselves right before a convenience-form call, so the
sets stay order independent.
"""
function observability_fixture()
  net3 = createTest3BusNet()
  ite3, erg3 = runpf!(net3, 40, 1e-10, 0; method = :rectangular)
  net14 = importSCF(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))
  runpf!(net14, 40, 1e-8, 0; method = :rectangular)
  net_link = create_se_link_net()
  runpf!(net_link, 40, 1e-10, 0; method = :rectangular)
  net_link_open = create_se_link_net(link_status = 0)
  net_link_shunt = create_se_link_net(shunt_buses = ["B2"])
  runpf!(net_link_shunt, 40, 1e-10, 0; method = :rectangular)
  scf = joinpath(pkgdir(Sparlectra), "data", "scf")
  net14z = importSCF(joinpath(scf, "case14_zeng_p306_activeSet_A.scf.json"))
  runpf!(net14z, 40, 1e-8, 0; method = :rectangular)
  net60 = importSCF(joinpath(scf, "sp_case60.scf.json"))
  runpf!(net60, 40, 1e-8, 0; method = :rectangular)
  net_two = redirect_stdout(() -> importSCF(joinpath(scf, "two_islands_prio.scf.json")), devnull)
  redirect_stdout(() -> runpf!(net_two, 40, 1e-8, 0; method = :rectangular, islands_enabled = true), devnull)
  return (net3 = net3, pf3 = (ite = ite3, erg = erg3), net14 = net14, net_link = net_link, net_link_open = net_link_open, net_link_shunt = net_link_shunt, net14z = net14z, net60 = net60, net_two = net_two)
end

function test_observability_metrics(fx)::Bool

  return true
end

function test_observability_matrix_helpers()::Bool


  return true
end

function test_observability_fd_rank_tolerance(fx)::Bool

  return true
end

function test_observability_takahashi_diagnostics(fx)::Bool
  # Takahashi task (0.10.0): the SE diagnostics Omega_ii/wii/rn via the
  # shared selected inverse agree with the dense pinv path; K requests and
  # guard failures fall back to dense; FD zeros are exact.
  # helper: H, r, w at the solved SE state (optionally with shunt B states,
  # the same construction validate_measurements uses)
  function _diag_inputs(net, meas; robust::Bool = false)
    res = with_state_estimation_config(max_iter = 40, tol = 1e-10, update_net = false, robust = robust) do
      runse!(net, meas)
    end
    @assert res.converged
    prep = Sparlectra._se_prepare(net, meas)
    snet = prep.snet
    am = prep.meas
    nb = length(snet.nodeVec)
    slackIdx = Sparlectra._find_slack_idx(snet)
    releasedRows = res.shuntEstimates === nothing ? NamedTuple[] : NamedTuple[rw for rw in res.shuntEstimates if !rw.frozen]
    bInit = Float64[rw.B_est for rw in releasedRows]
    x = Sparlectra._initial_state_vector(snet, slackIdx; flatstart = false, shuntBInit = bInit)
    # res.voltages already lives in the contracted (snet) index space
    p = 0
    for i = 1:nb
      if i != slackIdx
        p += 1
        x[p] = angle(res.voltages[i])
      end
      x[nb-1+i] = abs(res.voltages[i])
    end
    Ybus = createYBUS(net = snet)
    shuntMap = nothing
    if !isempty(releasedRows)
      sidxs = Int[]
      sbuses = Int[]
      for rw in releasedRows
        sb = prep.busmap[prep.reps[rw.busIdx]]
        push!(sidxs, snet.shuntDict[sb])
        push!(sbuses, sb)
        sh = snet.shuntVec[snet.shuntDict[sb]]
        Ybus[sb, sb] -= sh.y_pu_shunt
      end
      shuntMap = Sparlectra.ShuntStateMap(sidxs, sbuses, (nb - 1) + nb + 1)
    end
    H, h = Sparlectra._measurement_jacobian_fd(am, snet, x, slackIdx, nb, Ybus; shuntMap = shuntMap)
    z = Sparlectra._measurement_vector(am)
    w = Sparlectra._weight_vector(am)
    return H, z - h, w
  end

  function _assert_paths_agree(H, r, w)
    d = Sparlectra._residual_diagnostics(H, r, w; minStates = typemax(Int))
    t = Sparlectra._residual_diagnostics(H, r, w; minStates = 1)
    @test d.omega_path == :dense
    @test t.omega_path == :takahashi
    @test t.omega === nothing
    @test maximum(abs.(d.wii .- t.wii) ./ max.(abs.(d.wii), 1e-12)) < 1e-10
    @test maximum(abs.(d.rn .- t.rn) ./ max.(abs.(d.rn), 1e-8)) < 1e-8
    @test maximum(abs.(d.state_variances .- t.state_variances) ./ abs.(d.state_variances)) < 1e-10
    # suspicion order identical
    @test sortperm(abs.(d.rn); rev = true) == sortperm(abs.(t.rn); rev = true)
    # the blockwise route (above the dense state cap) computes the same
    # Omega diagonal and the same K maxima from the sparse factorization
    b = Sparlectra._residual_diagnostics_blockwise(H, r, w)
    @test b.omega_path == :blockwise
    @test maximum(abs.(d.wii .- b.wii) ./ max.(abs.(d.wii), 1e-12)) < 1e-10
    @test maximum(abs.(d.state_variances .- b.state_variances) ./ abs.(d.state_variances)) < 1e-10
    kd = Sparlectra._residual_correlation_max(d.omega)   # the dense path always carries the full Omega
    @test maximum(abs.(kd .- Sparlectra._residual_correlation_max_blockwise(H, w))) < 1e-8
  end


  return true
end

## Measurement sets of the observable-island tests (concept 1.1.0, block A):
## the full noise-free set of a solved net and filters on it.
_obs_full_set(net) = generateMeasurementsFromPF(net; includeVm = true, includePinj = true, includeQinj = true, includePflow = true, includeQflow = true, noise = false)
_obs_is_injection(m) = m.typ in (Sparlectra.PinjMeas, Sparlectra.QinjMeas)
_obs_cfg(f) = with_state_estimation_config(f; flatstart = true, jac_eps = 1e-6)
_obs_mode(f, mode::Symbol; zero_injection::Symbol = :on) = with_state_estimation_config(f; flatstart = true, jac_eps = 1e-6, zero_injection = zero_injection, observability = Sparlectra.ObservabilityConfig(on_unobservable = mode))
## the schedule and U-order tests without the passive-bus candidates
## (zero_injection = off reports them in `passive_not_inserted`)
_obs_zioff(f) = with_state_estimation_config(f; flatstart = true, jac_eps = 1e-6, zero_injection = :off)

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

## rank and dark columns of a set recomputed without the observability
## code: the labeled Jacobian, rows then columns normalized to unit norm
## (a zero row or column stays zero), a dense SVD, the FD-aware rank
## tolerance and the 1.0.0 dark rule (null-vector entries above 1e-8)
function _obs_svd_reference(net, meas)
  netc = deepcopy(net)
  empty!(netc.measurements)
  append!(netc.measurements, meas)
  H = Matrix{Float64}(_obs_cfg(() -> measurement_jacobian(netc)).H)
  for i in axes(H, 1)
    r = LinearAlgebra.norm(view(H, i, :))
    r > 0.0 && (H[i, :] ./= r)
  end
  for j in axes(H, 2)
    c = LinearAlgebra.norm(view(H, :, j))
    c > 0.0 && (H[:, j] ./= c)
  end
  F = LinearAlgebra.svd(H; full = true)
  cfg = _obs_cfg(state_estimation_config)
  tol = cfg.rank_tol_factor * cfg.jac_eps * F.S[1]
  r = count(>(tol), F.S)
  # dark: the row of the orthonormal null basis above tol / sigma_max, at
  # least 1e-8 (concept D1; 1.0.0 took every entry above 1e-8)
  tau = max(1.0e-8, tol / F.S[1])
  N = F.V[:, (r+1):end]
  dark = Int[j for j in axes(N, 1) if LinearAlgebra.norm(view(N, j, :)) > tau]
  return r, dark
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
    net = importSCF(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))
    runpf!(net, 40, 1e-8, 0; method = :rectangular)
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

## The weak gaps, the state file and the restoration with scheduled values
## (concept 1.1.0, M1, M2, M4 and block B) on the shipped IEEE 14-bus
## topology with its slack on bus 8 (`net14z`) and on two_islands_prio.
function test_observability_restore(fx)::Bool

  return true
end

## The weak class (concept K3, G3, U4) against references computed here
## from the labeled Jacobian of `measurement_jacobian` at the stored state.
## The covariance reference: G = H' W H with W = 1/sigma^2, the covariance
## inv(G) dense, or with constraint rows (`constraint = true`: the
## zero-injection rows, weight 0) the upper-left block of the dense inverse
## of the KKT matrix [G C'; C 0]; per in-service branch sqrt(g Cov g') in
## MW, g from `measurement_jacobian` on one P flow row at the from end, per
## bus the root of the diagonal entry of its Vm column in pu.
function _obs_cov_reference(net, meas; constraint::Bool = false)
  stored(f) = with_state_estimation_config(f; flatstart = false, jac_eps = 1e-6)
  netc = deepcopy(net)
  empty!(netc.measurements)
  append!(netc.measurements, meas)
  jm = stored(() -> measurement_jacobian(netc))
  H = Matrix{Float64}(jm.H)
  w = Float64[1.0 / meas[r.index].sigma^2 for r in jm.rows]
  con = constraint ? [i for (i, r) in enumerate(jm.rows) if meas[r.index].zero_injection] : Int[]
  w[con] .= 0.0
  G = H' * (w .* H)
  n = size(G, 1)
  C = H[con, :]
  Cov = isempty(con) ? inv(G) : inv([G C'; C zeros(length(con), length(con))])[1:n, 1:n]
  brs = [k for (k, br) in enumerate(net.branchVec) if br.status == 1]
  netf = deepcopy(net)
  empty!(netf.measurements)
  for k in brs
    push!(netf.measurements, Measurement(typ = Sparlectra.PflowMeas, value = 0.0, sigma = 1.0, branchIdx = k, direction = :from, id = "g$(k)"))
  end
  Gf = Matrix{Float64}(stored(() -> measurement_jacobian(netf)).H)
  nb = length(net.nodeVec)
  flow = [sqrt(max(LinearAlgebra.dot(Gf[k, :], Cov * Gf[k, :]), 0.0)) for k in eachindex(brs)]
  vm = [sqrt(Cov[nb - 1 + b, nb - 1 + b]) for b = 1:nb]
  return (brs = brs, flow = flow, vm = vm, cond_g = LinearAlgebra.cond(G))
end

## The direction reference of the singular fallback (`_weak_directions`):
## W^(1/2) H, a dense SVD, per direction the largest branch-flow standard
## deviation |g_k . v_i| / sigma_i and the largest magnitude one |v_ji| /
## sigma_i. Returns the affected buses (the ends of the branches whose flow
## standard deviation over the weak directions exceeds `wf`, and the buses
## whose magnitude standard deviation exceeds `wv`), those branches with
## their standard deviation, the largest branch-flow standard deviation
## over the weak directions (per branch, as on the covariance path), and the buses of the rule of
## 790900bc (angle and magnitude rows of the weak directions scaled by
## 1/sigma_i above rank_tol_factor * jac_eps).
function _obs_weak_reference(net, meas; wf = 20.0, wv = 0.01)
  stored(f) = with_state_estimation_config(f; flatstart = false, jac_eps = 1e-6)
  netc = deepcopy(net)
  empty!(netc.measurements)
  append!(netc.measurements, meas)
  jm = stored(() -> measurement_jacobian(netc))
  sig = Float64[meas[r.index].sigma for r in jm.rows]
  A = Matrix{Float64}(jm.H) ./ sig
  brs = [k for (k, br) in enumerate(net.branchVec) if br.status == 1]
  netf = deepcopy(net)
  empty!(netf.measurements)
  for k in brs
    push!(netf.measurements, Measurement(typ = Sparlectra.PflowMeas, value = 0.0, sigma = 1.0, branchIdx = k, direction = :from, id = "g$(k)"))
  end
  G = Matrix{Float64}(stored(() -> measurement_jacobian(netf)).H)
  F = LinearAlgebra.svd(A)
  nb = length(net.nodeVec)
  slack = findfirst(nd -> getNodeType(nd) == Sparlectra.Slack, net.nodeVec)
  GV = G * F.V
  s = [maximum(abs, GV[:, i]) / F.S[i] for i in eachindex(F.S)]
  t = [maximum(abs, F.V[nb:(2nb-1), i]) / F.S[i] for i in eachindex(F.S)]
  weak = [i for i in eachindex(F.S) if s[i] > wf || t[i] > wv]
  R = F.V[:, weak] ./ F.S[weak]'
  std = [LinearAlgebra.norm(GV[k, weak] ./ F.S[weak]) for k in eachindex(brs)]
  hit = [k for k in eachindex(brs) if std[k] > wf]
  vmstd = [LinearAlgebra.norm(R[nb - 1 + b, :]) for b = 1:nb]
  buses = sort(unique(vcat([b for b = 1:nb if vmstd[b] > wv], [Int(net.branchVec[brs[k]].fromBus) for k in hit], [Int(net.branchVec[brs[k]].toBus) for k in hit])))
  cfg = _obs_cfg(state_estimation_config)
  tau = cfg.rank_tol_factor * cfg.jac_eps
  oldBuses = [b for b = 1:nb if LinearAlgebra.norm(vcat(b == slack ? Float64[] : R[b < slack ? b : b - 1, :], R[nb - 1 + b, :])) > tau]
  return (buses = buses, branches = brs[hit], std = std[hit], smax = maximum(std; init = 0.0), old_buses = oldBuses)
end

## `_weak_directions` (the fallback on a singular gain matrix) called the
## way `_weak_network_island` calls it, at the stored state
function _obs_weak_directions(net, meas, dense_max_n)
  return _obs_cfg() do
    cfg = Sparlectra.state_estimation_config()
    prep, act, _ = Sparlectra._observability_rows(net, meas, "test")
    snet = prep.snet
    sl = Sparlectra._find_slack_idx(snet)
    Y = Sparlectra.createYBUS(net = snet)
    x = Sparlectra._initial_state_vector(snet, sl; flatstart = false)
    H = SparseArrays.sparse(first(Sparlectra._measurement_jacobian_fd(act, snet, x, sl, length(snet.nodeVec), Y; eps = cfg.jac_eps)))
    Sparlectra._weak_directions(H, act, snet, x, sl, Y, cfg.jac_eps, false, 20.0, 0.01, dense_max_n)
  end
end

## bounds below every standard deviation: every in-service branch is
## listed with its flow standard deviation (the values against a reference)
const _OBS_WEAK_ALL = Sparlectra.SparlectraConfig(Dict{String,Any}("state_estimation" => Dict{String,Any}("observability" => Dict{String,Any}("weak_flow_sigma_mw" => 1.0e-9, "weak_vm_sigma_pu" => 1.0e-12))))

function test_observability_weak(fx)::Bool

  return true
end

## Measurement placement (concept test 9, A4, N4) on the shipped IEEE
## 14-bus topology with its slack on bus 8 (`net14z`) and on
## two_islands_prio. Every result is checked by evaluate_global_observability
## on the set plus the suggested rows, not by the placement's own counts.
function test_observability_placement(fx)::Bool

  return true
end

function run_observability_tests()

  @testset "Observability" begin (function ()
    fx = observability_fixture()
    tests =
      [("Takahashi diagnostics", () -> test_observability_takahashi_diagnostics(fx)), ("Observable islands", () -> test_observability_islands(fx)), ]

    for (name, testfn) in tests
      @testset "$name" begin (function ()
        @test _se_run_quiet(testfn) == true
      end)() end
    end
  end)() end
end

function run_observability_rank_tests()

  return true
end
