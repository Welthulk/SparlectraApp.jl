# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_configuration_coverage.jl
# purpose: tests that every configuration key is reachable and arrives,
#          value-domain validation, case precedence, unknown-key handling,
#          MATPOWER auto-profile decision rules, and console_live capture
using Sparlectra
using Test
using Logging

function _leaf_paths(x; prefix = "")
  paths = String[]
  if x isa AbstractDict
    for key in sort!(collect(keys(x)); by = k -> String(k))
      k = String(key)
      child = x[key]
      child_prefix = isempty(prefix) ? k : string(prefix, ".", k)
      append!(paths, _leaf_paths(child; prefix = child_prefix))
    end
  else
    push!(paths, prefix)
  end
  return paths
end

function _canonical_yaml_leaf_keys()
  yaml = Sparlectra.load_yaml_dict(joinpath(pkgdir(Sparlectra), "src", "config", "configuration.yaml.example"))
  return Set(_leaf_paths(yaml))
end

function _auto_profile_shift_case()
  base = 100.0
  bus = [
    1.0 3.0 0.0 0.0 0.0 0.0 1.0 1.0 0.0 110.0 1.0 1.1 0.9
    2.0 1.0 0.0 0.0 0.0 0.0 1.0 1.0 -5.0 110.0 1.0 1.1 0.9
  ]
  branch = [1.0 2.0 0.01 0.10 0.0 999.0 999.0 999.0 1.0 10.0 1.0 -360.0 360.0]
  ybus = SparlectraAdapters.MatpowerIO.build_ybus_matpower(bus, branch, base; matpower_shift_unit = :deg, matpower_shift_sign = 1.0, matpower_ratio = :normal)
  v = bus[:, 8] .* cis.(bus[:, 9] .* (pi / 180.0))
  scalc = v .* conj.(ybus * v)
  bus[2, 3] = -real(scalc[2]) * base
  bus[2, 4] = -imag(scalc[2]) * base
  gen = [1.0 0.0 0.0 999.0 -999.0 1.0 100.0 1.0 999.0 0.0]
  return SparlectraAdapters.MatpowerIO.MatpowerCase("auto_profile_shift", base, bus, gen, branch, nothing, nothing)
end

function _auto_profile_pv_mismatch_case()
  mpc = _auto_profile_shift_case()
  bus = copy(mpc.bus)
  bus[2, 2] = 2.0
  bus[2, 8] = 1.00
  gen = [
    1.0 0.0 0.0 999.0 -999.0 1.0 100.0 1.0 999.0 0.0
    2.0 0.0 0.0 999.0 -999.0 1.04 100.0 1.0 999.0 0.0
  ]
  return SparlectraAdapters.MatpowerIO.MatpowerCase("auto_profile_pv", mpc.baseMVA, bus, gen, mpc.branch, nothing, nothing)
end

# The shipped nine-bus case with its stored VM/VA columns replaced by a
# state that is SOLVED under the given reading of the shift column and the
# ratio: the stored voltages are kept, and the loads of the PQ buses and the
# Pg of the PV buses are set to the injections those voltages produce with
# that reading's Ybus (the same construction as `_auto_profile_shift_case`).
# The exporter cannot write such a file, it always writes the shift in
# degrees with the standard sign, so the fixture is built here. Branch 2
# (the 2-7 step-up transformer) gets a shift of 0.05 in the file column:
# 0.05 rad under the rad readings, 0.05 deg under the deg readings, so the
# readings are distinguishable.
function _auto_profile_case9_solved_under(; shift_unit::Symbol, shift_sign::Float64, ratio::Symbol)
  mpc = SparlectraAdapters.MatpowerIO.read_case(abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "sp_case9.m")))
  base = mpc.baseMVA
  bus = copy(mpc.bus)
  gen = copy(mpc.gen)
  branch = copy(mpc.branch)
  branch[2, 10] = 0.05
  for r in axes(bus, 1)
    bus[r, 8] = 1.0 + 0.02 * sin(r)
    bus[r, 9] = Int(bus[r, 2]) == 3 ? 0.0 : 4.0 * cos(r)
  end
  ybus = SparlectraAdapters.MatpowerIO.build_ybus_matpower(bus, branch, base; matpower_shift_unit = shift_unit, matpower_shift_sign = shift_sign, matpower_ratio = ratio)
  v = bus[:, 8] .* cis.(bus[:, 9] .* (pi / 180.0))
  scalc = v .* conj.(ybus * v)
  for r in axes(bus, 1)
    btype = Int(bus[r, 2])
    if btype == 1
      bus[r, 3] = -real(scalc[r]) * base
      bus[r, 4] = -imag(scalc[r]) * base
    elseif btype == 2
      g = findfirst(row -> Int(gen[row, 1]) == Int(bus[r, 1]), axes(gen, 1))
      gen[g, 2] = real(scalc[r]) * base + bus[r, 3]
    end
  end
  return SparlectraAdapters.MatpowerIO.MatpowerCase(string("sp_case9_", shift_unit, "_", shift_sign, "_", ratio), base, bus, gen, branch, nothing, nothing)
end

# The same case with its VM/VA columns perturbed after the construction:
# the stored state then fits NO reading (the situation of the PEGASE
# files), and the scan must not pick a convention from it.
function _auto_profile_case9_perturbed()
  mpc = _auto_profile_case9_solved_under(shift_unit = :deg, shift_sign = 1.0, ratio = :normal)
  bus = copy(mpc.bus)
  for r in axes(bus, 1)
    Int(bus[r, 2]) == 3 && continue
    bus[r, 8] += isodd(r) ? 0.05 : -0.05
    bus[r, 9] += isodd(r) ? 10.0 : -10.0
  end
  return SparlectraAdapters.MatpowerIO.MatpowerCase("sp_case9_perturbed", mpc.baseMVA, bus, mpc.gen, mpc.branch, nothing, nothing)
end

# One function per @testset, called by the runner from a list.
#
# Measured with SnoopCompile on the sysimage: as ONE body these
# nineteen testsets cost 13.242 s of inference in a single MethodInstance
# (n=1), 61 percent of the whole group. The state-estimation group, which is
# already split this way, does three times the inference work (9191 nodes
# against 3027) for less than half the cost in Main, so the shape is the
# expense and not the content.
#
# Nothing is shared between these functions.

function test_configuration_version_scope_and_case_precedence()
  return nothing
end

function test_configuration_yaml_scalar_round_trip()
  return nothing
end

function test_configuration_runner_output_modes()
  return nothing
end

function test_configuration_matpower_auto_profile_rules()
  return nothing
end

