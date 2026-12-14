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

# file: test/test_matpower_metadata.jl
# purpose: tests the Sparlectra tap-changer extension of the MATPOWER
#          format (nameplate data, export and reimport, the round trip
#          through the measurement generator of the application); the
#          other metadata checks are in the suite of SparlectraAdapters

# Y-bus of the mpc.branch rows of a written file with plain MATPOWER
# semantics: TAP (column 9) is the ratio, SHIFT (column 10) the shift in
# degrees, TAP 0 means 1; only the transformer conductance comes from the
# Sparlectra loss block, MATPOWER has no column for it (#513)
function _mp_rows_ybus(path::AbstractString)
  mpc = SparlectraAdapters.MatpowerIO.read_case_m(path; legacy_compat = false)
  g = Dict{Int,Float64}()
  if mpc.sparlectra !== nothing
    for row in mpc.sparlectra.transformer_losses
      g[Int(row.branch_row)] = Float64(row.g_pu)
    end
  end
  n = size(mpc.bus, 1)
  Y = zeros(ComplexF64, n, n)
  for b in eachrow(mpc.bus)
    Y[Int(b[1]), Int(b[1])] += (b[5] + im * b[6]) / mpc.baseMVA
  end
  for (r, l) in enumerate(eachrow(mpc.branch))
    l[11] == 0.0 && continue
    f, t = Int(l[1]), Int(l[2])
    ys = 1 / (l[3] + im * l[4])
    ysh = (get(g, r, 0.0) + im * l[5]) / 2
    tap = (l[9] == 0.0 ? 1.0 : l[9]) * cis(deg2rad(l[10]))
    Y[f, f] += (ys + ysh) / abs2(tap)
    Y[t, t] += ys + ysh
    Y[f, t] -= ys / conj(tap)
    Y[t, f] -= ys / tap
  end
  return Y
end

