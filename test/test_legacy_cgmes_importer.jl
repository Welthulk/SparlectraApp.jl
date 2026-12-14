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

# file: test/test_legacy_cgmes_importer.jl
# purpose: legacy profile: the testsets of test/test_cgmes_importer.jl that pin an earlier
#          change (an issue, a bug, a bit-identity or off-path guarantee).
#          They moved here unchanged from test_cgmes_importer.jl; the helpers they use
#          are defined in that file, which the legacy group includes first.
using Sparlectra
using Test

function run_legacy_cgmes_importer_tests()
  # cut from testset: CGMES importer
  (function ()
      store = _cgmes_synth_store()
      # The service legs on in-memory deliveries: the synthetic 3W delivery
      # packed as a ZIP is the healthy case, the synthetic EQ with an absent
      # prerequisite the broken one, and a MATPOWER case covers the non-CGMES
      # rejections (the healthy runs on a checked-in delivery are above).
      # --- self-built deliveries (data/cgmes_demo) --------------------------
      #
      # The three checked-in deliveries are exports of shipped cases, written
      # by tools/gen_cgmes_fixtures.jl: sp_case14 (OLTC voltage controller),
      # sp_case118 (54 machines with asymmetric Q limits, synchronous
      # condensers), sp_casePST (phase-shifting transformer, bus link). Their
      # SV profile is the source's solution with the Q limits of the EQ file,
      # so the profile is the solution of the delivery itself and an import
      # that rebuilds the model reproduces it to the rounding of the files.
      # Every solve below runs with Q limits for the same reason.
      solve_fixture!(net; kwargs...) = runpf!(net, 60, 1e-8, 0; method = :rectangular, qlimits_enabled = true, kwargs...)

      # The framework/API path: a delivery zip as casefile, dispatch by
      # auto-detection, cgmes_import_report.md next to run.log, and the SV comparison
      # artifacts of the default start (auto resolves to sv on a delivery
      # that carries SvVoltage).
      @testset "run_sparlectra_api dispatch on a fixture delivery zip" begin (function ()
        z = _pack_cgmes_fixture_zip("sp_case14")
        out = mktempdir()
        r = run_sparlectra_api(casefile = z, output_dir = out)
        @test r.status == :succeeded
        @test r.metadata["input_format_detected"] == "cgmes"
        @test r.metadata["cgmes_version"] == "2.4.15"
        @test r.metadata["cgmes_buses"] == 14
        @test r.metadata["cgmes_slack_bus"] == "Ostheim_110"
        @test r.metadata["cgmes_messages"] > 0
        @test isfile(joinpath(out, "cgmes_import_report.md"))
        @test !isfile(joinpath(out, "cgmes.log"))
        # the report is a Markdown artifact: the Web UI renders it
        art = only(a for a in collect_sparlectra_api_artifacts(out) if a.name == "cgmes_import_report.md")
        @test art.mime_type == "text/markdown"
        @test r.metadata["cgmes_start_values"] == "sv"
        @test r.metadata["cgmes_sv_compare_status"] == "converged"
        @test r.metadata["cgmes_sv_compare_n"] == 14
        @test r.metadata["cgmes_sv_compare_max_dvm"] < 1e-6
        @test isfile(joinpath(out, "sv_compare.csv"))
        @test isfile(joinpath(out, "sv_compare_flows.csv"))
        @test occursin("CGMES start values: sv (auto: delivery carries SvVoltage for", read(joinpath(out, "run.log"), String))

        # cgmes_import.start_values selects the start state and wins over a
        # hostile power_flow.flatstart; both starts land on the SV solution
        for (mode, hostile_flatstart) in (("flat", "false"), ("sv", "true"))
          out_m = mktempdir()
          cfg_m = joinpath(out_m, "c.yaml")
          write(cfg_m, "config_version: 1\npower_flow:\n  flatstart: " * hostile_flatstart * "\n  tol: 1.0e-10\ncgmes_import:\n  start_values: " * mode * "\n")
          rm_ = run_sparlectra_api(casefile = z, config_file = cfg_m, output_dir = out_m, case_format = :cgmes)
          @test rm_.status == :succeeded
          run_log = read(joinpath(out_m, "run.log"), String)
          @test occursin("CGMES start values: " * mode, run_log)
          @test occursin("overrides: power_flow.flatstart=" * hostile_flatstart, run_log)
          @test rm_.metadata["cgmes_start_values"] == mode
          @test rm_.metadata["cgmes_sv_compare_max_dvm"] < 1e-6
          sv_rows = run_csv(joinpath(out_m, "sv_compare.csv"))
          @test sv_rows.header == ["bus", "vm_pu", "sv_vm_pu", "dvm", "va_deg", "sv_va_deg", "dva", "dva_aligned"]
          @test length(sv_rows.rows) == 14
        end

        # under auto, power_flow.flatstart asks for the flat start although the
        # delivery carries SvVoltage (the Settings page offers that one switch)
        out_a = mktempdir()
        cfg_a = joinpath(out_a, "c.yaml")
        write(cfg_a, "config_version: 1\npower_flow:\n  flatstart: true\n")
        ra = run_sparlectra_api(casefile = z, config_file = cfg_a, output_dir = out_a, case_format = :cgmes)
        @test ra.status == :succeeded
        @test ra.metadata["cgmes_start_values"] == "flat"
        @test occursin("CGMES start values: flat (auto: power_flow.flatstart asks for the flat start)", read(joinpath(out_a, "run.log"), String))

        # the report survives a failed solve: it is written right after the
        # import, not after the power flow (one flat-start iteration cannot
        # reach 1e-14; rescue off, because the rescue ladder's alternate start
        # is the delivery's SV, an exact solution that would converge at once
        # since the projection keeps a seed closer than its DC start, 0.20.4)
        out_f = mktempdir()
        cfg_f = joinpath(out_f, "c.yaml")
        write(cfg_f, "config_version: 1\npower_flow:\n  max_iter: 1\n  tol: 1.0e-14\n  rescue: false\ncgmes_import:\n  start_values: flat\n")
        rf = run_sparlectra_api(casefile = z, config_file = cfg_f, output_dir = out_f)
        @test rf.status != :succeeded
        @test startswith(cgmes_report_plain(out_f), "CGMES import report\n")
      end)() end

      # The Web UI "Analyze import" and "Short circuit" buttons on the
      # fixtures, which carry what their source cases carry. sp_case14 comes
      # from a case file with the feeder of its external grid: the delivery
      # has the feeder's short-circuit currents, the two machines have no
      # data and are flagged. sp_casePST comes from a case without any source
      # data: nothing an impedance could come from, the button is not offered
      # and the run refuses. With a rated power on its machines the table is
      # complete on the default reactance and the run ends with a warning.
      @testset "import_analysis_mode and short_circuit_mode service runs on a fixture" begin (function ()
        root = mktempdir()
        cfg = joinpath(root, "c.yaml")
        write(cfg, "config_version: 1\npower_flow:\n  max_iter: 40\n")
        z = _pack_cgmes_fixture_zip("sp_case14")

        ia = start_powerflow_run(Dict("casefile" => z, "config_file" => cfg, "output_root" => root, "import_analysis_mode" => true))
        @test ia["success"] === true
        @test ia["metadata"]["run_mode"] == "import_analysis"
        @test ia["metadata"]["import_analysis_missing_dependencies"] == 0
        report = read(joinpath(root, ia["run_id"], "import_analysis.txt"), String)
        @test occursin("Supplied models:", report)
        @test occursin("Verdict:", report)

        @test !SparlectraApp._webui_case_has_short_circuit_data(cgmes_fixture_dir("sp_casePST"))
        refused = start_powerflow_run(Dict("casefile" => _pack_cgmes_fixture_zip("sp_casePST"), "config_file" => cfg, "output_root" => root, "short_circuit_mode" => true))
        @test refused["status"] == "failed"
        @test refused["reason"] == "short_circuit_data_missing"
        @test occursin("rated power", refused["message"])
        rated_dir = mktempdir()
        for f in readdir(cgmes_fixture_dir("sp_casePST"); join = true)
          text = read(f, String)
          occursin("_EQ", basename(f)) && (text = replace(text, "  </cim:SynchronousMachine>" => "    <cim:RotatingMachine.ratedS>100</cim:RotatingMachine.ratedS>\n  </cim:SynchronousMachine>"))
          write(joinpath(rated_dir, basename(f)), text)
        end
        @test SparlectraApp._webui_case_has_short_circuit_data(rated_dir)
        rated_zip = joinpath(mktempdir(), "sp_casePST_rated_CGMES.zip")
        ZipArchives.ZipWriter(rated_zip) do w
          for f in sort(readdir(rated_dir; join = true))
            ZipArchives.zip_newfile(w, basename(f))
            write(w, read(f))
          end
        end
        # the engine's warnings about substituted defaults belong to the
        # result: the service writes them into run.log, none reaches the
        # console (an empty list of expected warnings fails on any)
        on_defaults = run_with_expected_warnings(() -> start_powerflow_run(Dict("casefile" => rated_zip, "config_file" => cfg, "output_root" => root, "short_circuit_mode" => true)), String[])
        on_defaults_log = read(joinpath(on_defaults["output_dir"], "run.log"), String)
        @test occursin("Substituted defaults:", on_defaults_log)
        @test occursin("has no usable x''_d", on_defaults_log)
        @test on_defaults["success"] === true
        @test on_defaults["status"] == "warning"
        @test on_defaults["reason"] == "short_circuit_defaults_only"
        # sp_case14: the feeder of the source case is in the delivery
        @test SparlectraApp._webui_case_has_short_circuit_data(cgmes_fixture_dir("sp_case14"))
        @test occursin("ExternalNetworkInjection.maxInitialSymShCCurrent", read(joinpath(cgmes_fixture_dir("sp_case14"), "sp_case14_EQ.xml"), String))
        sc = run_with_expected_warnings(() -> start_powerflow_run(Dict("casefile" => z, "config_file" => cfg, "output_root" => root, "short_circuit_mode" => true)), String[])
        sc_log = read(joinpath(sc["output_dir"], "run.log"), String)
        # the delivery carries the maximum active power of its units
        # (GeneratingUnit.maxOperatingP), the default stands on it
        @test all(text -> occursin(text, sc_log), ("Substituted defaults:", "default 0.2 pu on its maximum active power 50.0 MW", "default 0.2 pu on its maximum active power 35.0 MW"))
        @test sc["success"] === true
        # one source with data, two without: a warning that says so
        @test sc["status"] == "warning"
        @test sc["reason"] == "short_circuit_partial_defaults"
        @test sc["metadata"]["sc_sources"] == 3 && sc["metadata"]["sc_sources_with_data"] == 1
        @test sc["metadata"]["run_mode"] == "short_circuit"
        @test sc["metadata"]["sc_case_rows"] == 14
        @test sc["metadata"]["sc_flagged_rows"] == 14
        @test sc["metadata"]["sc_max_ik_kA"] > 0.0
        rid = sc["run_id"]
        max_rows = run_csv(joinpath(root, rid, "short_circuit_max.csv"))
        @test max_rows.header == ["bus", "vn_kV", "island", "status", "c", "zk_ohm", "rx_ratio", "ik_kA", "sk_MVA", "kappa", "ip_kA", "flagged", "reasons", "lower_bound"]
        @test length(max_rows.rows) == 14
        @test all(occursin("true", row[12]) for row in max_rows.rows)
        # the delivery and the case file it was written from give the same
        # currents: the reference values of the case file hold here as well
        case_reference = Sparlectra.scf_json_parse(read(joinpath(@__DIR__, "fixtures", "demo_cases", "sp_case14.json"), String))["short_circuit"]
        for (bus, reference) in case_reference
          row = only(r for r in max_rows.rows if first(r) == bus)
          @test isapprox(max_rows.number(row[8]), reference["ik_kA"]; atol = 1e-4)
        end
        @test isfile(joinpath(root, rid, "short_circuit_min.csv"))
        run_log = read(joinpath(root, rid, "run.log"), String)
        @test occursin("Short-circuit run", run_log)
        @test occursin("SynchronousMachine", run_log)
      end)() end

  end)()
  return true
end