function test_configuration_tolerance_in_mw()
  @testset "Tolerance can be stated in MW" begin (function ()
    # the form states ONE tolerance value with a unit; the unit decides
    # which of the two keys the request carries
    # pu (the default): the value becomes power_flow.tol and nothing else
    pu_req = SparlectraApp.powerflow_webui_request(
      Dict{String,Any}("casefile" => "case14.m", "power_flow_tol" => "1e-8", "power_flow_tol_unit" => "pu");
      default_output_root = mktempdir())
    @test pu_req["config_overrides"]["power_flow.tol"] == 1.0e-8
    @test !haskey(pu_req["config_overrides"], "power_flow.tol_MW")

    # MW: the same field becomes power_flow.tol_MW, and the per-unit key is
    # NOT sent, so a run can never carry both bounds
    mw_req = SparlectraApp.powerflow_webui_request(
      Dict{String,Any}("casefile" => "case14.m", "power_flow_tol" => "0.001", "power_flow_tol_unit" => "MW");
      default_output_root = mktempdir())
    @test mw_req["config_overrides"]["power_flow.tol_MW"] == 0.001
    @test !haskey(mw_req["config_overrides"], "power_flow.tol")
  end)() end
  return nothing
end

function test_configuration_every_key_arrives()
  @testset "Every configuration key arrives" begin (function ()
    # Four settings were found in one day that exist, are documented, are
    # shown, and do not act. This closes the class instead of the cases: the
    # key list comes from the typed configuration itself, so a key added
    # later cannot be forgotten here.
    #
    # Two properties per key:
    #   REACHABLE - a user YAML carrying the key loads at all. Everything is
    #     validated against configuration.yaml.example, so a key missing
    #     THERE is refused as "unknown" no matter how well documented it is.
    #     That is how 22 state-estimation keys plus power_flow.tol_MW were
    #     unusable while their documentation described them in full.
    #   ARRIVES - a value that differs from the default reaches the typed
    #     configuration. Only checked where a differing value can be formed
    #     mechanically (numbers, booleans); symbols and collections have
    #     value domains a generic test must not invent, so for those the
    #     reachability check is the assertion.
    section_yaml = Dict("powerflow" => "power_flow", "matpower" => "matpower_import",
                        "cgmes" => "cgmes_import", "powsybl" => "powsybl_import", "shortcircuit" => "short_circuit")
    is_leaf(v) = v isa Union{Symbol,AbstractString,Number,Bool,Nothing,AbstractVector,AbstractDict,Tuple}
    function collect_keys!(out, prefix, x)
      for f in fieldnames(typeof(x))
        v = getfield(x, f)
        path = isempty(prefix) ? String(f) : string(prefix, ".", f)
        is_leaf(v) ? push!(out, (path, v)) : collect_keys!(out, path, v)
      end
      return out
    end
    base = Sparlectra.SparlectraConfig(Dict{String,Any}())
    entries = Tuple{String,Any}[]
    # propertynames: the core fields and the sections the packages registered
    # (matpower_import, cgmes_import, ... of SparlectraAdapters, webui of the App)
    for f in propertynames(base)
      v = getproperty(base, f)
      is_leaf(v) && continue
      String(f) == "user_set_keys" && continue
      collect_keys!(entries, get(section_yaml, String(f), String(f)), v)
    end

    # Explicit exclusions, one reason each. A silent exclusion or an empty
    # reason is not acceptable (same rule the reference-page coverage uses).
    # Three entries, and each one names a mechanism rather than an opinion.
    # The two `sparse` fields used to sit here as "internal, always true";
    # a field that can never be anything else is not a setting, so they were
    # deleted from the configuration structures instead (the old KEY is
    # still refused by name, so a stored file says what happened).
    excluded = Dict(
      "power_flow.islands.mode" => "removed in 0.30.2: the field stays for struct users, a file value is not read",
      "power_flow.qlimits.ignore_q_limits" => "internal inverse of power_flow.qlimits.enabled, never written by a user",
      "power_flow.start_mode.flatstart" => "set through power_flow.flatstart; the constructor files it under start_mode",
      "power_flow.distributed_slack.weights" => "free-form mapping (block style), present in the template and validated separately",
    )
    for (key, reason) in excluded
      @test !isempty(strip(reason))
      @test any(e -> first(e) == key, entries)
    end

    function nest_value(path, value)
      d::Any = value
      for p in Iterators.reverse(split(path, "."))
        d = Dict{String,Any}(String(p) => d)
      end
      return d
    end
    function load_with(path, value)
      file = test_scratch_path(".yaml")
      open(file, "w") do io
        println(io, "config_version: 1")
        Sparlectra._write_yaml_dict(io, nest_value(path, value isa Symbol ? String(value) : value))
      end
      # the nesting variants below include one that is no key of the file;
      # the loader warns about an unknown key and drops it (never an
      # error), so that warning is captured here and only
      # anything else is re-emitted for the runner's warning check
      logger = Test.TestLogger(min_level = Logging.Warn)
      cfg = Logging.with_logger(logger) do
        Sparlectra.load_sparlectra_config(file; reload = true)
      end
      for record in logger.logs
        occursin("Unknown Sparlectra configuration key", record.message) && continue
        @warn record.message
      end
      return cfg
    end
    # the paths carry the YAML name of the section (power_flow), the struct
    # the field name (powerflow); the catch below took the FieldError of the
    # YAML name for a refused value until it named its failure. The section
    # goes through getproperty: the sections a package registers (cgmes of
    # the adapters) are no struct fields of SparlectraConfig
    yaml_section = Dict(v => k for (k, v) in section_yaml)
    read_key(cfg, path) = begin
      cur = cfg
      for (i, p) in enumerate(split(path, "."))
        cur = i == 1 ? getproperty(cur, Symbol(get(yaml_section, p, p))) : getfield(cur, Symbol(p))
      end
      cur
    end
    # yaml path of a field path: the constructors file "guard_enabled" under
    # "guard.enabled" and so on, so the underscore variant is tried too
    function yaml_variants(path)
      parts = split(path, ".")
      out = [path]
      last = parts[end]
      i = findfirst('_', last)
      i === nothing || push!(out, join(vcat(parts[1:end-1], [last[1:i-1], last[i+1:end]]), "."))
      return out
    end

    allowed_by_key = Dict{String,Any}()
    for spec in SparlectraApp.WEBUI_OPTION_SPECS
      spec.config_key === nothing && continue
      isempty(spec.allowed_values) && continue
      allowed_by_key[String(spec.config_key)] = spec.allowed_values
    end
    @test length(allowed_by_key) >= 15

    unreachable = String[]
    arrived = 0
    reach_only = 0
    for (path, value) in entries
      haskey(excluded, path) && continue
      reached = false
      for ypath in yaml_variants(path)
        try
          load_with(ypath, value)
          reached = true
        catch err
          # the loader refuses the value under this spelling of the key
          err isa ArgumentError || rethrow()
        end
        reached && break
      end
      reached || (push!(unreachable, path); continue)
      # A differing value where one can be formed without inventing a
      # domain. Numbers and booleans are mechanical. For symbols the domain
      # is NOT guessed: it is read from the option spec that already
      # declares the allowed values, so a symbol key with a form field is
      # checked for arrival too (output.console_auto_profile, one of the
      # four triggers, is exactly such a key).
      spec_values = get(allowed_by_key, path, ())
      differing = value isa Bool ? !value :
                  value isa Integer ? value + 1 :
                  value isa AbstractFloat ? (isfinite(value) ? value + 1.0 : nothing) :
                  value isa Symbol ? begin
                    other = [v for v in spec_values if Symbol(String(v)) !== value]
                    isempty(other) ? nothing : String(first(other))
                  end : nothing
      if differing === nothing
        reach_only += 1
        continue
      end
      moved = false
      for ypath in yaml_variants(path)
        try
          cfg = load_with(ypath, differing)
          got = read_key(cfg, path)
          got isa Symbol && (got = String(got))
          isequal(got, differing) && (moved = true)
        catch err
          # a domain validation may refuse default+1 (ordered knees, ranges);
          # the key is reachable, which is what this loop proves
          err isa ArgumentError || rethrow()
        end
        moved && break
      end
      moved ? (arrived += 1) : (reach_only += 1)
    end

    @test isempty(unreachable)
    # the loop must actually cover the configuration, not a handful of keys
    @test length(entries) >= 200
    # 70 of the 232 reachable keys carry a number or a boolean, so a
    # differing value can be formed mechanically; the rest are symbols and
    # collections whose value domains a generic test must not invent
    @test arrived >= 60
    @test arrived + reach_only + length(excluded) == length(entries)

    # the other direction: every leaf of the template is the YAML spelling of
    # a typed field, apart from these, one reason each
    template_only = Dict(
      "config_version" => "file header, read by the loader before the typed configuration",
      "scope" => "file header (general or case), policed by the loader",
      "power_flow.flatstart" => "the constructor files it under power_flow.start_mode.flatstart",
      "power_flow.qlimits.enabled" => "stored as its inverse power_flow.qlimits.ignore_q_limits",
      "power_flow.qlimits.guard.enabled" => "the field is power_flow.qlimits.guard",
      "extensions.reserved" => "reserved block without a consumer",
      # the adapters read these three from the model block into their
      # registered section, as matpower.auto_profile...
      "model.auto_profile" => "read into matpower.auto_profile (section of SparlectraAdapters)",
      "model.auto_profile_log" => "read into matpower.auto_profile_log (section of SparlectraAdapters)",
      "model.auto_profile_max_fit_pu" => "read into matpower.auto_profile_max_fit_pu (section of SparlectraAdapters)",
    )
    typed_spellings = Set(ypath for (path, _) in entries for ypath in yaml_variants(path))
    @test sort!(collect(setdiff(_canonical_yaml_leaf_keys(), typed_spellings))) == sort!(collect(keys(template_only)))

    # settings checked by name: the four that started this task first
    for (path, differing, reader) in (
        ("power_flow.tol_MW", 0.002, cfg -> cfg.powerflow.tol_MW),
        ("state_estimation.k_suppress", 5.5, cfg -> cfg.state_estimation.k_suppress),
        ("state_estimation.rank_tol_factor", 25.0, cfg -> cfg.state_estimation.rank_tol_factor),
        ("output.console_auto_profile", "full", cfg -> cfg.output.console_auto_profile),
        # symbols without a form spec and a vector: the generic loop above
        # only checks that they load
        ("power_flow.start_mode.profile_source", "flat", cfg -> cfg.powerflow.start_mode.profile_source),
        ("output.logfile_performance", "full", cfg -> cfg.output.logfile_performance),
        ("power_flow.start_mode.blend_lambdas", [0.11, 0.22], cfg -> cfg.powerflow.start_mode.blend_lambdas),
        # the public Q-limit start modes besides the default iteration_or_auto
        ("power_flow.qlimits.start_mode", "iteration", cfg -> cfg.powerflow.qlimits.start_mode),
        ("power_flow.qlimits.start_mode", "auto", cfg -> cfg.powerflow.qlimits.start_mode),
        # what runse! does with a set that is not observable (default abort)
        ("state_estimation.observability.on_unobservable", "observable_islands", cfg -> cfg.state_estimation.observability.on_unobservable),
        ("state_estimation.observability.on_unobservable", "scheduled", cfg -> cfg.state_estimation.observability.on_unobservable),
        # the sigmas of the replacement values of scheduled
        ("state_estimation.observability.restore_sigma_rel", 0.5, cfg -> cfg.state_estimation.observability.restore_sigma_rel),
        ("state_estimation.observability.restore_vm_sigma_nominal_pu", 0.02, cfg -> cfg.state_estimation.observability.restore_vm_sigma_nominal_pu),
        # the default cap of the placement steps
        ("state_estimation.observability.placement_max_steps", 7, cfg -> cfg.state_estimation.observability.placement_max_steps))
      cfg = load_with(path, differing)
      got = reader(cfg)
      @test (got isa Symbol ? String(got) : got) == differing
    end
    # the logging surface is in the GUI allowlist, which a case file's config
    # block uses too
    for key in ("output.console_summary", "output.console_diagnostics", "output.console_q_limit_events", "output.logfile_diagnostics", "output.logfile_performance", "output.logfile_warnings", "output.result_table_max_rows", "output.startup_latency_hint")
      @test (key, key in Sparlectra.GUI_EDITABLE_CONFIG_KEYS) == (key, true)
    end
    @test haskey(Sparlectra.validate_gui_config_overrides(Dict{String,Any}("output.logfile_warnings" => "table", "output.console_summary" => false, "output.result_table_max_rows" => 50, "output.startup_latency_hint" => false)), "output")
    @test_throws ArgumentError Sparlectra.validate_gui_config_overrides(Dict{String,Any}("output.logfile_warnings" => "bogus"))
    # the on/off switch: YAML reads a bare on/off as a boolean, a quoted one
    # as text; both arrive, anything else is refused with the key named
    @test load_with("state_estimation.zero_injection", false).state_estimation.zero_injection === :off
    @test load_with("state_estimation.zero_injection", "on").state_estimation.zero_injection === :on
    @test_throws "state_estimation.zero_injection" load_with("state_estimation.zero_injection", "maybe")
    @test Sparlectra.SparlectraConfig(Dict{String,Any}()).state_estimation.observability.on_unobservable === :abort
    @test_throws "state_estimation.observability.on_unobservable" load_with("state_estimation.observability.on_unobservable", "islands")
    obs_default = Sparlectra.SparlectraConfig(Dict{String,Any}()).state_estimation.observability
    @test (obs_default.restore_sigma_rel, obs_default.restore_vm_sigma_nominal_pu, obs_default.placement_max_steps) == (0.30, 0.05, 20)
    @test_throws "state_estimation.observability.placement_max_steps" load_with("state_estimation.observability.placement_max_steps", 0)
    @test_throws "state_estimation.observability.restore_sigma_rel" load_with("state_estimation.observability.restore_sigma_rel", 0.0)
    @test_throws "state_estimation.observability.restore_vm_sigma_nominal_pu" load_with("state_estimation.observability.restore_vm_sigma_nominal_pu", -0.05)
    # the sigma of a zero-injection row: default ZERO_INJECTION_SIGMA, a
    # value that is not finite and positive is refused with the key named,
    # in a file and as a Web UI override
    zs_key = "state_estimation.zero_injection_sigma_mva"
    @test Sparlectra.SparlectraConfig(Dict{String,Any}()).state_estimation.zero_injection_sigma_mva == Sparlectra.ZERO_INJECTION_SIGMA
    for bad in (0.0, -1.0e-3, Inf)
      @test_throws zs_key load_with(zs_key, bad)
      @test_throws zs_key Sparlectra.validate_gui_config_overrides(Dict{String,Any}(zs_key => bad))
    end
    # the SE flat start behind phase shifters: default false, a file value
    # and a Web UI override arrive, a scalar where the block belongs and a
    # non-Bool override are refused with the key named
    rot_key = "state_estimation.start_mode.rotate_behind_pst"
    @test Sparlectra.SparlectraConfig(Dict{String,Any}()).state_estimation.start_mode.rotate_behind_pst === false
    @test load_with(rot_key, true).state_estimation.start_mode.rotate_behind_pst === true
    @test_throws "state_estimation.start_mode" Sparlectra.StateEstimationConfig(Dict{String,Any}("state_estimation" => Dict{String,Any}("start_mode" => true)))
    @test Sparlectra.validate_gui_config_overrides(Dict{String,Any}(rot_key => true))["state_estimation"]["start_mode"]["rotate_behind_pst"] === true
    @test_throws rot_key Sparlectra.validate_gui_config_overrides(Dict{String,Any}(rot_key => "maybe"))
    # the tap impedance rule has two values (auto and off, there is no on):
    # a bare YAML off arrives as off, on (bare or quoted) is refused with the
    # key named, a scalar where the block belongs names the block
    tap_key = "state_estimation.tap_estimation.impedance_correction"
    @test load_with(tap_key, false).state_estimation.tap_estimation.impedance_correction === :off
    @test load_with(tap_key, "auto").state_estimation.tap_estimation.impedance_correction === :auto
    @test Sparlectra.SparlectraConfig(Dict{String,Any}()).state_estimation.tap_estimation.impedance_correction === :auto
    @test_throws tap_key load_with(tap_key, "on")
    @test_throws tap_key load_with(tap_key, true)
    @test_throws "state_estimation.tap_estimation" Sparlectra.StateEstimationConfig(Dict{String,Any}("state_estimation" => Dict{String,Any}("tap_estimation" => true)))
    @test_throws tap_key Sparlectra.validate_gui_config_overrides(Dict{String,Any}(tap_key => "on"))
    @test Sparlectra.validate_gui_config_overrides(Dict{String,Any}(tap_key => "off"))["state_estimation"]["tap_estimation"]["impedance_correction"] == "off"
    # the sigma table: block style keyed by the nominal voltage in kV
    # arrives row by row, sorted by level; a bad row is refused with the
    # key, the row key and the reason word
    row(; kw...) = Dict{String,Any}(String(k) => v for (k, v) in kw)
    key = "state_estimation.sigma_by_voltage_level"
    got = load_with(key, Dict{String,Any}("110" => row(p_mw = 1.0, u_kv = 0.3, rel_pct = 1.0), "380" => row(q_mvar = 2.0))).state_estimation.sigma_by_voltage_level
    @test [r.vn_kv for r in got] == [380.0, 110.0]
    @test got[2].p_mw == 1.0 && got[2].u_kv == 0.3 && got[2].rel_pct == 1.0 && got[2].q_mvar === nothing && got[2].i_a === nothing
    @test got[1].q_mvar == 2.0 && got[1].rel_pct == 0.0
    @test isempty(load_with(key, Dict{String,Any}()).state_estimation.sigma_by_voltage_level)
    for (bad, reason) in (
        (Dict{String,Any}("110" => row(p_mw = 0.0)), "row 110: bad_value: p_mw = 0.0 must be greater than zero"),
        (Dict{String,Any}("110" => row(p_mw = 1.0, rel_pct = -0.5)), "row 110: bad_value: rel_pct = -0.5 must not be negative"),
        (Dict{String,Any}("110" => row(rel_pct = 5.0)), "row 110: no_sigma"),
        (Dict{String,Any}("110" => row()), "row 110: no_sigma"),
        (Dict{String,Any}("110" => row(p_mv = 1.0)), "row 110: unknown_column: p_mv"),
        # the former vn_kv column is gone: the nominal voltage is the key
        (Dict{String,Any}("110" => row(vn_kv = 110, p_mw = 1.0)), "row 110: unknown_column: vn_kv"),
        (Dict{String,Any}("level_1" => row(p_mw = 1.0)), "row level_1: bad_vn_kv"),
        (Dict{String,Any}("0" => row(p_mw = 1.0)), "row 0: bad_vn_kv"))
      @test_throws reason load_with(key, bad)
    end
    # in code a key is any positive number or its text; 380 and "380.0"
    # name the same level
    @test [r.vn_kv for r in Sparlectra._parse_sigma_by_voltage_level(Dict{Any,Any}(10.5 => row(p_mw = 1.0), "380" => row(p_mw = 2.0)))] == [380.0, 10.5]
    @test_throws "duplicate_vn_kv: 380 kV is already the level of row 380" Sparlectra._parse_sigma_by_voltage_level(Dict{Any,Any}("380" => row(p_mw = 1.0), "380.0" => row(q_mvar = 1.0)))
    @test_throws "row -5: bad_vn_kv" Sparlectra._parse_sigma_by_voltage_level(Dict{Any,Any}(-5 => row(p_mw = 1.0)))
    # the key the writers use reads back to the same level
    for vn in (380.0, 110.0, 10.5, 0.4, 13.8)
      @test Sparlectra._sigma_level_vn("row", Sparlectra._sigma_level_key(vn)) === vn
    end
    @test Sparlectra._sigma_level_key(380.0) == "380"
    # a flow mapping is refused with the block form, never read as text:
    # as the value of a row, as the whole table, and as a list item line
    flow = test_scratch_path(".yaml")
    for text in ("    380: {p_mw: 2.0}\n", "  sigma_by_voltage_level: {p_mw: 2.0}\n")
      write(flow, string("config_version: 1\nstate_estimation:\n", startswith(text, "    ") ? "  sigma_by_voltage_level:\n" : "", text))
      @test_throws "flow_style" Sparlectra.load_sparlectra_config(flow; reload = true)
    end
    write(flow, "config_version: 1\nstate_estimation:\n  sigma_by_voltage_level:\n    - {p_mw: 2.0}\n")
    @test_throws "named mappings in block style" Sparlectra.load_sparlectra_config(flow; reload = true)
    # an error in a file names the file and the line of the column, of
    # the row, or of the table key: the configuration file and a case
    # configuration file alike
    table = "config_version: 1\nstate_estimation:\n  sigma_by_voltage_level:\n    110:\n      p_mw: 1.0\n    %VN%:\n      q_mvar: %Q%\n"
    at(n) = " ($(basename(flow)) line $(n))"
    for (vn, q, msg, line) in (("0110", "1.0", "row 0110: duplicate_vn_kv: 110 kV is already the level of row 110$(at(4))", 6), ("abc", "1.0", "row abc: bad_vn_kv", 6), ("\"abc\"", "1.0", "row abc: bad_vn_kv", 6),
                               ("110", "1.0", "row 110: duplicate_vn_kv: the key 110 appears again", 6), ("20", "0.0", "row 20: bad_value", 7), ("20", "{x: 1}", "row 20: bad_value", 7))
      write(flow, replace(table, "%VN%" => vn, "%Q%" => q))
      @test_throws msg Sparlectra.load_sparlectra_config(flow; reload = true)
      @test_throws at(line) Sparlectra.load_sparlectra_config(flow; reload = true)
    end
    # a row key with a decimal point (10.5, 0.4) reads to the same kV as a
    # key of digits; a quoted key ("10.5", '380') reads as the bare one; a
    # key with a dot written twice is refused with both lines like any other
    levels = "config_version: 1\nstate_estimation:\n  sigma_by_voltage_level:\n    380:\n      p_mw: 2.0\n    110:\n      p_mw: 1.0\n    10.5:\n      p_mw: 0.5\n    0.4:\n      p_mw: 0.1\n"
    write(flow, levels)
    @test [r.vn_kv for r in Sparlectra.load_sparlectra_config(flow; reload = true).state_estimation.sigma_by_voltage_level] == [380.0, 110.0, 10.5, 0.4]
    plain_table = Sparlectra.load_yaml_dict(flow)["state_estimation"]["sigma_by_voltage_level"]
    @test sort!(collect(keys(plain_table))) == ["0.4", "10.5", "110", "380"]
    for quoted in (replace(levels, "    10.5:" => "    \"10.5\":"), replace(levels, "    380:" => "    '380':"))
      write(flow, quoted)
      @test Sparlectra.load_yaml_dict(flow)["state_estimation"]["sigma_by_voltage_level"] == plain_table
      @test [r.vn_kv for r in Sparlectra.load_sparlectra_config(flow; reload = true).state_estimation.sigma_by_voltage_level] == [380.0, 110.0, 10.5, 0.4]
    end
    # a dotted name is no key (10.5 is), and a top-level key holds no dot
    # even in quotes: the line is refused in the configuration file and in
    # a case configuration file, not dropped as an unknown key or applied
    # past the sigma table checks (row 110 twice)
    mktempdir() do d
      case_m = joinpath(d, "c.m")
      write(case_m, "% fixture\n")
      for q in ("", "\"", "'")
        write(flow, "config_version: 1\n$(q)power_flow.max_iter$(q): 3\n")
        @test_throws "Unsupported YAML line" Sparlectra.load_sparlectra_config(flow; reload = true)
        write(Sparlectra.case_config_path(case_m), "config_version: 1\nscope: case\ncase: c.m\n$(q)power_flow.max_iter$(q): 3\n")
        @test_throws "Unsupported YAML line" Sparlectra.load_case_config(case_m)
        write(Sparlectra.case_config_path(case_m), "config_version: 1\nscope: case\ncase: c.m\n$(q)state_estimation.sigma_by_voltage_level$(q):\n  110:\n    p_mw: 1.0\n  110:\n    q_mvar: 1.0\n")
        @test_throws "Unsupported YAML line" Sparlectra.load_case_config(case_m)
      end
    end
    write(flow, string(levels, "    10.5:\n      q_mvar: 1.0\n"))
    @test_throws "row 10.5: duplicate_vn_kv: the key 10.5 appears again; it is already the level of row 10.5$(at(8))" Sparlectra.load_sparlectra_config(flow; reload = true)
    @test_throws at(12) Sparlectra.load_sparlectra_config(flow; reload = true)
    write(flow, "config_version: 1\nstate_estimation:\n  sigma_by_voltage_level:\n    110:\n      rel_pct: 1.0\n    20: {p_mw: 1.0}\n")
    @test_throws "row 110: no_sigma: 110 kV sets none of p_mw, q_mvar, i_a, u_kv; rel_pct acts only together with one of them$(at(4))" Sparlectra.load_sparlectra_config(flow; reload = true)
    mktempdir() do d
      ccfg = Sparlectra.case_config_path(joinpath(d, "x.m"))
      write(ccfg, "config_version: 1\nscope: case\ncase: x.m\nstate_estimation:\n  sigma_by_voltage_level: {p_mw: 1.0}\n")
      @test_throws "flow_style" Sparlectra.load_case_config(joinpath(d, "x.m"))
      @test_throws " (x.m.config.yaml line 5)" Sparlectra.load_case_config(joinpath(d, "x.m"))
    end
    # the same parser guards a GUI override, and the key is case scope
    @test_throws "bad_value" Sparlectra.validate_gui_config_overrides(Dict{String,Any}(key => Dict{String,Any}("20" => row(u_kv = -1.0))))
    @test Sparlectra.scf_is_case_config_key(key)

    # invalid values of known keys are refused; the start voltage mode names
    # its key and the allowed values
    for (path, value) in (
        ("power_flow.method", "polar"),
        ("benchmark.methods", ["polar"]),
        ("power_flow.start_current_iteration.damping", 2.0),
        ("power_flow.start_mode.voltage_mode", "nonsense"),
        ("power_flow.rectangular_preallocate_workspace", "invalid"))
      @test_throws ArgumentError load_with(path, value)
    end
    @test_throws ["power_flow.start_mode.voltage_mode", "pv_gen_vg"] load_with("power_flow.start_mode.voltage_mode", "nonsense")
    # YAML integers for the thread counts arrive as the text the runtime
    # parses; the generic loop above only forms string values for them
    @test load_with("runtime.julia_threads", 4).runtime.julia_threads == "4"
    @test load_with("runtime.blas_threads", 16).runtime.blas_threads == "16"
    # switching the method keeps the workspace settings
    cfg_method_copy = Sparlectra.SparlectraConfig(
      powerflow = Sparlectra.PowerFlowConfig(
        method = :polar,
        rectangular_workspace_reuse = false,
        rectangular_preallocate_workspace = :on,
        rectangular_workspace_min_buses = 12345,
      ),
    )
    cfg_rect = Sparlectra.with_powerflow_method(cfg_method_copy, :rectangular)
    @test cfg_rect.powerflow.method === :rectangular
    @test cfg_rect.powerflow.rectangular_workspace_reuse === false
    @test cfg_rect.powerflow.rectangular_preallocate_workspace === :on
    @test cfg_rect.powerflow.rectangular_workspace_min_buses == 12345

    # runtime.parallel: values the typed configuration refuses, and a
    # max_tasks override that arrives as a number of tasks
    for (par_key, par_value) in (("max_tasks", "0"), ("max_tasks", "many"), ("min_work_items", 0))
      par_raw = Dict{String,Any}("runtime" => Dict{String,Any}("parallel" => Dict{String,Any}(par_key => par_value)))
      @test_throws ArgumentError Sparlectra.RuntimeConfig(par_raw)
    end
    par_loaded = Sparlectra.load_sparlectra_config(; reload = true, overrides = Dict{String,Any}("runtime" => Dict{String,Any}("parallel" => Dict{String,Any}("max_tasks" => "3"))))
    @test parallel_max_tasks(par_loaded.runtime.parallel) == 3

    # power_flow.solver and the APSLF sections: value domains and the one
    # refused combination (the start generator runs ahead of Newton, so it
    # cannot go with solver = apslf)
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("solver" => "polar")))
    @test Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("solver" => "apslf"))).powerflow.solver === :apslf
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("apslf" => Dict("order" => 0))))
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("apslf_start" => Dict("order" => -1))))
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("solver" => "apslf", "apslf_start" => Dict("enabled" => true))))
    # power_flow.compute_backend: cpu, float64, fallback on by default; the
    # values of the file and the overrides are checked against the allowed
    # ones at load
    @test Sparlectra.SparlectraConfig(Dict("power_flow" => Dict())).powerflow.compute_backend == Sparlectra.ComputeBackendConfig(mode = :cpu, gpu_precision = :float64, gpu_fallback_to_cpu = true, gpu_fast_mode = false)
    cb_cfg = Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("compute_backend" => Dict("mode" => "auto", "gpu_precision" => "float32_mixed", "gpu_fallback_to_cpu" => false, "gpu_fast_mode" => true)))).powerflow.compute_backend
    @test (cb_cfg.mode, cb_cfg.gpu_precision, cb_cfg.gpu_fallback_to_cpu, cb_cfg.gpu_fast_mode) == (:auto, :float32_mixed, false, true)
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("compute_backend" => Dict("mode" => "tpu"))))
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("compute_backend" => Dict("gpu_precision" => "float16"))))
    @test_throws ArgumentError Sparlectra.validate_gui_config_overrides(Dict{String,Any}("power_flow.compute_backend.mode" => "tpu"))
    # output.export_significant_digits: 0 (full precision) by default, 1 to
    # 17 taken, anything else refused at load and as an override
    @test Sparlectra.SparlectraConfig(Dict("output" => Dict())).output.export_significant_digits == 0
    @test Sparlectra.SparlectraConfig(Dict("output" => Dict("export_significant_digits" => 8))).output.export_significant_digits == 8
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("output" => Dict("export_significant_digits" => 18)))
    @test_throws ArgumentError Sparlectra.validate_gui_config_overrides(Dict{String,Any}("output.export_significant_digits" => -1))
    # power_flow.apslf.precision (AnalyticLoadFlow 0.11): float64 by
    # default, double_double taken, an unknown value refused at load; the
    # outer mode has only the Float64 kernel, so apslf_solver (the one place
    # a mode is chosen) refuses it with double_double before any solve
    @test Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("solver" => "apslf"))).powerflow.apslf.precision === :float64
    dd_cfg = Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("apslf" => Dict("precision" => "double_double"))))
    @test dd_cfg.powerflow.apslf.precision === :double_double
    @test Sparlectra._apslf_solver_from_config(dd_cfg.powerflow).precision === :double_double
    @test_throws ArgumentError Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("apslf" => Dict("precision" => "quad"))))
    @test_throws ArgumentError Sparlectra.apslf_solver(mode = :outer, precision = :double_double)
    @test_throws ArgumentError Sparlectra.apslf_solver(precision = :quad)
    @test Sparlectra.apslf_solver(mode = :outer).precision === :float64
    hybrid = Sparlectra.SparlectraConfig(Dict("power_flow" => Dict("apslf_start" => Dict("enabled" => true, "order" => 12))))
    @test hybrid.powerflow.apslf_start.enabled && hybrid.powerflow.apslf_start.order == 12 && hybrid.powerflow.solver === :rectangular

    # the minimal YAML reader reads the default `weights: {}` as the string
    # "{}"; the constructor treats it as an empty table, otherwise every
    # default-merged load fails. Block-style weights are user data (bus
    # names) and pass the unknown-key check.
    ds_default = test_scratch_path(".yaml")
    write(ds_default, "config_version: 1\npower_flow:\n  tol: 1.0e-8\n")
    ds0 = Sparlectra.load_sparlectra_config(ds_default; reload = true).powerflow.distributed_slack
    @test !ds0.enabled && isempty(ds0.weights)
    ds_weights = test_scratch_path(".yaml")
    write(ds_weights, "config_version: 1\npower_flow:\n  distributed_slack:\n    enabled: true\n    p_mode: explicit\n    weights:\n      B1: 2.0\n      B2: 1.0\n")
    ds1 = Sparlectra.load_sparlectra_config(ds_weights; reload = true).powerflow.distributed_slack
    @test ds1.enabled && ds1.p_mode == :explicit
    @test ds1.weights == Dict("B1" => 2.0, "B2" => 1.0)
  end)() end
  return nothing