function run_matpower_metadata_tests()

  @testset "MATPOWER metadata import" begin (function ()
    # The checks of the metadata import (bus, branch and contingency names,
    # the branch kind rule, the bus_name fallback, the MATPOWER dcline rows)
    # are in the suite of SparlectraAdapters; the application keeps the
    # tap-changer extension, whose round trip runs the measurement generator
    # of the application.
    @testset "Sparlectra tap-changers extension (nameplate data)" begin (function ()
      mktempdir() do dir
        # branch 2 is a transformer at neutral ratio 1.0; the extension
        # declares a +-2 x 2.5 percent changer standing at step 1 and a
        # pure phase shifter on branch 3 (tap_step 0 = no ratio changer)
        path = joinpath(dir, "case_taps.m")
        write(path, """
function mpc = case_taps
mpc.version = '2';
mpc.baseMVA = 100;
mpc.bus = [
1 3 0 0 0 0 1 1 0 110 1 1.1 0.9;
2 1 40 10 0 0 1 1 0 20 1 1.1 0.9;
3 1 20 5 0 0 1 1 0 20 1 1.1 0.9;
];
mpc.gen = [
1 70 0 100 -100 1 100 1 100 0 0 0 0 0 0 0 0 0 0 0 0;
];
mpc.branch = [
1 2 0.002 0.06 0 100 0 0 1.0 0 1 -360 360;
1 3 0.002 0.06 0 100 0 0 1.0 -2.0 1 -360 360;
2 3 0.02 0.1 0 100 0 0 0 0 1 -360 360;
];
mpc.sparlectra = struct();
mpc.sparlectra.format_version = 1;
mpc.sparlectra.tap_changers = [
1 0.025 -2 2 1 0 0 0 0;
2 0 0 0 0 0.5 -10 10 -2;
];
""")
        net = SparlectraAdapters.createNetFromMatPowerFile(filename = path)
        b1 = net.branchVec[1]
        @test b1.has_ratio_tap
        @test b1.tap_step == 0.025
        @test b1.ratio == 1.0                       # neutral stays the TAP column
        @test b1.tap_ratio ≈ 1.0 / 1.025            # standing at step 1
        @test b1.tap_min ≈ 1.0 / 1.05
        @test b1.tap_max ≈ 1.0 / 0.95
        b2 = net.branchVec[2]
        @test !b2.has_ratio_tap                     # tap_step 0: declared ratio-less
        @test b2.has_phase_tap
        @test b2.phase_step_deg == 0.5
        @test b2.angle == -2.0                      # neutral shift stays the SHIFT column
        @test b2.phase_shift_deg ≈ -3.0             # -2 deg neutral + (-2 steps) * 0.5 deg
        # the band is stored RELATIVE to neutral (the fixation compares the
        # regulating-vector angle, which passes 0 at the neutral position)
        @test b2.phase_min_deg ≈ -5.0 && b2.phase_max_deg ≈ 5.0
        @test !b1.ratio_step_assumed && !b2.phase_step_assumed

        # a NaN current step is no step: the direct import
        # and the adapter put the changer on its middle position, the
        # neutral position 0 (TAP and SHIFT of the branch row), mark it and
        # name it in one info line per transformer
        pathn = joinpath(dir, "case_taps_nostep.m")
        write(pathn, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 NaN 0 0 0 0;", "2 0 0 0 0 0.5 -10 10 -2;" => "2 0 0 0 0 0.5 -10 10 NaN;"))
        netn = @test_logs (:info, "MATPOWER: tap changer branch 1: step not transferred, middle position 0 assumed") (:info, "MATPOWER: tap changer branch 2: step not transferred, middle position 0 assumed") match_mode = :any SparlectraAdapters.createNetFromMatPowerFile(filename = pathn)
        cfgn = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
        line_n = r"^SCF: tap changer branch \d+: step not transferred, middle position 0 assumed$"
        convn = @test_logs (:info, line_n) (:info, line_n) match_mode = :any Sparlectra.build_net(SparlectraAdapters.convert_case(MatpowerAdapter(), SparlectraAdapters.MatpowerIO.read_case(pathn), SparlectraAdapters.matpower_adapter_options(cfgn)); config = cfgn)
        for back in (netn, convn)
          n1 = only(b for b in back.branchVec if b.has_ratio_tap && b.ratio_tap_declared)
          n2 = only(b for b in back.branchVec if b.has_phase_tap)
          @test (n1.tap_ratio, n1.ratio_step_assumed, n1.phase_step_assumed) == (1.0, true, false)
          @test (n2.phase_shift_deg, n2.phase_step_assumed, n2.ratio_step_assumed) == (-2.0, true, false)
        end
        # MATPOWER has no mark for it: the export writes the middle position
        # as the step with one warning per transformer, and the reimport
        # reads it as a transferred step with the same taps
        pathw = joinpath(dir, "case_taps_nostep_out.m")
        assumed_warn(br, which) = "MATPOWER export: transformer $(br.comp.cName): $(which) step not transferred, the export writes the assumed middle position"
        w1 = only(b for b in netn.branchVec if b.ratio_step_assumed)
        w2 = only(b for b in netn.branchVec if b.phase_step_assumed)
        wlogs, _ = Test.collect_test_logs() do
          SparlectraAdapters.writeMatpowerCasefile(netn, pathw; write_solution = false)
        end
        wmsgs = [string(l.message) for l in wlogs if l.level == Base.CoreLogging.Warn && occursin("step not transferred", string(l.message))]
        @test sort(wmsgs) == sort([assumed_warn(w1, "ratio"), assumed_warn(w2, "phase")])
        netw = SparlectraAdapters.createNetFromMatPowerFile(filename = pathw)
        @test !any(b -> b.ratio_step_assumed || b.phase_step_assumed, netw.branchVec)
        @test [(b.tap_ratio, b.phase_shift_deg) for b in netw.branchVec] == [(b.tap_ratio, b.phase_shift_deg) for b in netn.branchVec]
        # a tap controller that moves the assumed ratio changer takes its
        # mark off: the step it reaches is a step, only the phase changer
        # is still warned about
        netc = deepcopy(netn)
        wc1 = only(b for b in netc.branchVec if b.ratio_step_assumed)
        Sparlectra.addPowerTransformerControl!(netc; trafo = string(wc1.branchIdx), mode = :voltage, target_bus = only(k for (k, v) in netc.busDict if v == Int(wc1.toBus)), target_vm_pu = 1.04, deadband_vm_pu = 2e-3)
        @test Sparlectra.run_sparlectra(net = netc, config = SparlectraConfig(powerflow = PowerFlowConfig(max_iter = 30, tol = 1e-9), output = OutputConfig(logfile_results = :off, startup_latency_hint = false))).numerical_converged
        @test wc1.tap_ratio != 1.0 && !wc1.ratio_step_assumed
        clogs, _ = Test.collect_test_logs() do
          SparlectraAdapters.writeMatpowerCasefile(netc, joinpath(dir, "case_taps_ctl_out.m"); write_solution = false)
        end
        @test [string(l.message) for l in clogs if l.level == Base.CoreLogging.Warn && occursin("step not transferred", string(l.message))] == [assumed_warn(w2, "phase")]

        # the live positions enter the power flow and the generated flows
        # stay consistent with the injections (branchFlow_pu live-tap rule)
        _, terg = runpf!(net, 40, 1e-10, 0)
        @test terg == 0
        tmeas = generateMeasurementsFromPF(net; noise = false)
        for bus in eachindex(net.nodeVec)
          pinj = only(m.value for m in tmeas if m.typ == Sparlectra.PinjMeas && m.busIdx == bus)
          pfl = sum(m.value for m in tmeas if m.typ == Sparlectra.PflowMeas && ((m.direction == :from && Int(net.branchVec[m.branchIdx].fromBus) == bus) || (m.direction == :to && Int(net.branchVec[m.branchIdx].toBus) == bus)); init = 0.0)
          @test isapprox(pinj, pfl; atol = 1e-8)
        end

        # export writes the nameplate rows back; the reimport restores the
        # grid and the live positions
        path2 = joinpath(dir, "case_taps_roundtrip.m")
        SparlectraAdapters.writeMatpowerCasefile(net, path2; write_solution = false)
        @test occursin("mpc.sparlectra.tap_changers", read(path2, String))
        net2 = SparlectraAdapters.createNetFromMatPowerFile(filename = path2)
        @test net2.branchVec[1].tap_step == 0.025
        @test net2.branchVec[1].tap_ratio ≈ b1.tap_ratio
        @test !net2.branchVec[2].has_ratio_tap
        @test net2.branchVec[2].phase_shift_deg ≈ -3.0
        # a transformer at ratio 1 between two buses of one level, without
        # MATPOWER metadata (as from a CGMES import, the 380 kV legs of a
        # three-winding star), goes to mpc.branch with TAP 1 and "T", comes
        # back as a transformer and keeps its nameplate row (until the
        # ratio-based kind it was written as a line with TAP 0 and no row)
        path110 = joinpath(dir, "case_taps_110.m")
        write(path110, replace(read(path, String), "2 1 40 10 0 0 1 1 0 20 1 1.1 0.9;" => "2 1 40 10 0 0 1 1 0 110 1 1.1 0.9;"))
        net3 = SparlectraAdapters.createNetFromMatPowerFile(filename = path110)
        delete!(net3.matpower_branch_metadata, 1)
        net3.branchVec[1].tap_ratio = 1.0
        path3 = joinpath(dir, "case_taps_ratio1.m")
        SparlectraAdapters.writeMatpowerCasefile(net3, path3; write_solution = false)
        mpc_r1 = SparlectraAdapters.MatpowerIO.read_case_m(path3; legacy_compat = false)
        @test (mpc_r1.branch[1, 9], mpc_r1.branch_kind[1]) == (1.0, "T")
        net3b = SparlectraAdapters.createNetFromMatPowerFile(filename = path3)
        @test net3b.branchVec[1].ratio == 1.0
        @test net3b.branchVec[1].tap_step == 0.025
        # 14 columns since 0.50.0: the neutral position in 13 and 14 (#513)
        @test size(SparlectraAdapters._matpower_sparlectra_tap_changers(SparlectraAdapters.MatpowerIO.read_case(path2)), 2) == 14

        # a CGMES changer (tap_ratio_grid :linear) writes its positions on
        # its own grid with ratio_grid 1 in column 12, and both readers bring
        # the grid back. Before, the 3W CGMES fixture 8 steps of 1 % off its
        # import ratio wrote position -7.41 on the fraction grid and came
        # back as a :fraction branch.
        netl = SparlectraAdapters.createNetFromMatPowerFile(filename = path)
        Sparlectra.applyTapNameplate!(netl.branchVec[1]; tap_step = 0.01, tap_min_step = -10.0, tap_max_step = 10.0, tap_current_step = 8.0, tap_ratio_grid = :linear)
        @test netl.branchVec[1].tap_ratio == 1.08
        pathl = joinpath(dir, "case_taps_linear.m")
        SparlectraAdapters.writeMatpowerCasefile(netl, pathl; write_solution = false)
        mpl = SparlectraAdapters.MatpowerIO.read_case(pathl)
        tcl = SparlectraAdapters._matpower_sparlectra_tap_changers(mpl)
        @test size(tcl, 2) == 14
        @test (tcl[1, 3], tcl[1, 4], tcl[1, 5], tcl[1, 12]) == (-10.0, 10.0, 8.0, 1.0)
        @test tcl[2, 12] == 0.0
        cfgl = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
        for back in (SparlectraAdapters.createNetFromMatPowerFile(filename = pathl), Sparlectra.build_net(SparlectraAdapters.convert_case(MatpowerAdapter(), mpl, SparlectraAdapters.matpower_adapter_options(cfgl)); config = cfgl))
          bl = only(b for b in back.branchVec if b.has_ratio_tap)
          @test bl.tap_ratio_grid === :linear
          @test (bl.tap_ratio, bl.tap_min, bl.tap_max, bl.tap_step) == (1.08, 0.9, 1.1, 0.01)
          @test only(b for b in back.branchVec if b.has_phase_tap).tap_ratio_grid === :fraction
        end

        # Delta-u PST (11th column): the mechanical grid is the
        # additional-voltage amplitude, the shift angle follows via atan
        pathdu = joinpath(dir, "case_taps_du.m")
        write(pathdu, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => "2 0 0 0 0 0 -10 10 -2 90 0.01;"))
        netdu = SparlectraAdapters.createNetFromMatPowerFile(filename = pathdu)
        bdu = netdu.branchVec[2]
        @test bdu.has_phase_tap && !bdu.has_ratio_tap
        @test bdu.phase_du_step == 0.01
        @test bdu.tap_est_alpha_deg == 90.0
        # live polar position from the cascade at r2 = -2 * 0.01
        tb = 1.0 * cis(deg2rad(-2.0))
        tl = tb / (1.0 + (-2 * 0.01) * cis(deg2rad(90.0)))
        @test bdu.tap_ratio ≈ abs(tl)
        @test bdu.phase_shift_deg ≈ rad2deg(angle(tl))
        # roundtrip keeps the Delta-u grid and the live position
        pathdu2 = joinpath(dir, "case_taps_du_rt.m")
        SparlectraAdapters.writeMatpowerCasefile(netdu, pathdu2; write_solution = false)
        netdu2 = SparlectraAdapters.createNetFromMatPowerFile(filename = pathdu2)
        @test netdu2.branchVec[2].phase_du_step == 0.01
        @test netdu2.branchVec[2].tap_ratio ≈ bdu.tap_ratio
        @test netdu2.branchVec[2].phase_shift_deg ≈ bdu.phase_shift_deg
        # a release and a disable keep psi 90; a psi a caller sets to 0 on
        # this 90 model at step -2: the writer splits along 90 and the reader
        # builds 90, so the round trip is exact and the writer gives no psi-0
        # warning
        netdc = SparlectraAdapters.createNetFromMatPowerFile(filename = pathdu)
        Sparlectra.setTapEstimation!(netdc; trafo = 2, mode = :pst, alpha_deg = 90.0)
        Sparlectra.setTapEstimation!(netdc; trafo = 2, enabled = false)
        @test netdc.branchVec[2].tap_est_alpha_deg == 90.0
        netdc.branchVec[2].tap_est_alpha_deg = 0.0
        pathdc = joinpath(dir, "case_taps_du_clr.m")
        @test_logs min_level = Logging.Warn SparlectraAdapters.writeMatpowerCasefile(netdc, pathdc; write_solution = false)
        bdc = SparlectraAdapters.createNetFromMatPowerFile(filename = pathdc).branchVec[2]
        @test (bdc.phase_du_step, bdc.tap_est_alpha_deg) == (0.01, 90.0)
        @test bdc.tap_ratio ≈ bdu.tap_ratio
        @test bdc.phase_shift_deg ≈ bdu.phase_shift_deg
        # SCF with alpha_deg 0 stated for this changer: 0 means 0, a Delta-u
        # changer in phase with the voltage. Hand calculation: step -2 of
        # 0.01 at psi 0 gives t = cis(-2 deg) / (1 - 0.02). The SCF writer
        # gives step -2 and alpha_deg 0 back. Until 0.60.0 the import built
        # the model along 90 and stored 0, and the writer wrote step 0. A
        # missing alpha_deg key still reads as 90, as in the shipped cases.
        scfdu = read(exportSCF(netdu; file = joinpath(dir, "case_taps_du.scf.json")), String)
        @test count(r"\"alpha_deg\":\s*90\.0", scfdu) == 1
        scfdu0 = joinpath(dir, "case_taps_du_0.scf.json")
        write(scfdu0, replace(scfdu, r"\"alpha_deg\":\s*90\.0" => "\"alpha_deg\": 0.0"))
        netdu0 = importSCF(scfdu0)
        bdu0 = only(b for b in netdu0.branchVec if b.has_phase_tap && b.phase_du_step > 0.0)
        tl0 = cis(deg2rad(-2.0)) / (1.0 - 0.02)
        @test bdu0.tap_est_alpha_deg == 0.0
        @test bdu0.tap_ratio ≈ abs(tl0)
        @test bdu0.phase_shift_deg ≈ rad2deg(angle(tl0))
        tcdu0 = Sparlectra.net_to_scf(netdu0)["sparlectra"]["components"]["tap_changer"]
        cdu0 = only(c for t in tcdu0 for c in t["controllers"] if c["index"] == 2)
        @test (Int(cdu0["pos"]), cdu0["alpha_deg"]) == (-2, 0.0)
        bdu0rt = only(b for b in importSCF(exportSCF(netdu0; file = joinpath(dir, "case_taps_du_0_rt.scf.json"))).branchVec if b.has_phase_tap && b.phase_du_step > 0.0)
        @test (bdu0rt.tap_est_alpha_deg, bdu0rt.phase_du_step) == (0.0, 0.01)
        @test bdu0rt.tap_ratio ≈ bdu0.tap_ratio
        @test bdu0rt.phase_shift_deg ≈ bdu0.phase_shift_deg
        # MATPOWER reads psi 0 as 90 and cannot carry this changer: the
        # writer refuses it instead of writing step 0
        @test_throws ArgumentError SparlectraAdapters.writeMatpowerCasefile(netdu0, joinpath(dir, "case_taps_du_0.m"); write_solution = false)
        scfdum = joinpath(dir, "case_taps_du_nokey.scf.json")
        write(scfdum, replace(scfdu, r"\"alpha_deg\":\s*90\.0,\s*" => ""))
        bdum = only(b for b in importSCF(scfdum).branchVec if b.has_phase_tap && b.phase_du_step > 0.0)
        @test bdum.tap_est_alpha_deg == 90.0
        @test bdum.tap_ratio ≈ bdu.tap_ratio
        @test bdum.phase_shift_deg ≈ bdu.phase_shift_deg
        # the same stated 0 at position 0: t is the neutral tap, the MATPOWER
        # writer passes it, but its psi column knows only 0 = not given and
        # the reader builds 90. The writer warns; the direction comes back
        # as 90 (known gap, no format change).
        scfdz = joinpath(dir, "case_taps_du_0_pos0.scf.json")
        rdz = r"\"alpha_deg\":\s*90\.0,(\s*\"index\":\s*2,\s*\"pos\":\s*)-2"
        @test count(rdz, scfdu) == 1
        write(scfdz, replace(scfdu, rdz => s"\"alpha_deg\": 0.0,\g<1>0"))
        netdz = importSCF(scfdz)
        bdz = only(b for b in netdz.branchVec if b.has_phase_tap && b.phase_du_step > 0.0)
        @test bdz.tap_est_alpha_deg == 0.0
        @test bdz.tap_ratio ≈ 1.0 && bdz.phase_shift_deg ≈ -2.0
        pathdz = joinpath(dir, "case_taps_du_0_pos0.m")
        @test_logs (:warn, r"Delta-u changer with psi 0") match_mode = :any SparlectraAdapters.writeMatpowerCasefile(netdz, pathdz; write_solution = false)
        bdz2 = only(b for b in SparlectraAdapters.createNetFromMatPowerFile(filename = pathdz).branchVec if b.has_phase_tap && b.phase_du_step > 0.0)
        @test bdz2.tap_est_alpha_deg == 90.0
        @test bdz2.tap_ratio ≈ bdz.tap_ratio
        @test bdz2.phase_shift_deg ≈ bdz.phase_shift_deg
        # a degree-form phase changer as the CGMES import leaves it: psi
        # not set, tap_est_alpha_deg at the constructor 0 (_setPhaseTapRange!
        # does not touch it), which is also what a stated SCF alpha_deg 0
        # stores. The SCF writer writes the degree form with alpha_deg 0 and
        # the reader keeps kind, neutral shift, positions and the 0. MATPOWER
        # writes psi 0 and the reader builds 90, so the changer comes back
        # declared (known gap until S5).
        netg = SparlectraAdapters.createNetFromMatPowerFile(filename = path)
        bg = netg.branchVec[2]
        bg.tap_est_alpha_deg = 0.0
        tcg = only(c for t in Sparlectra.net_to_scf(netg)["sparlectra"]["components"]["tap_changer"] for c in t["controllers"] if c["index"] == 2)
        @test (tcg["alpha_deg"], tcg["step_deg"], Int(tcg["pos"]), Int(tcg["pos_min"]), Int(tcg["pos_max"]), haskey(tcg, "step")) == (0.0, 0.5, -2, -10, 10, false)
        bg2 = only(b for b in importSCF(exportSCF(netg; file = joinpath(dir, "case_taps_deg0.scf.json"))).branchVec if b.has_phase_tap && b.ratio != 0.0 && b.phase_step_deg == 0.5)
        @test (bg2.phase_du_step, bg2.tap_est_alpha_deg, bg2.angle) == (0.0, 0.0, -2.0)
        @test bg2.phase_shift_deg ≈ -3.0
        @test bg2.phase_min_deg ≈ -5.0 && bg2.phase_max_deg ≈ 5.0
        pathg = joinpath(dir, "case_taps_deg0.m")
        SparlectraAdapters.writeMatpowerCasefile(netg, pathg; write_solution = false)
        bg3 = SparlectraAdapters.createNetFromMatPowerFile(filename = pathg).branchVec[2]
        @test (bg3.phase_step_deg, bg3.angle, bg3.tap_est_alpha_deg) == (0.5, -2.0, 90.0)
        @test bg3.phase_shift_deg ≈ -3.0
        # both phase grids at once are contradictory nameplate data
        badgrid = joinpath(dir, "case_taps_badgrid.m")
        write(badgrid, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => "2 0 0 0 0 0.5 -10 10 -2 90 0.01;"))
        @test_throws ArgumentError SparlectraAdapters.createNetFromMatPowerFile(filename = badgrid)

        # ratio changer plus Delta-u changer on one branch: the Delta-u factor
        # divides the LIVE ratio. Hand calculation: ratio step 2 of 2.5 %
        # gives 1 / 1.05, Delta-u step -10 of 0.01 at psi 90 gives 1 - 0.1j,
        # so t = (1 / 1.05) * cis(-2 deg) / (1 - 0.1j). Until 0.60.0 the
        # import built t on the neutral ratio 1 and lost the ratio position;
        # the writers and the generator read both positions from t as if the
        # branch had one changer (the SCF writer gave Delta-u step -11).
        pathpair = joinpath(dir, "case_taps_pair.m")
        write(pathpair, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => "2 0.025 -2 2 2 0 -10 10 -10 90 0.01;"))
        netp = SparlectraAdapters.createNetFromMatPowerFile(filename = pathpair)
        bp = netp.branchVec[2]
        tpair = (1.0 / 1.05) * cis(deg2rad(-2.0)) / (1.0 - 0.1im)
        @test bp.has_ratio_tap && bp.has_phase_tap
        @test bp.tap_ratio ≈ abs(tpair)
        @test bp.phase_shift_deg ≈ rad2deg(angle(tpair))
        # MATPOWER writer: both positions in their own columns, reimport
        # gives the same branch tap
        pathpair2 = joinpath(dir, "case_taps_pair_rt.m")
        SparlectraAdapters.writeMatpowerCasefile(netp, pathpair2; write_solution = false)
        tcp = SparlectraAdapters._matpower_sparlectra_tap_changers(SparlectraAdapters.MatpowerIO.read_case(pathpair2))
        rowp = only(r for r in eachrow(tcp) if r[1] == 2.0)
        @test rowp[5] ≈ 2.0 && rowp[9] ≈ -10.0
        netp2 = SparlectraAdapters.createNetFromMatPowerFile(filename = pathpair2)
        @test netp2.branchVec[2].tap_ratio ≈ bp.tap_ratio
        @test netp2.branchVec[2].phase_shift_deg ≈ bp.phase_shift_deg
        # SCF writer: controller 1 at position 2, controller 2 at -10, and
        # the reimport gives the same branch tap
        tcs = Sparlectra.net_to_scf(netp)["sparlectra"]["components"]["tap_changer"]
        ctrl = only(t["controllers"] for t in tcs if length(t["controllers"]) == 2)
        @test sort([(Int(c["index"]), Int(c["pos"])) for c in ctrl]) == [(1, 2), (2, -10)]
        netp3 = importSCF(exportSCF(netp; file = joinpath(dir, "case_taps_pair.scf.json")))
        bp3 = only(b for b in netp3.branchVec if b.has_ratio_tap && b.has_phase_tap)
        @test bp3.tap_ratio ≈ bp.tap_ratio
        @test bp3.phase_shift_deg ≈ bp.phase_shift_deg
        # SE generator: one ratio step down on both transformers. The pair
        # keeps its Delta-u position. Truth: the same net with branch 1 at
        # ratio 1 (step 0) and branch 2 at t = (1 / 1.025) * cis(-2 deg) /
        # (1 - 0.1j), set by hand; the branch flows have to agree.
        gen = SparlectraApp._se_generate_measurement_set(pathpair, joinpath(dir, "pair.measurements.csv"), SparlectraApp.MeasurementGeneratorOptions(; noise = false, gross_k = 0.0, tap_steps = -1.0, tap_count = 2, include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.0))
        nett = SparlectraAdapters.createNetFromMatPowerFile(filename = pathpair)
        tgen = (1.0 / 1.025) * cis(deg2rad(-2.0)) / (1.0 - 0.1im)
        nett.branchVec[1].tap_ratio = 1.0
        nett.branchVec[2].tap_ratio = abs(tgen)
        nett.branchVec[2].phase_shift_deg = rad2deg(angle(tgen))
        _, terr = runpf!(nett, 40, 1e-10, 0)
        @test terr == 0
        tmp = generateMeasurementsFromPF(nett; noise = false)
        for k in (1, 2), typ in (Sparlectra.PflowMeas, Sparlectra.QflowMeas)
          want = only(m.value for m in tmp if m.typ == typ && m.branchIdx == k && m.direction == :from)
          got = only(m.value for m in gen.measurements if m.typ == typ && m.branchIdx == k && m.direction == :from)
          @test isapprox(got, want; atol = 1e-6)
        end
        # psi 180 puts the Delta-u factor on the real axis: the two
        # positions cannot be told apart, so the import refuses the pair
        pathcol = joinpath(dir, "case_taps_pair_180.m")
        write(pathcol, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => "2 0.025 -2 2 1 0 -10 10 -2 180 0.01;"))
        @test_throws ArgumentError SparlectraAdapters.createNetFromMatPowerFile(filename = pathcol)
        # SCF keeps a stated alpha_deg 0 (MATPOWER reads 0 as 90), which is
        # the same collinear pair: the SCF import refuses it as well
        scfpair = read(exportSCF(netp; file = joinpath(dir, "case_taps_pair_a.scf.json")), String)
        scf0 = joinpath(dir, "case_taps_pair_0.scf.json")
        write(scf0, replace(scfpair, r"\"alpha_deg\":\s*90\.0" => "\"alpha_deg\": 0.0"))
        @test_throws ArgumentError importSCF(scf0)
        # setTapEstimation! with enabled = false and mode = :ratio keeps the
        # nameplate psi (30 here), so both writers split the pair at either
        # Delta-u position and the reimport gives the same branch tap. Until
        # 0.60.0 both calls set psi to 0 and the writers refused the pair
        # off Delta-u position 0.
        # A psi a caller sets to 0 is gone. Off Delta-u position 0 no writer
        # can split t without it: both refuse instead of writing positions
        # along psi 0 (SCF) or a guessed 90 (MATPOWER, ratio step 2 and
        # Delta-u step -10 at psi 30 came out as other positions). At
        # Delta-u position 0 the factor is 1, the split is exact and the SCF
        # file with alpha_deg 0 reads back.
        for (dupos, writable) in ((-10, false), (0, true))
          pathclr = joinpath(dir, "case_taps_pair_clr.m")
          write(pathclr, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => "2 0.025 -2 2 2 0 -10 10 $(dupos) 30 0.01;"))
          netc = SparlectraAdapters.createNetFromMatPowerFile(filename = pathclr)
          Sparlectra.setTapEstimation!(netc; trafo = 2, mode = :both, alpha_deg = 30.0)
          Sparlectra.setTapEstimation!(netc; trafo = 2, enabled = false)
          # :ratio is consistent with the branch state only at Delta-u position 0
          dupos == 0 && Sparlectra.setTapEstimation!(netc; trafo = 2, mode = :ratio)
          @test netc.branchVec[2].tap_est_alpha_deg == 30.0
          pathkeep = joinpath(dir, "case_taps_pair_keep_rt.m")
          SparlectraAdapters.writeMatpowerCasefile(netc, pathkeep; write_solution = false)
          for bk in (SparlectraAdapters.createNetFromMatPowerFile(filename = pathkeep).branchVec[2], only(b for b in importSCF(exportSCF(netc; file = joinpath(dir, "case_taps_pair_keep.scf.json"))).branchVec if b.has_ratio_tap && b.has_phase_tap))
            @test bk.tap_est_alpha_deg == 30.0
            @test bk.tap_ratio ≈ netc.branchVec[2].tap_ratio
            @test bk.phase_shift_deg ≈ netc.branchVec[2].phase_shift_deg
          end
          netc.branchVec[2].tap_est_alpha_deg = 0.0
          pathclr2 = joinpath(dir, "case_taps_pair_clr_rt.m")
          if writable
            # the psi 0 goes out as not given (90): the writer warns
            @test_logs (:warn, r"Delta-u changer with psi 0") match_mode = :any SparlectraAdapters.writeMatpowerCasefile(netc, pathclr2; write_solution = false)
            rowc = only(r for r in eachrow(SparlectraAdapters._matpower_sparlectra_tap_changers(SparlectraAdapters.MatpowerIO.read_case(pathclr2))) if r[1] == 2.0)
            @test rowc[5] == 2.0 && rowc[9] == 0.0
            netc3 = importSCF(exportSCF(netc; file = joinpath(dir, "case_taps_pair_clr.scf.json")))
            bc3 = only(b for b in netc3.branchVec if b.has_ratio_tap && b.has_phase_tap)
            @test bc3.tap_ratio ≈ netc.branchVec[2].tap_ratio
            @test bc3.phase_shift_deg ≈ netc.branchVec[2].phase_shift_deg
          else
            @test_throws ArgumentError SparlectraAdapters.writeMatpowerCasefile(netc, pathclr2; write_solution = false)
            @test_throws ArgumentError Sparlectra.net_to_scf(netc)
          end
        end
        # a 1.25 % ratio step at either band end: the band ends of the
        # fraction grid carry their own rounding noise (1.999999999999993
        # for +2), so the writer snaps them with the position, else the
        # reimport found the ratio step outside its band
        for (row, pos) in (("2 0.0125 -2 2 2 0 -10 10 -10 90 0.01;", 2.0), ("2 0.0125 -1 1 -1 0 -10 10 -10 90 0.01;", -1.0))
          pathend = joinpath(dir, "case_taps_pair_end.m")
          write(pathend, replace(read(path, String), "2 0 0 0 0 0.5 -10 10 -2;" => row))
          nete = SparlectraAdapters.createNetFromMatPowerFile(filename = pathend)
          pathend2 = joinpath(dir, "case_taps_pair_end_rt.m")
          SparlectraAdapters.writeMatpowerCasefile(nete, pathend2; write_solution = false)
          rowe = only(r for r in eachrow(SparlectraAdapters._matpower_sparlectra_tap_changers(SparlectraAdapters.MatpowerIO.read_case(pathend2))) if r[1] == 2.0)
          @test rowe[5] == pos && rowe[9] == -10.0
          nete2 = SparlectraAdapters.createNetFromMatPowerFile(filename = pathend2)
          @test nete2.branchVec[2].tap_ratio ≈ nete.branchVec[2].tap_ratio
          @test nete2.branchVec[2].phase_shift_deg ≈ nete.branchVec[2].phase_shift_deg
        end

        # short rows are zero-padded like MATPOWER optional trailing
        # columns (the phase columns of a pure ratio changer may be
        # omitted); rejections: too many columns, unknown branch, line
        # target, and a current step outside the declared band
        shortr = joinpath(dir, "case_taps_short.m")
        write(shortr, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 1;"))
        nshort = SparlectraAdapters.createNetFromMatPowerFile(filename = shortr)
        @test nshort.branchVec[1].tap_ratio ≈ 1.0 / 1.025
        badc = joinpath(dir, "case_taps_badcols.m")
        write(badc, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 1 0 0 0 0 7 7 7;"))
        @test_throws ArgumentError SparlectraAdapters.MatpowerIO.read_case_m(badc; legacy_compat = false)
        badb = joinpath(dir, "case_taps_badbranch.m")
        write(badb, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "9 0.025 -2 2 1 0 0 0 0;"))
        @test_throws ArgumentError SparlectraAdapters.createNetFromMatPowerFile(filename = badb)
        badl = joinpath(dir, "case_taps_online.m")
        write(badl, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "3 0.025 -2 2 1 0 0 0 0;"))
        @test_throws ArgumentError SparlectraAdapters.createNetFromMatPowerFile(filename = badl)
        bado = joinpath(dir, "case_taps_outofband.m")
        write(bado, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 5 0 0 0 0;"))
        @test_throws ArgumentError SparlectraAdapters.createNetFromMatPowerFile(filename = bado)
        # 13 columns (a neutral ratio without its shift) and a neutral ratio
        # of 0 are rejected
        bad13 = joinpath(dir, "case_taps_13.m")
        write(bad13, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 1 0 0 0 0 0 0 0 1.0;"))
        @test_throws ArgumentError SparlectraAdapters.MatpowerIO.read_case_m(bad13; legacy_compat = false)
        bad0 = joinpath(dir, "case_taps_neutral0.m")
        write(bad0, replace(read(path, String), "1 0.025 -2 2 1 0 0 0 0;" => "1 0.025 -2 2 1 0 0 0 0 0 0 0 0 0;", "2 0 0 0 0 0.5 -10 10 -2;" => "2 0 0 0 0 0.5 -10 10 -2 0 0 0 1.0 -2.0;"))
        @test_throws ArgumentError SparlectraAdapters.MatpowerIO.read_case_m(bad0; legacy_compat = false)

        # #513: TAP/SHIFT carry the ratio and shift in effect, so the rows
        # alone give the Y-bus Sparlectra solves; the PST of branch 2 off
        # neutral (-2 deg neutral, -3 deg in effect) and the Delta-u PST
        # (ratio and shift from the cascade) included
        for (n, p) in ((net, path2), (netdu, pathdu2))
          @test maximum(abs.(Matrix(createYBUS(net = n, sparse = true)) .- _mp_rows_ybus(p))) <= 1e-12
        end
        mp2 = SparlectraAdapters.MatpowerIO.read_case_m(path2; legacy_compat = false)
        @test (mp2.branch[1, 9], mp2.branch[2, 10]) == (b1.tap_ratio, b2.phase_shift_deg)
        @test (mp2.sparlectra.tap_changers[1, 13], mp2.sparlectra.tap_changers[2, 14]) == (1.0, -2.0)

        # sp_case14, transformer Wehrden (branch 17): neutral 1.025, four
        # steps of 0.625 %, 1.0 in effect. The export writes 1.0 as TAP,
        # the neutral and the position into the block
        sp14 = importSCF(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))
        bw = sp14.branchVec[17]
        @test (bw.ratio, bw.tap_ratio) == (1.025, 1.0)
        p14 = joinpath(dir, "sp_case14.m")
        SparlectraAdapters.writeMatpowerCasefile(sp14, p14; write_solution = false)
        Y14 = Matrix(createYBUS(net = sp14, sparse = true))
        @test maximum(abs.(Y14 .- _mp_rows_ybus(p14))) <= 1e-12
        mp14 = SparlectraAdapters.MatpowerIO.read_case_m(p14; legacy_compat = false)
        tc14 = mp14.sparlectra.tap_changers
        w = findfirst(==(17.0), tc14[:, 1])
        @test mp14.branch[17, 9] == 1.0
        @test (tc14[w, 13], round(tc14[w, 5]; digits = 9)) == (1.025, 4.0)
        # the Sparlectra re-import: same neutral, position, band and grid on
        # both readers, the same Y-bus bitwise; the power flow agrees to
        # 1e-12 (not bitwise: the MATPOWER import starts from other values)
        cfg14 = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
        back14 = SparlectraAdapters.createNetFromMatPowerFile(filename = p14)
        conv14 = Sparlectra.build_net(SparlectraAdapters.convert_case(MatpowerAdapter(), SparlectraAdapters.MatpowerIO.read_case(p14), SparlectraAdapters.matpower_adapter_options(cfg14)); config = cfg14)
        # transformer tap fields (the line rows of the SCF and MATPOWER
        # imports differ in fields a line never reads)
        tapfields(n) = [(b.ratio, b.angle, b.tap_ratio, b.phase_shift_deg, b.tap_min, b.tap_max, b.tap_step, b.tap_ratio_grid, b.has_ratio_tap, b.has_phase_tap, b.phase_min_deg, b.phase_max_deg) for b in n.branchVec if b.ratio != 0.0]
        for back in (back14, conv14)
          @test tapfields(back) == tapfields(sp14)
          @test Matrix(createYBUS(net = back, sparse = true)) == Y14
        end
        pf14 = deepcopy(sp14)
        pfb = deepcopy(back14)
        @test runpf!(pf14, 40, 1e-10, 0)[2] == 0
        @test runpf!(pfb, 40, 1e-10, 0)[2] == 0
        @test maximum(abs(a._vm_pu - b._vm_pu) for (a, b) in zip(pf14.nodeVec, pfb.nodeVec)) <= 1e-12
        @test maximum(abs(a._va_deg - b._va_deg) for (a, b) in zip(pf14.nodeVec, pfb.nodeVec)) <= 1e-12

        # TAP edited by hand in a new file: the tap position is kept and the
        # difference is named
        p14ed = joinpath(dir, "sp_case14_edited.m")
        txt14 = read(p14, String)
        txt_ed = replace(txt14, "\t25.0\t0\t0\t1.0\t0.0\t1\t" => "\t25.0\t0\t0\t1.01\t0.0\t1\t")
        @test count("1.01", txt_ed) == count("1.01", txt14) + 1
        write(p14ed, txt_ed)
        ed14 = @test_logs (:warn, r"differ from the ratio and shift of the tap position") match_mode = :any SparlectraAdapters.createNetFromMatPowerFile(filename = p14ed)
        @test ed14.branchVec[17].tap_ratio == 1.0
      end
    end)() end
  end)() end
end
