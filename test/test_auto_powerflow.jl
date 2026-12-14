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

# file: test/test_auto_powerflow.jl
# purpose: automatic power-flow mode: feature extraction on the four case
#          classes, ordered-rule decision engine, step-control exclusion,
#          escalation ladder with cap and skip reasons, Q-limit dimension,
#          hint generator ids, precedence, DC fallback, startup hint

function _autopf_features(f) # synthetic AutoPfFeatures with defaults
  d = Dict{Symbol,Any}(
    :n_bus => 100, :n_branch => 120, :n_ac_islands => 1, :rx_median => 0.3,
    :rx_p90 => 0.6, :share_r_gt_x => 0.1, :n_phase_shifters => 0, :n_pv => 20,
    :pv_share => 0.2, :n_q_zero_range => 0, :n_q_narrow_range => 0,
    :n_gen_with_q_limits => 10, :share_pv_with_limits => 1.0,
    :has_start_profile => false, :start_profile_plausible => false,
    :n_voltage_levels => 2,
  )
  merge!(d, Dict{Symbol,Any}(pairs(f)))
  return Sparlectra.AutoPfFeatures((d[k] for k in fieldnames(Sparlectra.AutoPfFeatures))...)
end

# a produced option set must never activate merit and trust-region together
# (transitive exclusion through autodamp is a validation error)
function _autopf_step_control_ok(options::AbstractDict)
  merit = get(options, "power_flow.merit.enabled", false) === true
  trust = get(options, "power_flow.trust_region.enabled", false) === true
  auto = get(options, "power_flow.autodamp", false) === true
  return !(merit && trust) && (!merit || auto) && !(trust && auto)
end

# The same exclusion rules as _autopf_step_control_ok, but on a PowerFlowConfig
# instead of an option dict: the escalation ladder hands configs around, not
# dicts, so the invariant has to be checkable on both sides.
function _autopf_config_step_control_ok(pf)
  merit = pf.merit.enabled
  trust = pf.trust_region.enabled
  return !(merit && trust) && (!merit || pf.autodamp) && !(trust && pf.autodamp)
end