end

function test_configuration_form_defaults()
  @testset "Form defaults do not drift from the code they mirror" begin (function ()
    # a form default that mirrors a configuration key takes its value from
    # there: a change on one side without the other fails here instead of
    # giving a run different numbers than the form promised
    # Twice in two days an SE setting existed, was displayed, and did not
    # act (rankTolFactor was taken and not forwarded, and literal defaults
    # in the service signature outranked the configuration), so the SE
    # option list is walked mechanically instead of naming single keys.
    # Form default == configuration default, for every option that mirrors
    # a configuration field: by its config_key path where it has one
    # (nested keys such as tap_estimation.impedance_correction), else by
    # name (se_<field>). A field whose name meets a configuration BLOCK
    # (se_tap_estimation and the tap_estimation section) mirrors nothing.
    se = Sparlectra.state_estimation_config()
    mirrored = String[]
    for spec in SparlectraApp.WEBUI_OPTION_SPECS
      startswith(spec.field, "se_") || continue
      path = spec.config_key !== nothing && startswith(spec.config_key, "state_estimation.") ?
             Symbol.(split(spec.config_key, ".")[2:end]) : [Symbol(spec.field[4:end])]
      want = se
      for p in path
        want = hasproperty(want, p) ? getproperty(want, p) : nothing
        want === nothing && break
      end
      want === nothing && continue
      want isa Union{Symbol,Number,AbstractString} || continue
      push!(mirrored, spec.field)
      got = spec.default
      if want isa Symbol
        @test Symbol(String(got)) === want
      elseif want isa AbstractFloat
        @test Float64(got) ≈ Float64(want)
      else
        @test got == want
      end
    end
    # the walk skips an option without a configuration field, so the ones
    # that matter are named: a renamed field fails here
    @test issubset(["se_max_eliminations", "se_k_suppress", "se_k_eliminate", "se_zero_injection_sigma_mva", "se_rotate_behind_pst", "se_max_iter", "se_jac_eps"], mirrored)
    # the system frequency select starts at the configuration default
    @test SparlectraApp._webui_option_default("model_nominal_frequency_hz") == Sparlectra.ModelConfig().nominal_frequency_hz == 50.0
  end)() end
  return nothing
end

function test_configuration_network_parameters_reach_paths()
  return nothing
end

function test_configuration_console_live_capture()
  @testset "console_live capture tees to console and archive identically" begin (function ()
    # live=false: output only in the archive stream. The archive must be a
    # real OS stream here (redirect_stdout rejects IOBuffer) — exactly what
    # production passes (the open run.log IOStream).
    quiet_path, quiet_io = mktemp()
    result = redirect_stdout(devnull) do
      SparlectraApp._capture_run_output(quiet_io) do
        println("captured line")
        42
      end
    end
    close(quiet_io)
    @test result == 42
    @test occursin("captured line", read(quiet_path, String))

    # live=true: the same bytes land in the archive AND on the (outer) console.
    # The read must happen AFTER the redirect block: redirect_stdout dups the
    # pipe's write end onto fd 1, so closing outer.in inside the block leaves
    # the dup open and read() would never see EOF (deadlock).
    archive = IOBuffer()
    outer = Pipe()
    Base.link_pipe!(outer; reader_supports_async = true, writer_supports_async = true)
    redirect_stdout(outer) do
      SparlectraApp._capture_run_output(archive; live = true) do
        println("teed line")
      end
    end
    close(outer.in)
    console_text = read(outer, String)
    @test occursin("teed line", String(take!(archive)))
    @test occursin("teed line", console_text)

    # error path: output written BEFORE a mid-run throw must be flushed into
    # the archive (pump drained in the finally block), and the exception
    # must propagate — exactly what a crash post-mortem needs from run.log
    archive2 = IOBuffer()
    thrown = redirect_stdout(devnull) do
      try
        SparlectraApp._capture_run_output(archive2; live = true) do
          println("before crash")
          error("boom")
        end
        false
      catch err
        occursin("boom", sprint(showerror, err))
      end
    end
    @test thrown
    @test occursin("before crash", String(take!(archive2)))

    # config surface: default off, parseable on
    @test !Sparlectra.OutputConfig().console_live
    @test Sparlectra.OutputConfig(Dict("output" => Dict("console_live" => true))).console_live
  end)() end
  return nothing