function run_auto_powerflow_tests()

  @testset "escalation ladder, cap, precedence, service artifacts" begin (function ()
    # load_fixture_net: the shipped sp_case14 replaces the downloaded
    # case14. Its start_state converges in one iteration, so the forced
    # non-convergence adds the user flatstart override (which the auto
    # mode must respect anyway); warmup_casePST is unusable here because
    # its hard_case profile hits the ladder stage-combination finding
    # recorded in the report (merit left on while autodamp is switched
    # off)
    case = abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))
    # forced non-convergence (user-set max_iter and tol survive every
    # stage) runs the ladder to its cap with honest skip reasons. Since
    # AnalyticLoadFlow 0.9.15 the APSLF seed of stage L6 is good enough
    # for a one-iteration Newton finish, so max_iter alone no longer
    # forces the failure; the unreachable tolerance does.
    cfg = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true, overrides = Dict{String,Any}("power_flow" => Dict{String,Any}("mode" => "auto", "max_iter" => 1, "flatstart" => true, "tol" => 1e-15)))
    r = run_sparlectra(casefile = case, config = cfg)
    @test !r.final_converged
    rec = Sparlectra.auto_pf_record(r.net)
    @test rec !== nothing
    stages = [a.stage for a in rec.attempts]
    @test stages[1] === :base
    @test :L1_step_control in stages
    @test count(a -> !isempty(a.solver) && a.stage !== :base, rec.attempts) <= Sparlectra.AUTO_PF_THRESHOLDS.escalation_max_stages
    l1 = rec.attempts[findfirst(a -> a.stage === :L1_step_control, rec.attempts)]
    @test any(c -> occursin("merit", c) || occursin("trust_region", c) || occursin("autodamp", c), l1.changed)
    l5 = rec.attempts[findfirst(a -> a.stage === :L5_qlimit_mode, rec.attempts)]
    @test isempty(l5.solver) && l5.qlimit_evidence.skipped == "skipped_no_qlimit_evidence"
    # tolerance is untouched by every stage (the user value survives)
    @test cfg.powerflow.tol == 1e-15
    # every attempt names the solver-internal rescue strategy that
    # converged inside it (:none here: nothing converges at 1e-15)
    @test all(a -> get(pairs(a), :rescue_strategy, missing) === :none, rec.attempts)
    # a stale rescue marker in the profile is cleared before every
    # attempt (no strategy is attributed to a stage that did not use it)
    stale = Dict{Symbol,Any}(:ac_rescue_strategy => :settled_qlimits)
    r_stale = redirect_stdout(devnull) do
      run_sparlectra(casefile = case, config = cfg, performance_profile = stale)
    end
    @test all(a -> a.rescue_strategy === :none, Sparlectra.auto_pf_record(r_stale.net).attempts)
    # the decision log names the rescue strategy that converged inside a
    # stage (the stage's own settings did not), and the final line too
    rec_rescue = (; rec..., attempts = [(; rec.attempts[1]..., converged = true, rescue_strategy = :settled_qlimits)], final_strategy = :settled_qlimits, converged = true)
    mktempdir() do dir
      log = joinpath(dir, "auto_mode_decision.log")
      Sparlectra._write_auto_mode_decision_log(log, rec_rescue)
      text = read(log, String)
      @test occursin("through the rescue strategy 'settled_qlimits'", text)
      @test occursin("rescue strategy: settled_qlimits", text)
    end
    # precedence: the user's explicit key survives and the conflict is logged
    cfg2 = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true, overrides = Dict{String,Any}("power_flow" => Dict{String,Any}("mode" => "auto", "autodamp" => false)))
    r2 = run_sparlectra(casefile = case, config = cfg2)
    rec2 = Sparlectra.auto_pf_record(r2.net)
    @test any(c -> startswith(c, "power_flow.autodamp"), rec2.conflicts)
    # service path: metadata mirror plus the decision-log artifact
    root = mktempdir()
    rs = start_powerflow_run(Dict{String,Any}("casefile" => case, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root, "config_overrides" => Dict{String,Any}("power_flow.mode" => "auto")))
    @test rs["status"] == "succeeded"
    @test rs["metadata"]["auto_mode_enabled"] === true
    @test haskey(rs["metadata"], "auto_profile")
    @test haskey(rs["metadata"], "auto_final_solver")
    # the converging strategy inside the final stage: none on a run the
    # stage's own solve finished (0.20.5)
    @test rs["metadata"]["auto_final_strategy"] == "none"
    logp = joinpath(rs["output_dir"], "auto_mode_decision.log")
    @test isfile(logp)
    logtxt = read(logp, String)
    @test occursin("selected profile", logtxt)
    @test occursin("attempts:", logtxt)
    # conflict text reaches the artifact too
    rs2 = start_powerflow_run(Dict{String,Any}("casefile" => case, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root, "config_overrides" => Dict{String,Any}("power_flow.mode" => "auto", "power_flow.autodamp" => false)))
    @test occursin("kept at the user value", read(joinpath(rs2["output_dir"], "auto_mode_decision.log"), String))
    # manual runs only carry the disabled flag
    rman = start_powerflow_run(Dict{String,Any}("casefile" => case, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root))
    @test rman["metadata"]["auto_mode_enabled"] === false
    @test !haskey(rman["metadata"], "auto_profile")
  end)() end

  @testset "startup latency hint: once, suppressible, flavor-gated" begin (function ()
    cfg = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
    if SparlectraApp.webui_runtime_flavor().kind === :native
      Sparlectra._STARTUP_LATENCY_HINT_SHOWN[] = false
      @test_logs (:info, r"First run in a fresh Julia process") Sparlectra._maybe_print_startup_latency_hint(cfg)
      # second call in the same process stays silent
      @test_logs Sparlectra._maybe_print_startup_latency_hint(cfg)
      # suppression key silences the first call too
      Sparlectra._STARTUP_LATENCY_HINT_SHOWN[] = false
      cfg_off = Sparlectra.load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true, overrides = Dict{String,Any}("output" => Dict{String,Any}("startup_latency_hint" => false)))
      @test_logs Sparlectra._maybe_print_startup_latency_hint(cfg_off)
    else
      println("      auto_powerflow: startup-hint print path SKIPPED (session runs from sysimage/app); covering the gate only")
      Sparlectra._STARTUP_LATENCY_HINT_SHOWN[] = false
      @test_logs Sparlectra._maybe_print_startup_latency_hint(cfg)
    end
    Sparlectra._STARTUP_LATENCY_HINT_SHOWN[] = true
  end)() end

  return nothing
end

function run_auto_powerflow_ladder_tests()

    @testset "DC fallback: honest labeling, off by default" begin (function ()
      # the service path cannot override power_flow.flatstart (not a GUI
      # key), so forcing real flat-start non-convergence at max_iter=1
      # (plus an unreachable tol, see above) needs a start_state-free copy
      # of the shipped case
      case = joinpath(mktempdir(), "sp_case14_flat.scf.json")
      raw = Sparlectra.scf_json_parse(read(abspath(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json")), String))
      delete!(raw["sparlectra"], "start_state")
      write(case, Sparlectra.scf_json_string(raw))
      root = mktempdir()
      # enabled: the ladder ends in the labeled DC approximation
      rdc = start_powerflow_run(Dict{String,Any}("casefile" => case, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root, "config_overrides" => Dict{String,Any}("power_flow.mode" => "auto", "power_flow.max_iter" => 1, "power_flow.tol" => 1e-15, "power_flow.dc.fallback" => true)))
      @test rdc["status"] != "succeeded"
      @test rdc["converged"] === false
      @test rdc["metadata"]["dc_fallback_solution"] === true
      @test occursin("DC fallback", rdc["message"])
      # default: clean failure without a DC result
      rnf = start_powerflow_run(Dict{String,Any}("casefile" => case, "config_file" => Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, "output_root" => root, "config_overrides" => Dict{String,Any}("power_flow.mode" => "auto", "power_flow.max_iter" => 1, "power_flow.tol" => 1e-15)))
      @test rnf["metadata"]["dc_fallback_solution"] === false
      @test occursin("skipped_dc_fallback_disabled", read(joinpath(rnf["output_dir"], "auto_mode_decision.log"), String))
    end)() end

  return true
end