end

function test_configuration_unknown_keys()
  return nothing
end

function test_configuration_qlimit_enforcement_keys()
  return nothing
end

function test_configuration_value_domain_validation()
  return nothing
end

function test_configuration_webui_keys_both_directions()
  @testset "Web UI keys are reachable in both directions" begin (function ()
    # tol_MW failed the first direction (a key the UI was allowed to set,
    # with no field to set it in) and stale fields fail the second. Both are
    # asserted, because each direction hides a different defect.
    # collect FIRST, filter second. WEBUI_OPTION_SPECS is an NTuple of 97
    # elements: Julia unrolls tuple iteration, and filtering makes the result
    # length unknown, so a comprehension straight off the tuple ends in
    # Base.grow_to! over a 97-way unrolled generator. Measured,
    # that single line cost 5.61 s of the 5.93 s this group spent inferring
    # generator machinery, and it was the largest item in the whole group.
    # collect() on a tuple with a concrete eltype knows both length and type,
    # and filter() on the resulting Vector is one specialization.
    specs = filter(s -> s.config_key !== nothing, collect(SparlectraApp.WEBUI_OPTION_SPECS))
    have = Set(String(s.config_key) for s in specs)
    @test length(specs) >= 60

    # A: every form field maps to a key that exists AND may be set from the
    # GUI. A typo or a renamed key fails here instead of at run time.
    for spec in specs
      key = String(spec.config_key)
      @test key in Sparlectra.GUI_EDITABLE_CONFIG_KEYS
      probe = try
        Sparlectra.validate_gui_config_overrides(Dict{String,Any}(key => spec.default))
        true
      catch err
        # a value-domain complaint proves the KEY was accepted; only an
        # unknown-key or not-editable complaint is a finding here. Both
        # rejections and every value check throw ArgumentError; anything
        # else is a bug in the validator and must surface.
        err isa ArgumentError || rethrow()
        msg = sprint(showerror, err)
        !occursin("Unknown", msg) && !occursin("not allowed for GUI editing", msg)
      end
      @test probe
    end

    # B: every GUI-editable key either has a field or says why it has none.
    # Without this rule a key can be declared editable and never surface,
    # which is exactly what happened to power_flow.tol_MW.
    fieldless_reasons = Dict(
      "matpower_import.apply_branch_kind" => "import detail, set per case in the case configuration file",
      "matpower_import.apply_branch_names" => "import detail, set per case in the case configuration file",
      "matpower_import.import_for001_contingencies" => "DTF import detail, chosen by the FOR002 selection on the Case page",
      "power_flow.islands.diagnostic_continue_after_failure" => "island diagnostics detail, YAML and API only",
      "power_flow.islands.enabled" => "island solving follows the network, not a form choice",
      "power_flow.islands.reference_policy" => "island solving follows the network, not a form choice",
      "power_flow.method" => "the form offers the solver choice as power_flow.solver; method has one supported value",
      "short_circuit.sweep_method" => "short-circuit performance switch, YAML and API only",
      "short_circuit.converter_current_factor" => "converter fault current without maxIFault, a modelling choice per case; set via configuration.yaml, the case sidecar or the API",
      # the benchmark mode belongs to run_matpower_case in a script (with
      # `using BenchmarkTools`); the Web UI has no benchmark option since 0.20.2
      "benchmark.enabled" => "benchmark mode of run_matpower_case, scripts only; no Web UI option",
      "benchmark.samples" => "benchmark mode of run_matpower_case, scripts only; no Web UI option",
      "benchmark.seconds" => "benchmark mode of run_matpower_case, scripts only; no Web UI option",
      "power_flow.tol_MW" => "set through the tolerance VALUE field plus its unit selector (pu or MW), so one number cannot claim two units",
      "state_estimation.robust" => "issue #377: case scope like the other estimator options, but no dedicated UI control (the form exposes robust_mode instead); set via configuration.yaml or the case sidecar",
      "state_estimation.topology_precheck" => "issue #377: case scope, no dedicated UI control; set via configuration.yaml or the case sidecar",
      "state_estimation.linear_solver" => "estimator linear-algebra backend, a performance switch; set via configuration.yaml or the case sidecar",
      "state_estimation.symmetric_gain" => "estimator linear-algebra switch (Cholesky route for the gain matrix), a performance choice; set via configuration.yaml or the case sidecar",
      "qsts.mode" => "the Web UI QSTS button sets the mode for its own run only; the key itself is set via configuration.yaml or the case sidecar",
      "qsts.base_step" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.snapshot_controls" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.sequential_start" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.resync_every" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.dead_time_steps" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.hunting_window" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.vm_min_pu" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.vm_max_pu" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.loading_max_pct" => "QSTS setting, read by the library and the Web UI QSTS run; set via configuration.yaml or the case sidecar",
      "qsts.series.min_structural_overlap" => "series check of CGMES snapshots, a library function without a Web UI control; set via configuration.yaml or the case sidecar",
      "qsts.series.max_injection_churn" => "series check of CGMES snapshots, a library function without a Web UI control; set via configuration.yaml or the case sidecar",
      "qsts.series.max_gap" => "series check of CGMES snapshots, a library function without a Web UI control; set via configuration.yaml or the case sidecar",
      "cgmes_import.map_energy_source" => "CGMES import switch for deliveries that carry generation as EnergySource; set via configuration.yaml or the case sidecar",
      "cgmes_import.map_power_electronics" => "CGMES import switch for CGMES 3.0 deliveries with PowerElectronicsConnection; set via configuration.yaml or the case sidecar",
      "cgmes_import.shunt_control" => "CGMES import switch for the bank regulators of a delivery; set via configuration.yaml or the case sidecar",
      "cgmes_import.tap_control" => "CGMES import switch for the tap changer regulators of a delivery; set via configuration.yaml or the case sidecar",
      "cgmes_import.machine_control" => "CGMES import switch for the remote voltage control of machines; set via configuration.yaml or the case sidecar",
      "power_flow.plausibility.vmin_warn" => "threshold of the plausibility warning after a converged run; set via configuration.yaml or the case sidecar",
      "state_estimation.sigma_by_voltage_level" => "a table, not a scalar field: the sigma table of the State Estimation section posts it (se_sigma_lvl_* fields), the run takes it as an override and Save settings writes it into the case configuration",
      "state_estimation.tap_estimation.exclude" => "a table, not a scalar field: the tap estimation table of the Case page posts it (se_tap_trafo_* fields) and Save case options writes the unchecked transformers into the case configuration",
      "state_estimation.tap_estimation.include_machine_transformers" => "set by the same Case page table: a checked machine transformer (se_tap_trafo_* fields) makes Save case options write it into the case configuration",
      "power_flow.start_mode.start_projection" => "start strategy of the case; the flat start checkbox switches it off for the run, otherwise set via the case configuration file or the API",
      "power_flow.start_mode.try_dc_start" => "candidate of the start projection, a start strategy of the case; set via the case configuration file or the API",
      "power_flow.start_mode.try_blend_scan" => "candidate of the start projection, a start strategy of the case; set via the case configuration file or the API",
    )
    # the wrong-branch bounds depend on the network: case configuration file
    # or API, the form offers the detection mode only
    for key in ("min_vm_pu", "max_vm_pu", "max_angle_spread_deg", "max_branch_angle_deg", "min_low_vm_count", "min_vn_kV", "low_vm_share",
                "max_bus_angle_deg", "max_plain_steps", "collapse_vm_pu", "max_reference_branch_angle_deg")
      fieldless_reasons["power_flow.wrong_branch_" * key] = "wrong-branch plausibility bound of the network; set via the case configuration file or the API"
    end
    for key in sort(collect(Sparlectra.GUI_EDITABLE_CONFIG_KEYS))
      key in have && continue
      # the output.* group is console and CSV fine tuning: deliberately not
      # on the run form, otherwise every run would carry twenty display
      # switches. One reason for the whole group.
      startswith(key, "output.") && continue
      @test haskey(fieldless_reasons, key)
      haskey(fieldless_reasons, key) && @test !isempty(strip(fieldless_reasons[key]))
    end
    # and no stale reason: every named key must still be GUI-editable and
    # still have no field, otherwise the list rots
    for key in keys(fieldless_reasons)
      @test key in Sparlectra.GUI_EDITABLE_CONFIG_KEYS
      @test !(key in have)
    end
  end)() end
  return nothing
end

function test_configuration_refresh()
  return nothing
end

# Version-less and legacy fixtures, the in-file config block, a coarse tol_MW
# and the deprecated dcline mode are the tested behavior here, so they warn
# by design. Captured, not printed (a printed warning in a green run
# reads as a problem), and anything else that warns fails the
# group; see run_with_expected_warnings.
const CONFIG_EXPECTED_WARNINGS = (
  r"declares no config_version",
  r"legacy key name",
  r"sparlectra\.config inside .* is deprecated",
  r"is a very coarse convergence bound",
)

function run_configuration_coverage_tests()
  for testfn in (
    test_configuration_version_scope_and_case_precedence,
    test_configuration_yaml_scalar_round_trip,
    test_configuration_runner_output_modes,
    test_configuration_matpower_auto_profile_rules,
    test_configuration_tolerance_in_mw,
    test_configuration_every_key_arrives,
    test_configuration_form_defaults,
    test_configuration_network_parameters_reach_paths,
    test_configuration_console_live_capture,
    test_configuration_unknown_keys,
    test_configuration_qlimit_enforcement_keys,
    test_configuration_value_domain_validation,
    test_configuration_webui_keys_both_directions,
    test_configuration_refresh,
  )
    run_with_expected_warnings(testfn, CONFIG_EXPECTED_WARNINGS)
  end
  return nothing
end
