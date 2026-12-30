# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: src/webui/line_diagram.jl
# purpose: the line diagram page of the Web UI: the layout of a case (CGMES
#          DL profile or the sparlectra.layout block of an SCF file) drawn as
#          SVG by the registered layout renderer in its own window, with the
#          set values and the results of a run on click; without a renderer
#          the info box of the Line diagram buttons.

# the configuration key and the form field with the switch positions of a
# case: a case file (JSON) names its links and branch ends, a CGMES delivery
# its switches by mRID
_webui_is_case_file(path::AbstractString)::Bool = endswith(lowercase(String(path)), ".json")
_webui_switch_key(path::AbstractString)::String = _webui_is_case_file(path) ? "model.switch_positions" : "cgmes_import.switch_positions"
_webui_switch_field(path::AbstractString)::String = _webui_is_case_file(path) ? "model_switch_positions" : "cgmes_switch_positions"

# imported nets with a layout, by case path and switch positions; the entry
# is renewed when the file changes
const _WEBUI_LAYOUT_NET_CACHE = Dict{Tuple{String,Vector{String},Vector{String},Vector{String},Vector{String}},Tuple{Float64,Net}}()
const _WEBUI_LAYOUT_NET_CACHE_LOCK = ReentrantLock()

# the configuration of a case with the positions and values of a run
function _webui_diagram_config(path::AbstractString, config_file::AbstractString; switch_positions::Vector{String}, tap_positions::Vector{String}, setpoints::Vector{String}, parameters::Vector{String})::SparlectraConfig
  overrides = Dict{String,Any}()
  isempty(switch_positions) || (overrides[_webui_switch_key(path)] = switch_positions)
  isempty(tap_positions) || (overrides["model.tap_positions"] = tap_positions)
  isempty(setpoints) || (overrides["model.unit_setpoints"] = setpoints)
  isempty(parameters) || (overrides["model.branch_parameters"] = parameters)
  return resolve_config(isempty(strip(config_file)) ? DEFAULT_SPARLECTRA_CONFIG_PATH : String(config_file), String(path), overrides).config
end

# the net of a case as the power-flow run imports it; `switch_positions`,
# `tap_positions`, `setpoints` (model.unit_setpoints) and `parameters`
# (model.branch_parameters) of a run when the diagram shows a run that set some. The layout of a case file gets a switch
# at every branch end.
function _webui_layout_net(path::AbstractString, config_file::AbstractString; switch_positions::Vector{String} = String[], tap_positions::Vector{String} = String[], setpoints::Vector{String} = String[], parameters::Vector{String} = String[])::Net
  stamp = mtime(path)
  key = (String(path), switch_positions, tap_positions, setpoints, parameters)
  hit = lock(() -> get(_WEBUI_LAYOUT_NET_CACHE, key, nothing), _WEBUI_LAYOUT_NET_CACHE_LOCK)
  (hit !== nothing && hit[1] == stamp) && return hit[2]
  cfg = _webui_diagram_config(path, config_file; switch_positions, tap_positions, setpoints, parameters)
  net = _with_kept_documents(() -> import_case(String(path), cfg; run_kind = :powerflow).net, _switch_memory(path))
  _webui_is_case_file(path) && (net.layout = layout_with_branch_switches(net))
  # a few cases at a time: a large net costs memory as long as it is held
  lock(_WEBUI_LAYOUT_NET_CACHE_LOCK) do
    length(_WEBUI_LAYOUT_NET_CACHE) >= 4 && empty!(_WEBUI_LAYOUT_NET_CACHE)
    _WEBUI_LAYOUT_NET_CACHE[key] = (stamp, net)
  end
  return net
end

# a position list (configuration key `key`) of a finished run, from the
# effective configuration in its folder; empty when the run wrote none or set
# none
function _webui_run_positions(output_dir::AbstractString, key::AbstractString)::Vector{String}
  file = joinpath(String(output_dir), "effective_config.yaml")
  isfile(file) || return String[]
  name, entry = split(key, '.')
  section = get(load_yaml_dict(file), name, nothing)
  section isa AbstractDict || return String[]
  return _config_id_list(get(section, entry, nothing))
end
_webui_run_switch_positions(output_dir::AbstractString, case_path::AbstractString)::Vector{String} = _webui_run_positions(output_dir, _webui_switch_key(case_path))
_webui_run_tap_positions(output_dir::AbstractString)::Vector{String} = _webui_run_positions(output_dir, "model.tap_positions")
_webui_run_unit_setpoints(output_dir::AbstractString)::Vector{String} = _webui_run_positions(output_dir, "model.unit_setpoints")
_webui_run_branch_parameters(output_dir::AbstractString)::Vector{String} = _webui_run_positions(output_dir, "model.branch_parameters")

# the tap, setpoint or parameter list of a run with one entry set to `step`, or without
# an entry for it (`nothing`: the value of the case, a controller acts)
function _webui_tap_positions_with(positions::Vector{String}, changer::AbstractString, step::Union{Nothing,Int,String})::Vector{String}
  out = String[p for p in positions if strip(first(rsplit(p, '='; limit = 2))) != strip(changer)]
  step === nothing || push!(out, string(strip(changer), "=", step))
  return out
end

# the switch list of a run with one switch set: an entry for the same mRID
# (with or without the leading underscore) is replaced
function _webui_switch_positions_with(positions::Vector{String}, mrid::AbstractString, open::Bool)::Vector{String}
  norm(id) = lowercase(replace(strip(String(id)), r"^(urn:uuid:|_)" => ""))
  out = String[p for p in positions if norm(first(split(p, '='; limit = 2))) != norm(mrid)]
  push!(out, string(strip(String(mrid)), "=", open ? "open" : "closed"))
  return out
end

# rows of a result CSV as dictionaries by column name; the delimiter and the
# decimal separator follow the regional setting the run wrote with
function _webui_read_result_csv(file::AbstractString)::Vector{Dict{String,String}}
  isfile(file) || return Dict{String,String}[]
  # comment lines ahead of the header ("# sparlectra-se-state v2") are skipped
  lines = readlines(file)
  while !isempty(lines) && startswith(lines[1], "#")
    popfirst!(lines)
  end
  isempty(lines) && return Dict{String,String}[]
  delim = occursin(';', lines[1]) ? ';' : ','
  head = split(lines[1], delim)
  rows = Dict{String,String}[]
  # a semicolon file is written in the regional format: decimal comma and a
  # point between thousands (a rating of 1200 MVA is "1.200"); its numbers
  # are turned into the technical form here, text cells stay as they are
  regional = delim == ';'
  cell(c) = regional && occursin(_WEBUI_REGIONAL_NUMBER, c) ? replace(replace(c, '.' => ""), ',' => '.') : String(c)
  for ln in lines[2:end]
    isempty(ln) && continue
    cells = split(ln, delim)
    push!(rows, Dict(String(h) => cell(get(cells, k, "")) for (k, h) in enumerate(head)))
  end
  return rows
end

# a number in the regional format: optional sign, digits with thousands
# points, optional decimal comma and exponent
const _WEBUI_REGIONAL_NUMBER = r"^[+-]?\d{1,3}(\.\d{3})*(,\d+)?([eE][+-]?\d+)?$|^[+-]?\d+(,\d+)?([eE][+-]?\d+)?$"

# a number of a result CSV (technical form, see _webui_read_result_csv), NaN when empty
_webui_csv_num(s::AbstractString) = (v = tryparse(Float64, s); v === nothing ? NaN : v)

_webui_fmt(x::Real, d::Int) = isnan(x) ? "-" : Printf.format(Printf.Format("%.$(d)f"), x)

# The voltages and branch flows of the run in `output_dir` put into `net`. The
# net is read from the case file, which can hold no solution, and a renderer
# takes the values it colours from the net. Without result files the net stays
# as it is.
function _webui_put_run_values!(net::Net, output_dir::AbstractString)::Net
  value(r, k) = (v = _webui_csv_num(get(r, k, "")); isnan(v) ? nothing : v)
  names = Dict(nd.comp.cName => i for (i, nd) in enumerate(net.nodeVec))
  # a power flow names the bus by its number, a state estimation by its name
  for (file, bus) in (("bus_voltages_complex.csv", s -> tryparse(Int, s)), ("se_state.csv", s -> get(names, s, nothing)))
    for r in _webui_read_result_csv(joinpath(output_dir, file))
      b = bus(get(r, "bus", ""))
      (b === nothing || !checkbounds(Bool, net.nodeVec, b)) && continue
      net.nodeVec[b]._vm_pu = value(r, "vm_pu")
      net.nodeVec[b]._va_deg = value(r, "va_deg")
    end
  end
  for r in _webui_read_result_csv(joinpath(output_dir, "branch_flows.csv"))
    k = tryparse(Int, get(r, "branch_index", ""))
    (k === nothing || !checkbounds(Bool, net.branchVec, k)) && continue
    net.branchVec[k].fBranchFlow = Sparlectra.BranchFlow(nothing, nothing, value(r, "p_from_MW"), value(r, "q_from_MVar"))
    net.branchVec[k].tBranchFlow = Sparlectra.BranchFlow(nothing, nothing, value(r, "p_to_MW"), value(r, "q_to_MVar"))
  end
  return net
end

# a bus whose voltage a unit holds: PV or slack
_webui_regulated_bus(nd::Node)::Bool = getNodeType(nd) in (Sparlectra.PV, Sparlectra.Slack)

# whether the ends of closed link `k` stay joined over other closed links: the
# flow then splits over a ring without impedance and the bus balances do not
# fix it
function _webui_link_in_ring(net::Net, k::Int)::Bool
  net.linkVec[k].status == 1 || return false
  reached = Set{Int}(net.linkVec[k].fromBus)
  grown = true
  while grown
    grown = false
    for (j, l) in enumerate(net.linkVec)
      (j == k || l.status != 1 || (l.fromBus in reached) == (l.toBus in reached)) && continue
      push!(reached, l.fromBus, l.toBus)
      grown = true
    end
  end
  return net.linkVec[k].toBus in reached
end

"""
    _webui_diagram_boxes(net, output_dir; tap_positions, setpoints, parameters) -> Dict{String,Dict{String,Any}}

The content of the value box per drawn element (`"<kind>:<index>"`, a
switch at a branch end of a case file `"end:<its name>"`): a
`"title"` (kind and name) and `"rows"`, each row `[quantity, set value,
result]`; a row of one cell is a section head (the legs of a three-winding
transformer). The set values come from the net (the input data of the case),
only those it holds; the results from the result CSVs of the run in
`output_dir` (empty without a run): voltage in kV with two decimals, P and Q
in MW and Mvar with three decimals (kW resolution). The box of a transformer
has its tap changers in `"taps"`: name, range, present step, whether the run
held it (`tap_positions`) or its controller moves it and the ratio and angle at every step.
The box of a load or infeed has the values a power flow takes as given in
`"inputs"`: name, unit, present value (`nothing` for a limit the case does not
have) and whether the run set it (`setpoints`). The box of a line or
transformer has its r, x, g, b and rating there (`parameters`).
A state-estimation run
gives the bus results from `se_state.csv` (estimated voltage and injection)
and the branch flows on the estimated state from `branch_flows.csv`.
The box of a coupler (a bus link) has its flow from `link_flows.csv`, after a
state estimation from `se_link_flows.csv`. The box of a bus has its name as
a fault location in `"bus"`.
"""
function _webui_diagram_boxes(net::Net, output_dir::AbstractString; tap_positions::Vector{String} = String[], setpoints::Vector{String} = String[], parameters::Vector{String} = String[])::Dict{String,Dict{String,Any}}
  buses = Dict{Int,Dict{String,String}}()
  flows = Dict{Int,Dict{String,String}}()
  link_flows = Dict{Int,NamedTuple{(:p, :q, :i, :loading, :metered),Tuple{Float64,Float64,Float64,Float64,Bool}}}()
  # an isolated bus is not part of the solved network; its box shows the
  # values of its CSV row and says first that the bus is isolated
  isolated = Set{Int}()
  if !isempty(output_dir)
    for r in _webui_read_result_csv(joinpath(output_dir, "bus_voltages_complex.csv"))
      b = tryparse(Int, get(r, "bus", ""))
      b === nothing && continue
      occursin("ISOLATED", uppercase(get(r, "type", ""))) && push!(isolated, b)
      buses[b] = r
    end
    for r in _webui_read_result_csv(joinpath(output_dir, "branch_flows.csv"))
      b = tryparse(Int, get(r, "branch_index", ""))
      b === nothing || (flows[b] = r)
    end
    # the columns of a power flow and those of a state estimation
    for (file, index, p, q) in (("link_flows.csv", "link_index", "p_MW", "q_MVar"), ("se_link_flows.csv", "link", "p_mw", "q_mvar"))
      for r in _webui_read_result_csv(joinpath(output_dir, file))
        l = tryparse(Int, get(r, index, ""))
        l === nothing || (link_flows[l] = (p = _webui_csv_num(get(r, p, "")), q = _webui_csv_num(get(r, q, "")), i = _webui_csv_num(get(r, "i_kA", "")), loading = _webui_csv_num(get(r, "loading_pct", "")), metered = get(r, "source", "") in ("estimated", "measured_ls")))
      end
    end
  end
  # a state-estimation run has no bus file: its bus results are the estimated
  # voltage and the estimated injection per bus of se_state.csv (by bus name);
  # the SE does not split the injection into generation and load
  se_run = !isempty(output_dir) && isempty(buses) && isfile(joinpath(output_dir, "se_state.csv"))
  not_estimated = Set{Int}()
  if se_run
    idx_by_name = Dict(nd.comp.cName => i for (i, nd) in enumerate(net.nodeVec))
    for r in _webui_read_result_csv(joinpath(output_dir, "se_state.csv"))
      b = get(idx_by_name, get(r, "bus", ""), nothing)
      b === nothing && continue
      vm = _webui_csv_num(get(r, "vm_pu", ""))
      r["v_kV"] = isnan(vm) ? "" : string(vm * Float64(net.nodeVec[b].comp.cVN))
      get(r, "estimated", "true") == "true" || push!(not_estimated, b)
      buses[b] = r
    end
  end
  num(r, k) = _webui_csv_num(get(r, k, ""))
  # a result cell; a column the CSV does not carry gives no row
  res(r, k, d, u) = (r === nothing || !haskey(r, k)) ? "" : string(_webui_fmt(num(r, k), d), u)
  g(x) = Printf.format(Printf.Format("%.6g"), x)
  mw(x) = string(_webui_fmt(x, 3), " MW")
  mvar(x) = string(_webui_fmt(x, 3), " Mvar")
  busname(b) = net.nodeVec[Int(b)].comp.cName
  # the name a bus has as a fault location
  fault_names = Dict{Int,String}(b => name for (name, b) in net.busDict)
  boxes = Dict{String,Dict{String,Any}}()
  L = net.layout
  L === nothing && return boxes

  function bus_rows(b::Int)
    nd = net.nodeVec[b]
    r = get(buses, b, nothing)
    rows = Vector{Vector{String}}()
    push!(rows, ["nominal voltage", string(_webui_fmt(Float64(nd.comp.cVN), 2), " kV"), ""])
    push!(rows, ["bus type", toString(getNodeType(nd)), ""])
    # the set powers of the units at the bus, summed per side; nothing as
    # long as no unit of that side sets the value
    add(acc, v) = v === nothing ? acc : something(acc, 0.0) + v
    vset = pl = ql = pg = qg = nothing
    for ps in net.prosumpsVec
      getPosumerBusIndex(ps) == b || continue
      if isGenerator(ps) || isSlack(ps)
        pg = add(pg, ps.pVal)
        qg = add(qg, ps.qVal)
        ps.vm_pu === nothing || (vset = ps.vm_pu)
      else
        pl = add(pl, ps.pVal)
        ql = add(ql, ps.qVal)
      end
    end
    # a voltage setpoint holds only at a regulated bus (PV or slack)
    _webui_regulated_bus(nd) || (vset = nothing)
    opt(f, x) = x === nothing ? "" : f(x)
    b in isolated && push!(rows, ["state", "", "ISOLATED (not part of the solved network)"])
    b in not_estimated && push!(rows, ["state", "", "not estimated (outside the observable part)"])
    push!(rows, ["U", "", res(r, "v_kV", 2, " kV")])
    push!(rows, ["U pu", opt(v -> _webui_fmt(v, 4), vset), res(r, "vm_pu", 4, "")])
    push!(rows, ["angle", "", res(r, "va_deg", 3, " deg")])
    push!(rows, ["P generation", opt(mw, pg), res(r, "p_gen_MW", 3, " MW")])
    push!(rows, ["Q generation", opt(mvar, qg), res(r, "q_gen_MVar", 3, " Mvar")])
    push!(rows, ["P load", opt(mw, pl), res(r, "p_load_MW", 3, " MW")])
    push!(rows, ["Q load", opt(mvar, ql), res(r, "q_load_MVar", 3, " Mvar")])
    if se_run
      # injection into the bus, generation positive, as se_state.csv writes it
      push!(rows, ["P injection (estimated)", "", res(r, "pinj_MW", 3, " MW")])
      push!(rows, ["Q injection (estimated)", "", res(r, "qinj_MVar", 3, " Mvar")])
    end
    for sh in net.shuntVec
      sh.busIdx == b || continue
      push!(rows, [string("shunt ", sh.comp.cName), string("G = ", g(sh.G_shunt), " pu, B = ", g(sh.B_shunt), " pu"), ""])
    end
    return rows
  end

  held = Set{String}(strip(first(rsplit(p, '='; limit = 2))) for p in tap_positions)
  set_by_hand = Set{String}(strip(first(rsplit(p, '='; limit = 2))) for p in Iterators.flatten((setpoints, parameters)))
  # one field of a box: value `v` of element `id`, `kind` is the list it goes
  # to (unit or branch), an infinite limit is shown empty; the row of a value
  # the run was started with says so
  function input!(inputs, rows, kind::AbstractString, id::AbstractString, field::AbstractString, label::AbstractString, unit::AbstractString, v)
    (v === nothing || isempty(id)) && return inputs
    name = string(id, ".", field)
    by_hand = name in set_by_hand
    push!(inputs, Dict{String,Any}("kind" => kind, "name" => name, "label" => label, "unit" => unit, "value" => isfinite(v) ? round(v; sigdigits = 10) : nothing, "held" => by_hand))
    k = by_hand ? findfirst(r -> r[1] == label, rows) : nothing
    k === nothing || (rows[k][2] *= " (set by hand)")
    return inputs
  end
  function branch_inputs!(inputs, rows, k::Int, id::AbstractString, prefix::AbstractString = "")
    free = branch_parameters(net, k)
    for (field, unit) in (("r", "pu"), ("x", "pu"), ("g", "pu"), ("b", "pu"), ("rating", "MVA"))
      input!(inputs, rows, "branch", id, field, prefix * field, unit, getproperty(free, Symbol(field)))
    end
    return inputs
  end
  step_text(s) = s === nothing ? "between two steps" : isapprox(s, round(s); atol = 1e-6) ? string(round(Int, s)) : _webui_fmt(s, 2)
  # the tap changers of transformer k: their rows, and into `taps` what the
  # form of the box needs. A run gives the step its tap control ended at.
  function tap_rows!(rows, taps, k::Int, id::AbstractString, prefix::AbstractString)
    br = net.branchVec[k]
    changers = tap_changer_positions(net, k; id)
    isempty(changers) && return push!(rows, [prefix * "tap changer", "none in the case data", ""])
    r = get(flows, k, nothing)
    ratio, shift = r === nothing ? (NaN, NaN) : (num(r, "tap_ratio"), num(r, "phase_shift_deg"))
    ended = isnan(ratio) || isnan(shift) ? nothing : tap_changer_positions(net, k; id, ratio, shift_deg = shift)
    for (c, ch) in enumerate(changers)
      label = string(prefix, ch.role === :ratio ? "ratio tap" : "phase tap")
      push!(rows, [label, string(step_text(ch.step), " (", ch.low, " .. ", ch.high, ")"), ended === nothing ? "" : step_text(ended[c].step)])
      regulated = any(x -> x.enabled && (ch.role === :ratio ? x.control_ratio : x.control_phase) && find_trafo_branch(net, x.trafo) === br, tap_controllers(net))
      by_hand = ch.name in held
      (by_hand || regulated) && push!(rows, [label * " control", by_hand ? "set by hand" : "automatic", ""])
      isempty(ch.name) && continue
      shown = ended === nothing ? ch : ended[c]
      push!(taps, Dict{String,Any}("name" => ch.name, "label" => label, "low" => ch.low, "high" => ch.high, "step" => shown.step === nothing ? ch.neutral : clamp(round(Int, shown.step), ch.low, ch.high), "held" => by_hand, "automatic" => regulated && !by_hand,
        "effect" => [string("ratio ", _webui_fmt(e[1], 4), ", angle ", _webui_fmt(e[2], 2), " deg") for e in shown.effect]))
    end
    return rows
  end

  function branch_rows(k::Int; prefix::AbstractString = "", id::AbstractString = "", taps = Dict{String,Any}[])
    br = net.branchVec[k]
    r = get(flows, k, nothing)
    p = prefix
    rows = Vector{Vector{String}}()
    push!(rows, [p * "from bus", busname(br.fromBus), ""])
    push!(rows, [p * "to bus", busname(br.toBus), ""])
    # a line with distributed parameters shows the totals of the case file
    long = haskey(net.distributed_lines, k) ? long_line_data(net, k) : nothing
    total = long === nothing ? (r = br.r_pu, x = br.x_pu, g = br.g_pu, b = br.b_pu) : branch_parameters(net, k)
    push!(rows, [p * "r", string(g(total.r), " pu"), ""])
    push!(rows, [p * "x", string(g(total.x), " pu"), ""])
    push!(rows, [p * "g", string(g(total.g), " pu"), ""])
    push!(rows, [p * "b", string(g(total.b), " pu"), ""])
    if long !== nothing
      push!(rows, [p * "model", "distributed parameters", ""])
      push!(rows, [p * "electrical length", string(_webui_fmt(long.electrical_length_deg, 1), " deg"), ""])
      push!(rows, [p * "natural load", string(_webui_fmt(long.natural_load_MW, 0), " MW"), ""])
      # the highest voltage is inside a weakly loaded line, where no bus shows it
      ends = [get(buses, Int(b), nothing) for b in (br.fromBus, br.toBus)]
      volts = [e === nothing ? NaN + 0.0im : num(e, "vm_pu") * cis(deg2rad(num(e, "va_deg"))) for e in ends]
      along = any(isnan, volts) ? nothing : long_line_voltage(net, k; v_from = volts[1], v_to = volts[2])
      along === nothing || push!(rows, [p * "highest U along the line", "", string(_webui_fmt(along.vm_max_pu, 4), " pu at ", round(Int, 100.0 * along.at), " % from ", busname(br.fromBus))])
    end
    (br.sn_MVA === nothing || !isfinite(br.sn_MVA) || br.sn_MVA <= 0.0) || push!(rows, [p * "rating", string(_webui_fmt(br.sn_MVA, 1), " MVA"), ""])
    if br.ratio != 0.0 || br.comp.cTyp === Sparlectra.Trafo
      t = calcBranchRatio(br)
      push!(rows, [p * "ratio", _webui_fmt(abs(t), 4), res(r, "tap_ratio", 4, "")])
      push!(rows, [p * "phase shift", string(_webui_fmt(rad2deg(angle(t)), 2), " deg"), res(r, "phase_shift_deg", 2, " deg")])
      tap_rows!(rows, taps, k, id, p)
    end
    st = Sparlectra.branch_terminal_state(br)
    push!(rows, [p * "status", st === :closed ? "in service" : st === :open ? "out of service" : st === :open_from ? "open at the from end" : "open at the to end", ""])
    if r !== nothing
      fname = get(r, "from_bus_name", busname(br.fromBus))
      tname = get(r, "to_bus_name", busname(br.toBus))
      push!(rows, [string(p, "P at ", fname), "", res(r, "p_from_MW", 3, " MW")])
      push!(rows, [string(p, "Q at ", fname), "", res(r, "q_from_MVar", 3, " Mvar")])
      push!(rows, [string(p, "P at ", tname), "", res(r, "p_to_MW", 3, " MW")])
      push!(rows, [string(p, "Q at ", tname), "", res(r, "q_to_MVar", 3, " Mvar")])
      haskey(r, "p_loss_MW") && push!(rows, [p * "P losses", "", res(r, "p_loss_MW", 3, " MW")])
      # the loading from the larger end and the rating the run wrote
      rated = num(r, "rated_MVA")
      if !isnan(rated) && rated > 0.0
        s = max(hypot(num(r, "p_from_MW"), num(r, "q_from_MVar")), hypot(num(r, "p_to_MW"), num(r, "q_to_MVar")))
        push!(rows, [p * "loading", "", string(_webui_fmt(100.0 * s / rated, 1), " %")])
      end
    end
    return rows
  end

  # the switches at the branch ends of a case file, named "<branch id>.from"
  # and "<branch id>.to"
  branch_of = Dict{String,Int}(it.mrid => it.index for d in L.diagrams for it in d.items if it.kind === :branch && it.index != 0 && !isempty(it.mrid))
  for d in L.diagrams, it in d.items
    (it.kind === :switch && it.index == 0) || continue
    m = match(r"^(.+)\.(from|to)$", it.mrid)
    k = m === nothing ? nothing : get(branch_of, m.captures[1], nothing)
    k === nothing && continue
    br = net.branchVec[k]
    side = m.captures[2]
    bus = busname(side == "from" ? br.fromBus : br.toBus)
    name = br.comp.cName
    rows = Vector{Vector{String}}()
    push!(rows, ["bus", bus, ""])
    push!(rows, [br.ratio != 0.0 || br.comp.cTyp === Sparlectra.Trafo ? "transformer" : "line", name, ""])
    r = get(flows, k, nothing)
    push!(rows, ["P", "", res(r, "p_$(side)_MW", 3, " MW")])
    push!(rows, ["Q", "", res(r, "q_$(side)_MVar", 3, " Mvar")])
    boxes["end:" * it.mrid] = Dict{String,Any}("title" => "Switch $(name) at $(bus)", "rows" => rows)
  end

  for d in L.diagrams, it in d.items
    it.index == 0 && continue
    key = string(it.kind, ":", it.index)
    haskey(boxes, key) && continue
    name = layout_item_info(net, it).name
    if it.kind === :node
      boxes[key] = Dict{String,Any}("title" => it.index in isolated ? "Bus $(name) (isolated)" : "Bus $(name)", "rows" => bus_rows(it.index), "bus" => get(fault_names, it.index, ""))
    elseif it.kind === :branch
      br = net.branchVec[it.index]
      taps = Dict{String,Any}[]
      rows = branch_rows(it.index; id = it.mrid, taps)
      boxes[key] = Dict{String,Any}("title" => string(br.ratio != 0.0 || br.comp.cTyp === Sparlectra.Trafo ? "Transformer " : "Line ", name), "rows" => rows, "taps" => taps, "inputs" => branch_inputs!(Dict{String,Any}[], rows, it.index, it.mrid))
    elseif it.kind === :transformer3w
      rows = Vector{Vector{String}}()
      taps = Dict{String,Any}[]
      # a case file names the legs by their ids; in a CGMES delivery the tap
      # changer has an mRID of its own
      ids = split(it.mrid, ',')
      inputs = Dict{String,Any}[]
      for (n, l) in enumerate(it.legs)
        push!(rows, [string("leg ", n, ": ", net.branchVec[l].comp.cName)])
        before = length(taps)
        id = length(ids) == length(it.legs) ? String(ids[n]) : ""
        leg_rows = branch_rows(l; id, taps)
        added = length(inputs)
        branch_inputs!(inputs, leg_rows, l, id)
        foreach(x -> x["label"] = string("leg ", n, " ", x["label"]), inputs[(added + 1):end])
        append!(rows, leg_rows)
        foreach(x -> x["label"] = string("leg ", n, " ", x["label"]), taps[(before + 1):end])
      end
      boxes[key] = Dict{String,Any}("title" => "Three-winding transformer $(name)", "rows" => rows, "taps" => taps, "inputs" => inputs)
    elseif it.kind === :unit
      ps = net.prosumpsVec[it.index]
      b = getPosumerBusIndex(ps)
      gen = isGenerator(ps) || isSlack(ps)
      u = layout_item_info(net, it).unit
      kind = u === :external ? "external network" : u === :generator ? "generator" : "load"
      isSlack(ps) && (kind *= " (slack)")
      rows = Vector{Vector{String}}()
      push!(rows, ["bus", busname(b), ""])
      push!(rows, ["kind", kind, ""])
      r = get(buses, b, nothing)
      ps.pVal === nothing || push!(rows, ["P", mw(ps.pVal), ""])
      ps.qVal === nothing || push!(rows, ["Q", mvar(ps.qVal), ""])
      if gen
        (ps.vm_pu === nothing || !_webui_regulated_bus(net.nodeVec[b])) || push!(rows, ["voltage setpoint", string(_webui_fmt(ps.vm_pu, 4), " pu"), ""])
        ps.minQ === nothing || push!(rows, ["Q min", mvar(ps.minQ), ""])
        ps.maxQ === nothing || push!(rows, ["Q max", mvar(ps.maxQ), ""])
      end
      if r !== nothing
        # the run writes per bus, not per unit: the sum at the bus
        push!(rows, [gen ? "P generation at the bus" : "P load at the bus", "", res(r, gen ? "p_gen_MW" : "p_load_MW", 3, " MW")])
        push!(rows, [gen ? "Q generation at the bus" : "Q load at the bus", "", res(r, gen ? "q_gen_MVar" : "q_load_MVar", 3, " Mvar")])
      end
      # what a power flow takes as given can be set; an estimation reads the
      # measurements instead
      inputs = Dict{String,Any}[]
      if !se_run && !isempty(it.mrid)
        given = unit_setpoints(net, it.index)
        for (field, label, unit) in (("p", "P", "MW"), ("q", "Q", "Mvar"), ("vm", "voltage setpoint", "pu"), ("qmin", "Q min", "Mvar"), ("qmax", "Q max", "Mvar"))
          input!(inputs, rows, "unit", it.mrid, field, label, unit, getproperty(given, Symbol(field)))
        end
      end
      boxes[key] = Dict{String,Any}("title" => string(uppercasefirst(kind), " ", name), "rows" => rows, "inputs" => inputs, "at" => " at " * busname(b))
    elseif it.kind === :switch
      ln = net.linkVec[it.index]
      rows = [["from bus", busname(ln.fromBus), ""], ["to bus", busname(ln.toBus), ""], ["state", ln.status == 1 ? "closed" : "open", ""]]
      ln.iMax_kA === nothing || push!(rows, ["current limit", string(g(ln.iMax_kA), " kA"), ""])
      f = get(link_flows, ln.linkIdx, nothing)
      if f !== nothing
        to = busname(ln.toBus)
        push!(rows, ["P towards $(to)", "", mw(f.p)], ["Q towards $(to)", "", mvar(f.q)])
        isnan(f.i) || push!(rows, ["I", "", string(_webui_fmt(f.i, 4), " kA")])
        isnan(f.loading) || push!(rows, ["loading", "", string(_webui_fmt(f.loading, 1), " %")])
        # a link flow measurement decides the split of a ring
        !f.metered && _webui_link_in_ring(net, it.index) && push!(rows, ["flow split", "", "ring of couplers, not fixed by the network"])
      end
      boxes[key] = Dict{String,Any}("title" => "Switch $(name)", "rows" => rows)
    elseif it.kind === :shunt
      sh = net.shuntVec[it.index]
      r = get(buses, sh.busIdx, nothing)
      rows = [["bus", busname(sh.busIdx), ""], ["G", string(g(sh.G_shunt), " pu"), ""], ["B", string(g(sh.B_shunt), " pu (", _webui_fmt(sh.B_shunt * net.baseMVA, 3), " Mvar at 1 pu)"), ""],
              ["status", sh.status == 1 ? "in service" : "out of service", ""]]
      r === nothing || push!(rows, ["U at the bus", "", res(r, "v_kV", 2, " kV")])
      boxes[key] = Dict{String,Any}("title" => "Shunt $(name)", "rows" => rows)
    end
  end
  # rows without set value and result (a column the CSV lacks) are dropped
  for b in values(boxes)
    filter!(x -> length(x) == 1 || !(isempty(x[2]) && isempty(x[3])), b["rows"])
  end
  return boxes
end

# The note of the Line diagram buttons while no layout renderer is
# registered. SparlectraDiagram, a dependency of the application, registers
# itself when it loads, so the note shows only when a session unregistered it
# or the package failed to load.
const _WEBUI_LINE_DIAGRAM_NOTE = "No line diagram renderer is registered in this session."

"""
    _webui_line_diagram_info_html(; open = false) -> String

The info box of the Line diagram buttons without a registered renderer: a
`<dialog id="line-diagram-info">` with the note and the link to its
documentation page. Closed, a button opens it on the page; `open = true`
renders it open, for the page of the route. The close button is a plain
button, not a dialog form: the box sits inside the form of the case page,
and a nested form would submit the outer one.
"""
function _webui_line_diagram_info_html(; open::Bool = false)::String
  url = webui_help_doc_url("webui.line_diagram")
  link = isempty(url) ? "" : string("<p><a href=\"", _webui_escape(url), "\" target=\"_blank\" rel=\"noopener\">Line diagram drawing (documentation)</a></p>")
  return string("<dialog id=\"line-diagram-info\" class=\"feedback-modal\" aria-label=\"Line diagram\"", open ? " open" : "", "><div class=\"feedback-modal-close-form\"><button type=\"button\" class=\"feedback-modal-close\" aria-label=\"Close\" onclick=\"this.closest('dialog').close()\">×</button></div><div class=\"feedback-modal-body\"><p>", _webui_escape(_WEBUI_LINE_DIAGRAM_NOTE), "</p>", link, "</div></dialog>")
end

# the head of a CGMES file names its profiles; a DL file names DiagramLayout
const _WEBUI_DL_MARKER = "DiagramLayout"
const _WEBUI_XML_HEAD_BYTES = 8192
# answers per case path, valid while the modification time stays the same
const _WEBUI_LAYOUT_PROBE = Dict{String,Tuple{Float64,Bool}}()
const _WEBUI_LAYOUT_PROBE_LOCK = ReentrantLock()

_webui_xml_head_has_dl(head::AbstractString)::Bool = occursin(_WEBUI_DL_MARKER, head)

function _webui_xml_file_has_dl(path::AbstractString)::Bool
  head = open(io -> String(read(io, _WEBUI_XML_HEAD_BYTES)), path)
  return _webui_xml_head_has_dl(head)
end

function _webui_zip_has_dl(path::AbstractString)::Bool
  r = ZipReader(read(path))
  for i in 1:zip_nentries(r)
    name = zip_name(r, i)
    endswith(lowercase(name), ".xml") || continue
    entry = zip_readentry(r, i, String)
    _webui_xml_head_has_dl(first(entry, _WEBUI_XML_HEAD_BYTES)) && return true
  end
  return false
end

function _webui_probe_layout(path::String)::Bool
  if isdir(path)
    for (root, _, files) in walkdir(path), f in files
      endswith(lowercase(f), ".xml") && _webui_xml_file_has_dl(joinpath(root, f)) && return true
    end
    return false
  end
  ext = lowercase(splitext(path)[2])
  ext == ".json" && return occursin(r"\"layout\"\s*:", read(path, String))
  ext == ".zip" && return _webui_zip_has_dl(path)
  ext == ".xml" && return _webui_xml_file_has_dl(path)
  return false
end

"""
    _webui_case_has_layout(path) -> Bool

Whether the case at `path` carries a line diagram layout, decided without
importing it: an SCF file with a `layout` block, or a CGMES delivery (folder,
ZIP or single XML file) with a DiagramLayout (DL) profile. Other formats
carry none. The answer is kept per path until the file or folder changes. A
case that cannot be read counts as without layout.
"""
function _webui_case_has_layout(path::AbstractString)::Bool
  p = String(path)
  (isfile(p) || isdir(p)) || return false
  t = mtime(p)
  return lock(_WEBUI_LAYOUT_PROBE_LOCK) do
    hit = get(_WEBUI_LAYOUT_PROBE, p, nothing)
    hit !== nothing && hit[1] == t && return hit[2]
    ans = try
      _webui_probe_layout(p)
    catch err
      # an unreadable or broken file (permissions, truncated ZIP, bad
      # encoding) has no usable layout; anything else is a bug
      err isa Union{SystemError,Base.IOError,EOFError,ArgumentError} || rethrow()
      false
    end
    _WEBUI_LAYOUT_PROBE[p] = (t, ans)
    ans
  end
end

"""
    _webui_line_diagram_button(href; class, title) -> String

The Line diagram button; the callers show it only for a case with a layout
(`_webui_case_has_layout`). With a registered renderer a link
that opens `href` in its own window; without one a button that opens the
info box, followed by the closed box itself. Decided per call, so a renderer
loaded into a running Web UI shows up on the next page.
"""
function _webui_line_diagram_button(href::AbstractString; class::AbstractString = "button", title::AbstractString = "")::String
  t = isempty(title) ? "" : string(" title=\"", _webui_escape(title), "\"")
  layout_renderer() === nothing || return string("<a class=\"", class, "\" href=\"", href, "\" target=\"_blank\"", t, ">Line diagram</a>")
  return string("<button type=\"button\" class=\"", class, "\"", t, " onclick=\"document.getElementById('line-diagram-info').showModal()\">Line diagram</button>", _webui_line_diagram_info_html())
end

# a minimal JSON writer for the page script: strings, numbers, vectors and
# dictionaries; "<" is escaped so no text can close the script element
_webui_json(s::AbstractString)::String = string("\"", replace(String(s), "\\" => "\\\\", "\"" => "\\\"", "<" => "\\u003c", "\n" => " ", "\r" => " ", "\t" => " "), "\"")
_webui_json(x::Union{Bool,Integer})::String = string(x)
_webui_json(::Nothing)::String = "null"
# JSON has no NaN and no infinity
_webui_json(x::AbstractFloat)::String = isfinite(x) ? string(x) : "null"
_webui_json(v::AbstractVector)::String = string("[", join((_webui_json(x) for x in v), ","), "]")
_webui_json(d::AbstractDict)::String = string("{", join((string(_webui_json(string(k)), ":", _webui_json(v)) for (k, v) in d), ","), "}")
# the answer to a request of a page script
_webui_json_response(d::AbstractDict; status::Integer = 200) = SparlectraWebUIResponse(status, _webui_json(d); content_type = "application/json; charset=utf-8")

"""
    render_line_diagram_page(net; title, diagram, boxes, has_run, base_query, renderer, operate_action, fault_url) -> String

The page of the line diagram: a chooser when the layout has more than one
diagram, the SVG of diagram `diagram` drawn by `renderer` (the renderer
registered with `register_layout_renderer!`), and a value box per clicked
element with the content of `boxes` (see `_webui_diagram_boxes`): the set
values and, with `has_run`, a result column. At most four boxes are open
side by side; a fifth click closes the oldest, a click on an element already
shown marks its box. The set values and results are in the page. With
`operate_action` (the operate route of a finished run) the box of a switch with a
name (its mRID, or the id in a case file) opens or closes it, and the box of a
transformer has a field per tap changer. The page collects these changes, lists
them in its head and draws them, and one Recompute button posts them all: the
run is repeated with them. They stay while the diagram is changed or reloaded.
With `fault_url` (the short-circuit route up to the bus name) the box of a bus has
a button that computes the three-phase fault there.
Throws `ArgumentError` when no renderer is registered.
"""
function render_line_diagram_page(net::Net; title::AbstractString, diagram::Int = 1, boxes::AbstractDict = Dict{String,Dict{String,Any}}(), has_run::Bool = false, base_query::AbstractString = "", renderer = layout_renderer(), operate_action::AbstractString = "", fault_url::AbstractString = "")::String
  renderer === nothing && throw(ArgumentError("render_line_diagram_page: no layout renderer is registered"))
  L = net.layout
  esc = _webui_escape
  chooser = ""
  if length(L.diagrams) > 1
    opts = join((string("<option value=\"", k, "\"", k == diagram ? " selected" : "", ">", esc(d.name), "</option>") for (k, d) in enumerate(L.diagrams)), "")
    chooser = string("<form method=\"get\" class=\"ld-chooser\">", base_query, "<label>Diagram <select name=\"diagram\" onchange=\"this.form.submit()\">", opts, "</select></label></form>")
  end
  # the renderer package is loaded after the Web UI code was compiled, so
  # its method is newer than the world of this handler
  svg = Base.invokelatest(renderer, net; diagram = diagram, width = 1600)
  note = has_run ? "Click an element for its set values and the results of the run." : "Click an element for its set values. Results appear after a run (Line diagram button on the run result page)."
  isempty(operate_action) || (note *= " Set switches, taps, loads, infeeds, limits and branch parameters in their boxes; Recompute calculates all changes together.")
  changes = isempty(operate_action) ? "" : string("<form id=\"ld-changes\" method=\"post\" action=\"", esc(operate_action), "\" hidden><input type=\"hidden\" name=\"changes\"><button type=\"submit\" id=\"ld-recompute\">Recompute</button><button type=\"button\" id=\"ld-discard\">Discard all</button><span id=\"ld-state\"></span><span id=\"ld-list\"></span></form>")
  return string("""<!DOCTYPE html><html><head><meta charset="utf-8"><title>Line diagram: """, esc(title), """</title>
<style>
body { margin: 0; background: #0b0f14; color: #e6edf3; font-family: sans-serif; font-size: 14px; }
.ld-head { position: sticky; top: 0; display: flex; flex-wrap: wrap; gap: 6px 16px; align-items: center; padding: 6px 12px; background: #161b22; border-bottom: 1px solid #30363d; z-index: 2; }
.ld-note { color: #8b949e; }
.ld-sel { stroke: #ffd33d !important; }
.ld-chg { stroke: #ff7b00 !important; }
.ld-chooser { margin: 0; }
#ld-changes { flex-basis: 100%; margin: 0; display: flex; flex-wrap: wrap; gap: 6px 8px; align-items: center; }
#ld-changes[hidden] { display: none; }
#ld-changes button { background: #21262d; color: #e6edf3; border: 1px solid #30363d; padding: 3px 10px; font: 13px sans-serif; cursor: pointer; }
#ld-changes #ld-recompute { background: #1a7f37; font-weight: bold; }
#ld-changes button:hover { border-color: #ffd33d; }
#ld-changes.ld-busy button { pointer-events: none; opacity: 0.5; }
#ld-state { color: #ffd33d; }
#ld-state a { color: #58a6ff; }
#ld-list { display: flex; flex-wrap: wrap; gap: 6px; max-height: 5.5em; overflow-y: auto; }
#ld-list button { border-color: #ff7b00; font: 12px monospace; padding: 2px 6px; }
#ld-svg svg { width: 100%; height: auto; display: block; }
#ld-boxes { position: fixed; top: 44px; right: 10px; display: flex; flex-direction: row-reverse; flex-wrap: wrap; align-items: flex-start; gap: 8px; max-width: calc(100vw - 20px); pointer-events: none; z-index: 3; }
.ld-vbox { background: #161b22; color: #e6edf3; border: 1px solid #30363d; padding: 8px 10px; font: 12px monospace; min-width: 260px; pointer-events: auto; transition: border-color 0.2s; }
.ld-vbox.ld-hit { border-color: #ffd33d; }
.ld-vbox a { color: #58a6ff; float: right; margin-left: 12px; }
.ld-vbox table { margin-top: 6px; border-collapse: collapse; }
.ld-vbox th, .ld-vbox td { padding: 1px 8px 1px 0; text-align: left; vertical-align: top; }
.ld-vbox th { color: #8b949e; font-weight: normal; }
.ld-vbox td.ld-sec { padding-top: 6px; color: #8b949e; }
.ld-vbox .ld-op { margin-top: 6px; }
.ld-vbox .ld-fault-note { max-width: 32em; white-space: normal; margin-top: 4px; }
.ld-vbox summary { margin-top: 8px; cursor: pointer; }
.ld-vbox button { background: #21262d; color: #e6edf3; border: 1px solid #30363d; padding: 3px 8px; font: 12px sans-serif; cursor: pointer; }
.ld-vbox button:hover { border-color: #ffd33d; }
.ld-vbox input { background: #0b0f14; color: #e6edf3; border: 1px solid #30363d; padding: 3px; font: 12px monospace; width: 6.5em; margin: 0 4px; }
</style></head><body>
<div class="ld-head"><strong>""", esc(title), "</strong> ", chooser, """<span class="ld-note">""", esc(note), """</span>""", changes, """</div>
<div id="ld-svg">""", svg, """</div>
<div id="ld-boxes"></div>
<script>
const B = """, _webui_json(boxes), """;
const RUN = """, has_run ? "true" : "false", """;
const OPERATE_URL = """, _webui_json(operate_action), """;
const FAULT_URL = """, _webui_json(fault_url), """;
// a click opens a box next to the boxes already open: at most four, a fifth
// closes the oldest; a second click on an element already shown marks its box
const MAX_BOXES = 4;
const shown = [];
const row = document.getElementById('ld-boxes');
function mark(el, on) {
  [el].concat(Array.from(el.querySelectorAll('*'))).forEach(function (c) { c.classList.toggle('ld-sel', on); });
}
function cell(tag, text, cls) {
  const c = document.createElement(tag);
  c.textContent = text;
  if (cls) { c.className = cls; }
  return c;
}
function closeBox(b) {
  const i = shown.indexOf(b);
  if (i < 0) { return; }
  shown.splice(i, 1);
  b.div.remove();
  mark(b.el, false);
}
// the changes to compute, "switch:<name>", "tap:<name>" or "unit:<name>" to the new value and
// the text of the list; kept per run, so another diagram of the case or a
// reload does not lose them
const CHANGES = new Map(OPERATE_URL ? JSON.parse(sessionStorage.getItem('changes ' + OPERATE_URL) || '[]') : []);
function setChange(key, value, text) {
  if (value === null) { CHANGES.delete(key); } else { CHANGES.set(key, {value: value, text: text}); }
  showChanges();
}
function showChanges() {
  if (!OPERATE_URL) { return; }
  sessionStorage.setItem('changes ' + OPERATE_URL, JSON.stringify(Array.from(CHANGES)));
  const form = document.getElementById('ld-changes');
  const list = document.getElementById('ld-list');
  form.hidden = CHANGES.size === 0;
  form.elements.changes.value = Array.from(CHANGES, function (c) { return c[0] + '=' + c[1].value; }).join('\\n');
  document.getElementById('ld-recompute').textContent = 'Recompute (' + CHANGES.size + ')';
  list.replaceChildren();
  CHANGES.forEach(function (c, key) {
    const b = cell('button', c.text + ' \u00d7');
    b.type = 'button';
    b.title = 'Take this change back';
    b.addEventListener('click', function () { setChange(key, null); });
    list.appendChild(b);
  });
  // the drawing: a changed switch in its new position, changed elements orange
  document.querySelectorAll('#ld-svg [data-kind]').forEach(function (el) {
    const mrid = el.getAttribute('data-mrid');
    const sw = mrid && CHANGES.get('switch:' + mrid);
    const box = mrid ? null : B[el.getAttribute('data-kind') + ':' + el.getAttribute('data-index')];
    const on = Boolean(sw) || Boolean(box && box.taps && box.taps.some(function (t) { return CHANGES.has('tap:' + t.name); })) || Boolean(box && box.inputs && box.inputs.some(function (v) { return CHANGES.has(v.kind + ':' + v.name); }));
    if (mrid) { el.style.fill = sw ? (sw.value === 'open' ? '#0b0f14' : '#e6edf3') : ''; }
    [el].concat(Array.from(el.querySelectorAll('*'))).forEach(function (c) { c.classList.toggle('ld-chg', on); });
  });
  row.style.top = document.querySelector('.ld-head').offsetHeight + 8 + 'px';
  shown.forEach(function (b) { b.refresh.forEach(function (f) { f(); }); });
}
// a switch with a name: its position and, on the diagram of a finished run,
// a button that sets the other position
function switchForm(el, name) {
  const mrid = el.getAttribute('data-mrid');
  const was = el.getAttribute('data-open') === 'true' ? 'open' : 'closed';
  const div = cell('div', '', 'ld-op');
  const text = cell('div', '');
  const b = cell('button', '');
  b.type = 'button';
  function now() { const c = CHANGES.get('switch:' + mrid); return c ? c.value : was; }
  function show() {
    text.textContent = 'position: ' + now() + (now() === was ? '' : ' (not computed yet)');
    b.textContent = now() === 'open' ? 'Close' : 'Open';
  }
  b.addEventListener('click', function () {
    const next = now() === 'open' ? 'closed' : 'open';
    setChange('switch:' + mrid, next === was ? null : next, name + ' ' + next);
  });
  div.appendChild(text);
  if (OPERATE_URL) { div.appendChild(b); }
  show();
  return {div: div, show: show};
}
// one tap changer of a transformer: the step with - and + and its effect on
// ratio and angle. A changer its controller moves is held as soon as a step
// is set, also at the step it stands at.
function tapForm(tap, name) {
  const key = 'tap:' + tap.name;
  const div = cell('div', '', 'ld-op');
  const step = document.createElement('input');
  step.type = 'number'; step.min = tap.low; step.max = tap.high; step.step = 1;
  const effect = cell('div', '');
  function valid(v) { return Number.isInteger(v) && v >= tap.low && v <= tap.high; }
  function show() {
    const c = CHANGES.get(key);
    if (document.activeElement !== step || c) { step.value = c && c.value !== 'case' ? c.value : tap.step; }
    effect.textContent = c && c.value === 'case' ? 'back to the step and the control of the case' : tap.effect[Number(step.value) - tap.low] || '';
  }
  function set(v) {
    setChange(key, v === tap.step && !tap.automatic ? null : String(v), name + ' ' + tap.label + ' ' + v);
  }
  function move(d) {
    const b = cell('button', d < 0 ? '-' : '+');
    b.type = 'button';
    b.addEventListener('click', function () { set(Math.min(tap.high, Math.max(tap.low, Math.round(Number(step.value)) + d))); });
    return b;
  }
  step.addEventListener('input', function () {
    const v = step.value === '' ? NaN : Number(step.value);
    if (valid(v)) { set(v); return; }
    setChange(key, null);
    effect.textContent = 'a whole step, ' + tap.low + ' .. ' + tap.high;
  });
  div.append(cell('span', tap.label + ' '), move(-1), step, move(1));
  if (tap.held) {
    const back = cell('button', 'Back to the case');
    back.type = 'button';
    back.addEventListener('click', function () { step.blur(); setChange(key, 'case', name + ' ' + tap.label + ' as in the case'); });
    div.append(' ', back);
  }
  div.appendChild(effect);
  show();
  return {div: div, show: show};
}
// one given value of a load, infeed, line or transformer; a limit without a
// value shows an empty field
function valueForm(given, name) {
  const key = given.kind + ':' + given.name;
  const div = cell('div', '', 'ld-op');
  const field = document.createElement('input');
  field.type = 'number'; field.step = 'any';
  const what = given.name.slice(given.name.lastIndexOf('.') + 1);
  const bad = function (v) {
    if (what === 'vm') { return v >= 0.5 && v <= 1.5 ? '' : 'a value in pu, 0.5 .. 1.5'; }
    if (what === 'rating') { return v > 0 ? '' : 'a positive number in MVA'; }
    return Number.isFinite(v) ? '' : 'a number in ' + given.unit;
  };
  if (what === 'vm') { field.min = 0.5; field.max = 1.5; field.step = 0.005; }
  if (given.kind === 'branch') { field.style.width = '10em'; }
  const note = cell('div', '');
  function show() {
    const c = CHANGES.get(key);
    if (document.activeElement !== field) { field.value = c && c.value !== 'case' ? c.value : given.value === null ? '' : given.value; }
    note.textContent = !c ? '' : c.value === 'case' ? 'back to the value of the case' : 'was ' + (given.value === null ? 'no limit' : given.value + ' ' + given.unit) + ' (not computed yet)';
  }
  field.addEventListener('input', function () {
    const v = field.value === '' ? NaN : Number(field.value);
    if (Number.isFinite(v) && !bad(v)) {
      setChange(key, v === given.value ? null : String(v), name + ' ' + given.label + ' ' + v + ' ' + given.unit);
      return;
    }
    setChange(key, null);
    note.textContent = field.value === '' && given.value === null ? '' : bad(v);
  });
  div.append(cell('span', given.label + ' '), field, cell('span', given.unit));
  if (given.held) {
    const back = cell('button', 'Back to the case');
    back.type = 'button';
    back.addEventListener('click', function () { field.blur(); setChange(key, 'case', name + ' ' + given.label + ' as in the case'); });
    div.append(' ', back);
  }
  div.appendChild(note);
  show();
  return {div: div, show: show, branch: given.kind === 'branch'};
}
// the three-phase fault at a bus, computed on request for the network as
// drawn; changes that wait for Recompute are not part of it
function faultForm(bus) {
  const div = cell('div', '', 'ld-op');
  const b = cell('button', 'Short circuit');
  b.type = 'button';
  const out = cell('div', '');
  function line(text) { out.appendChild(cell('div', text, 'ld-fault-note')); }
  function table(title, rows) {
    const tab = document.createElement('table');
    [[title, 'max', 'min']].concat(rows).forEach(function (r, n) {
      const tr = document.createElement('tr');
      r.forEach(function (c) { tr.appendChild(cell(n ? 'td' : 'th', c)); });
      tab.appendChild(tr);
    });
    out.appendChild(tab);
  }
  b.addEventListener('click', function () {
    b.disabled = true;
    out.replaceChildren(document.createTextNode('computing ...'));
    fetch(FAULT_URL + encodeURIComponent(bus), {cache: 'no-store'}).then(function (r) { return r.json(); }).then(function (f) {
      out.replaceChildren();
      if (f.message) { line(f.message); }
      if (f.rows) { table('', f.rows); }
      if (f.fed_by && f.fed_by.length) { table("Ik'' fed by", f.fed_by); }
      if (f.through && f.through.length) { table('Through the couplers', f.through); }
      if (f.through_note) { line(f.through_note); }
      if (CHANGES.size) { line('Without the changes that are not computed yet.'); }
      if (f.notes && f.notes.length) {
        const more = document.createElement('details');
        more.appendChild(cell('summary', 'Assumptions (' + f.notes.length + ')'));
        f.notes.forEach(function (t) { more.appendChild(cell('div', t, 'ld-fault-note')); });
        out.appendChild(more);
      }
    }).catch(function () { out.replaceChildren(document.createTextNode('The Web UI does not answer.')); }).finally(function () { b.disabled = false; });
  });
  div.append(b, out);
  return {div: div, show: function () {}};
}
function openBox(key, el) {
  const known = shown.find(function (b) { return b.key === key; });
  if (known) {
    known.div.classList.add('ld-hit');
    setTimeout(function () { known.div.classList.remove('ld-hit'); }, 600);
    return;
  }
  if (shown.length >= MAX_BOXES) { closeBox(shown[0]); }
  const t = el.querySelector('title');
  const box = B['end:' + el.getAttribute('data-mrid')] || B[el.getAttribute('data-kind') + ':' + el.getAttribute('data-index')] || {title: t ? t.textContent : key, rows: []};
  const div = document.createElement('div');
  div.className = 'ld-vbox';
  const close = cell('a', 'close');
  close.href = '#';
  div.appendChild(close);
  div.appendChild(cell('b', box.title));
  if (box.rows.length) {
    const tab = document.createElement('table');
    const head = document.createElement('tr');
    head.appendChild(cell('th', ''));
    head.appendChild(cell('th', 'set'));
    if (RUN) { head.appendChild(cell('th', 'result')); }
    tab.appendChild(head);
    box.rows.forEach(function (r) {
      const tr = document.createElement('tr');
      if (r.length === 1) {
        const c = cell('td', r[0], 'ld-sec');
        c.colSpan = RUN ? 3 : 2;
        tr.appendChild(c);
      } else {
        tr.appendChild(cell('td', r[0]));
        tr.appendChild(cell('td', r[1]));
        if (RUN) { tr.appendChild(cell('td', r[2])); }
      }
      tab.appendChild(tr);
    });
    div.appendChild(tab);
  }
  const forms = el.getAttribute('data-mrid') ? [switchForm(el, box.title)] : OPERATE_URL ? (box.taps || []).map(function (t) { return tapForm(t, box.title); }).concat((box.inputs || []).map(function (v) { return valueForm(v, box.title + (box.at || '')); })) : [];
  if (FAULT_URL && box.bus) { forms.push(faultForm(box.bus)); }
  // the five parameters of a branch are folded, so the box stays short; open
  // when one of them is changed or was set for this run
  const params = (box.inputs || []).filter(function (v) { return v.kind === 'branch'; });
  let fold = div;
  forms.forEach(function (f) {
    if (f.branch && fold === div) {
      fold = document.createElement('details');
      fold.open = params.some(function (v) { return v.held || CHANGES.has('branch:' + v.name); });
      fold.appendChild(cell('summary', 'Set parameters and rating'));
      div.appendChild(fold);
    }
    (f.branch ? fold : div).appendChild(f.div);
  });
  row.appendChild(div);
  const b = {key: key, el: el, div: div, refresh: forms.map(function (f) { return f.show; })};
  close.addEventListener('click', function (ev) { ev.preventDefault(); closeBox(b); });
  shown.push(b);
  mark(el, true);
}
document.getElementById('ld-svg').addEventListener('click', function (ev) {
  // the wide pointer target of a thin element stands for the element after it
  const hit = ev.target.classList.contains('sld-hit') ? ev.target.nextElementSibling : ev.target;
  let el = hit && hit.closest('[data-kind],[data-link]');
  // the line of a coupler stands for its switch
  const link = el && el.getAttribute('data-link');
  if (link) { el = Array.from(document.querySelectorAll('#ld-svg [data-index="' + link + '"]')).find(function (e) { return e.getAttribute('data-kind') === 'switch'; }); }
  if (!el) { return; }
  // a switch the import did not keep has index 0: its mRID tells it apart
  const mrid = el.getAttribute('data-mrid');
  openBox(mrid ? 'switch:' + mrid : el.getAttribute('data-kind') + ':' + el.getAttribute('data-index'), el);
});
if (OPERATE_URL) {
  const form = document.getElementById('ld-changes');
  const state = document.getElementById('ld-state');
  document.getElementById('ld-discard').addEventListener('click', function () { CHANGES.clear(); showChanges(); });
  // Recompute stays on the diagram: the run starts in the background, and
  // when it has finished the diagram of the new run takes the place of this
  // one, with the same zoom, mode, scroll position and boxes. A run that
  // fails leaves this diagram and its changes as they are.
  function ended(text, run) {
    form.classList.remove('ld-busy');
    state.replaceChildren(document.createTextNode(text + ' '));
    if (run) {
      const a = cell('a', 'Open the run');
      a.href = run;
      state.appendChild(a);
    }
  }
  function wait(job) {
    fetch(job.state, {cache: 'no-store'}).then(function (r) { return r.json(); }).then(function (s) {
      if (s.active) { setTimeout(function () { wait(job); }, 400); return; }
      if (!s.success) { ended(s.message || 'The run ended as ' + s.status + '.', job.result); return; }
      const svg = document.querySelector('#ld-svg svg');
      const vb = svg.viewBox.baseVal;
      const mode = svg.classList.contains('sld-hv') ? 'heat=v&' : svg.classList.contains('sld-hl') ? 'heat=l&' : '';
      sessionStorage.removeItem('changes ' + OPERATE_URL);
      sessionStorage.setItem('ld-view', JSON.stringify({path: job.diagram, x: window.scrollX, y: window.scrollY, boxes: shown.map(function (b) { return [b.key, b.el.getAttribute('data-mrid')]; })}));
      location.replace(job.diagram + location.search + '#' + mode + 'zoom=' + (svg.width.baseVal.value / vb.width).toFixed(4) + '@' + (vb.x + vb.width / 2).toFixed(1) + ',' + (vb.y + vb.height / 2).toFixed(1));
    }).catch(function () { ended('The Web UI does not answer.', job.result); });
  }
  form.addEventListener('submit', function (ev) {
    ev.preventDefault();
    form.classList.add('ld-busy');
    state.textContent = 'computing ...';
    fetch(OPERATE_URL, {method: 'POST', body: new URLSearchParams({changes: form.elements.changes.value})}).then(function (r) { return r.json(); }).then(function (job) {
      if (job.state) { wait(job); } else { ended(job.message || 'The run did not start.'); }
    }).catch(function () { ended('The Web UI does not answer.'); });
  });
  showChanges();
}
// after Recompute: the boxes that were open and the scroll position
const view = JSON.parse(sessionStorage.getItem('ld-view') || 'null');
if (view && view.path === location.pathname) {
  sessionStorage.removeItem('ld-view');
  const drawn = Array.from(document.querySelectorAll('#ld-svg [data-kind]'));
  view.boxes.forEach(function (b) {
    const el = drawn.find(function (e) { return b[1] ? e.getAttribute('data-mrid') === b[1] : e.getAttribute('data-kind') + ':' + e.getAttribute('data-index') === b[0]; });
    if (el) { openBox(b[0], el); }
  });
  window.scrollTo(view.x, view.y);
}
</script></body></html>""")
end

# The case a diagram shows and the positions and values it is drawn with:
# those of the run `run_id`, or none for the case `query["casefile"]`.
# `missing_message` says why there is no case to read.
function _webui_diagram_source(query::AbstractDict, run_id::AbstractString, case_directory)::NamedTuple
  casefile = String(get(query, "casefile", ""))
  output_dir = ""
  finished = false
  if isempty(run_id)
    # the user's case folder, the scratch space, then the shipped cases
    # (read in place); the message names every place searched
    located, searched = _webui_locate_case(casefile, case_directory)
    case_path = something(located, "")
    missing_message = _webui_case_not_found_message(casefile, searched)
  else
    job = get_webui_powerflow_job(run_id)
    text(v) = (v === nothing || v === missing) ? "" : String(strip(string(v)))
    case_path = text(get(job, "resolved_casefile", nothing))
    isempty(case_path) && (case_path = text(get(job, "casefile", nothing)))
    output_dir = text(get(job, "output_dir", nothing))
    finished = !(lowercase(text(get(job, "status", ""))) in _WEBUI_ACTIVE_RUN_STATUSES)
    missing_message = "Case not found: $(case_path)"
  end
  (isfile(case_path) || isdir(case_path)) && (missing_message = "")
  run_list(read, args...) = isempty(output_dir) || !isempty(missing_message) ? String[] : read(output_dir, args...)
  values = (switch_positions = run_list(_webui_run_switch_positions, case_path), tap_positions = run_list(_webui_run_tap_positions), setpoints = run_list(_webui_run_unit_setpoints), parameters = run_list(_webui_run_branch_parameters))
  return (; case_path, output_dir, finished, missing_message, values)
end

"""
    handle_line_diagram(query; run_id, output_root, case_directory, config_file) -> SparlectraWebUIResponse

The line diagram of the case `query["casefile"]`, or with `run_id` of the
case of that run with its values; a finished run is drawn with the switch
and tap positions and the setpoints it ran with, and its switches, tap
changers, loads and infeeds can be operated (see `handle_line_diagram_operate`). Without a registered layout renderer the
page of the info box (the buttons open the box in place; this answers a
bookmarked or typed address); for a case without a layout a page that says
so.
"""
function handle_line_diagram(query::AbstractDict; run_id::AbstractString = "", output_root::AbstractString = default_webui_output_root(), case_directory = nothing, config_file::AbstractString = "")::SparlectraWebUIResponse
  # first, before any case or run is looked up: without a renderer nothing
  # below can be shown
  renderer = layout_renderer()
  renderer === nothing && return _webui_html(string("<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Line diagram</title><link rel=\"stylesheet\" href=\"/static/sparlectra.css\"></head><body>", _webui_line_diagram_info_html(open = true), "</body></html>"))
  shown = _webui_diagram_source(query, run_id, case_directory)
  (; case_path, output_dir) = shown
  message(msg) = _webui_html(string("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Line diagram</title></head><body style=\"font-family:sans-serif\"><p>", _webui_escape(msg), "</p></body></html>"); status = 404)
  isempty(shown.missing_message) || return message(shown.missing_message)
  net = _webui_layout_net(case_path, config_file; shown.values...)
  net.layout === nothing && return message("The case $(basename(case_path)) has no diagram layout. A CGMES delivery with a DL profile or an SCF file with a sparlectra.layout block has one; an SCF file written by another program has none.")
  diagram = something(tryparse(Int, String(get(query, "diagram", "1"))), 1)
  1 <= diagram <= length(net.layout.diagrams) || (diagram = 1)
  (; tap_positions, setpoints, parameters) = shown.values
  boxes = _webui_diagram_boxes(net, output_dir; tap_positions, setpoints, parameters)
  # into a copy: `net` is kept for the next page, also for that of the case
  isempty(output_dir) || (net = _webui_put_run_values!(deepcopy(net), output_dir))
  run_url = "/powerflow/result/$(_webui_urlencode(run_id))"
  operate_action = (!isempty(run_id) && shown.finished) ? run_url * "/operate" : ""
  casefile = String(get(query, "casefile", ""))
  base_query = isempty(run_id) ? string("<input type=\"hidden\" name=\"casefile\" value=\"", _webui_escape(casefile), "\">") : ""
  fault_url = isempty(run_id) ? "/powerflow/line-diagram/short-circuit?casefile=$(_webui_urlencode(casefile))&bus=" : shown.finished ? run_url * "/short-circuit?bus=" : ""
  return _webui_html(render_line_diagram_page(net; title = basename(case_path), diagram, boxes, has_run = !isempty(output_dir), base_query, renderer, operate_action, fault_url))
end

# the voltage and current rows of the three-phase fault at one bus, from the
# rows of the maximum and the minimum case
function _webui_fault_rows(worst::NamedTuple, least::NamedTuple)::Vector{Vector{String}}
  text(x, digits, unit) = isfinite(x) ? string(_webui_fmt(x, digits), unit) : "-"
  return [[label, text(getproperty(worst, field), digits, unit), text(getproperty(least, field), digits, unit)] for (label, field, digits, unit) in (("Ik''", :ik_kA, 3, " kA"), ("ip", :ip_kA, 3, " kA"), ("Sk''", :sk_MVA, 1, " MVA"))]
end

# what feeds the fault, one row per line, transformer and source at the bus
# with its current in the maximum and the minimum case, the largest first; an
# element on another busbar of the same node names this busbar
function _webui_fault_feeds(worst::AbstractVector, least::AbstractVector, bus::AbstractString)::Vector{Vector{String}}
  key(f) = (f.kind, f.name, f.busbar, f.branch_idx)
  text(f) = f === nothing ? "-" : string(_webui_fmt(f.ik_kA, 3), " kA")
  low = Dict(key(f) => f for f in least)
  known = Set(key(f) for f in worst)
  return map(vcat(worst, filter(f -> !(key(f) in known), least))) do f
    name = isempty(f.remote_bus) ? string(f.name, isempty(f.busbar) ? "" : " (" * replace(String(f.kind), "_" => " ") * ")") : string(f.name, " from ", f.remote_bus)
    [f.busbar in ("", bus) ? name : string(name, " at ", f.busbar), key(f) in known ? text(f) : "-", text(get(low, key(f), nothing))]
  end
end

# the currents through the closed couplers at the bus, the largest first, each
# with its busbars in the direction of the current of the maximum case; a
# coupler in a ring is marked, one without current left out
function _webui_fault_couplers(worst::AbstractVector, least::AbstractVector)::Vector{Vector{String}}
  low = Dict(f.link_idx => f for f in least)
  text(f) = f === nothing ? "-" : string(_webui_fmt(f.ik_kA, 3), " kA")
  shown = filter(f -> max(f.ik_kA, get(low, f.link_idx, f).ik_kA) >= 0.0005, worst)
  return [[string(f.name, ", ", f.from_bus, " to ", f.to_bus, f.ring ? " (ring)" : ""), text(f), text(get(low, f.link_idx, nothing))] for f in shown]
end

# the case imported last for a fault, with what it was imported for: the next
# bus of the same diagram does not read the files again
const _WEBUI_FAULT_CASE = Ref{Any}(nothing)
const _WEBUI_FAULT_CASE_LOCK = ReentrantLock()

function _webui_fault_case(path::AbstractString, config_file::AbstractString; values...)::Sparlectra.ImportedCase
  cfg = _webui_diagram_config(path, config_file; values...)
  key = (String(path), mtime(path), NamedTuple(values), cfg.shortcircuit)
  return lock(_WEBUI_FAULT_CASE_LOCK) do
    kept = _WEBUI_FAULT_CASE[]
    (kept !== nothing && isequal(kept[1], key)) && return kept[2]
    imported = _with_kept_documents(() -> import_case(String(path), cfg; run_kind = :short_circuit), _switch_memory(path))
    _WEBUI_FAULT_CASE[] = (key, imported)
    return imported
  end
end

"""
    handle_line_diagram_short_circuit(query; run_id, case_directory, config_file) -> SparlectraWebUIResponse

GET /powerflow/result/<run_id>/short-circuit?bus=<name> and
/powerflow/line-diagram/short-circuit?casefile=<case>&bus=<name>, the button
Short circuit in the box of a bus: the three-phase fault at that bus alone
([`runShortCircuit!`](@ref), maximum and minimum case) in the network as the
diagram shows it, with the positions and values of the run and the
short-circuit settings of the case. No run is started and no file is written.
The answer is JSON: `rows` with Ik'', ip and Sk'' (`[quantity, max, min]`),
`notes` with the substituted or missing source data and a `message` when the
maximum is a lower bound; or a `message` alone when nothing can be computed.
`fed_by` has the lines, transformers and sources at the bus with their currents
(`[element, max, min]`), `through` the currents through the closed couplers at
the bus, with a `through_note` when a ring of couplers leaves the split open.
"""
function handle_line_diagram_short_circuit(query::AbstractDict; run_id::AbstractString = "", case_directory = nothing, config_file::AbstractString = "")::SparlectraWebUIResponse
  refuse(status, message) = _webui_json_response(Dict("message" => message); status)
  bus = String(get(query, "bus", ""))
  isempty(bus) && return refuse(400, "No bus given.")
  shown = _webui_diagram_source(query, run_id, case_directory)
  isempty(shown.missing_message) || return refuse(404, shown.missing_message)
  # asked first: it reads the file only once and saves the import
  _webui_case_has_short_circuit_data(shown.case_path) || return refuse(422, "The case has no short-circuit data of its sources.")
  row_max, row_min, fed_by, through, in_ring = try
    imported = _webui_fault_case(shown.case_path, config_file; shown.values...)
    source = get(imported.provenance, "cgmes_result", imported.net)
    state = _sc_source_data_state(source isa Net ? source.sc_sources : source.shortcircuit)
    (state.total == 0 || state.refused) && return refuse(422, _SC_NO_DATA_MESSAGE)
    c_factor, _ = _sc_study_c_factor(imported.config, imported.studies.short_circuit)
    # one bus: a single solve, not the pass over the whole matrix
    sc_max, sc_min, _ = _sc_max_min(source, imported.config, c_factor; buses = [bus], sweep_method = :solves, contributions = true)
    only(sc_max.rows), only(sc_min.rows), _webui_fault_feeds(sc_max.contributions, sc_min.contributions, bus), _webui_fault_couplers(sc_max.coupler_currents, sc_min.coupler_currents), any(f -> f.ring, sc_max.coupler_currents)
  catch err
    # a run being aborted stops this evaluation as well
    err isa PowerFlowAborted && return refuse(409, "Stopped, because a run was aborted. Please try again.")
    _webui_unexpected_failure(err, _WEBUI_CGMES_READ_FAILURES, "the short circuit at bus $(bus)")
    return refuse(422, sprint(showerror, err))
  end
  row_max.status === :isolated && return refuse(200, "The bus is isolated.")
  row_max.status === :no_source && return refuse(200, "No short-circuit source feeds this bus.")
  answer = Dict{String,Any}("rows" => _webui_fault_rows(row_max, row_min), "fed_by" => fed_by, "through" => through, "notes" => union(row_max.reasons, row_min.reasons))
  (in_ring && !isempty(through)) && (answer["through_note"] = "Ring of couplers: the network does not fix how the current splits.")
  row_max.lower_bound && (answer["message"] = "The maximum is a lower bound: a source without data is left out.")
  return _webui_json_response(answer)
end

# one change of the line diagram, "switch:<name>=open", "switch:<name>=closed",
# "tap:<name>=<step>", "unit:<name>.p=<MW>" (".q" in Mvar, ".vm" in pu) or
# "=case" for the last two, as (kind, name, value); `nothing` for any other text
function _webui_parse_operation(text::AbstractString)::Union{Nothing,Tuple{Symbol,String,String}}
  m = match(r"^(switch|tap|unit|branch):(.+)=([^=]+)$", strip(text))
  m === nothing && return nothing
  kind, name, value = Symbol(m.captures[1]), String(strip(m.captures[2])), String(strip(m.captures[3]))
  valid = if kind === :switch
    value in ("open", "closed")
  elseif kind === :tap
    value == "case" || tryparse(Int, value) !== nothing
  else
    number = tryparse(Float64, value)
    occursin(kind === :unit ? r".\.(p|q|vm|qmin|qmax)$" : r".\.(r|x|g|b|rating)$", name) && (value == "case" || (number !== nothing && isfinite(number)))
  end
  return valid && !isempty(name) ? (kind, name, value) : nothing
end

"""
    handle_line_diagram_operate(run_id, form; output_root, application_root, case_directory, runner, operation_log) -> SparlectraWebUIResponse

POST /powerflow/result/<run_id>/operate, the Recompute button on the line
diagram of a finished run. `form["changes"]` holds one change per line:
`switch:<name>=open` or `=closed`, `tap:<name>=<step>` to hold a tap changer
at a step, `tap:<name>=case` to give it back to the case (its position there,
its controller acts again), `unit:<name>.p=<MW>`, `.q=<Mvar>`, `.vm=<pu>`,
`.qmin=<Mvar>` or `.qmax=<Mvar>` to set a load or infeed, `branch:<name>.r=<pu>`
(also x, g, b) or `.rating=<MVA>` to set a line or transformer, `=case` for its value in the case. The run is repeated once, with its recorded
settings and the switch and tap positions it ran with plus these
(`cgmes_import.switch_positions` of a CGMES delivery, `model.switch_positions`
of a case file, `model.tap_positions`, `model.unit_setpoints`,
`model.branch_parameters`). The page asks from its script and stays open, so
the answer is JSON: the addresses of the new run (`result`), of its state
(`state`, see `handle_powerflow_run_state`) and of its line diagram
(`diagram`), or a `message` with the status of the refusal. Refused while a
run is active and when one of the changes cannot be read; the run itself
refuses a name the case does not have.
"""
function handle_line_diagram_operate(run_id::AbstractString, form::AbstractDict; output_root::AbstractString, application_root::AbstractString = _webui_application_root(), case_directory = nothing, runner = start_powerflow_run, operation_log::AbstractString = output_root)::SparlectraWebUIResponse
  run_id = basename(String(run_id))
  refuse(status, message) = _webui_json_response(Dict("message" => message); status)
  _safe_powerflow_run_id(run_id) || return refuse(400, "Unsafe run id.")
  lines = String[strip(l) for l in split(String(something(_webui_form_value(form, "changes", ""), "")), '\n') if !isempty(strip(l))]
  changes = _webui_parse_operation.(lines)
  bad = findfirst(isnothing, changes)
  isempty(lines) && return refuse(400, "No change to compute.")
  bad === nothing || return refuse(400, "Not a switch position, tap step or setpoint: $(lines[bad])")
  result = get_powerflow_result(run_id)
  outdir = String(something(get(result, "output_dir", nothing), ""))
  isdir(outdir) || return refuse(404, "The folder of run $(run_id) is not available any more.")
  _webui_active_job(; states = _POWERFLOW_WEBUI_BLOCKING_STATES) === nothing || return refuse(409, "A run is active; recompute when it has finished. The changes stay on the line diagram.")
  case_path = String(something(get(result, "resolved_casefile", nothing), get(result, "casefile", nothing), ""))
  switches, taps, setpoints, parameters = _webui_run_switch_positions(outdir, case_path), _webui_run_tap_positions(outdir), _webui_run_unit_setpoints(outdir), _webui_run_branch_parameters(outdir)
  for (kind, name, value) in changes
    if kind === :switch
      switches = _webui_switch_positions_with(switches, name, value == "open")
    elseif kind === :unit
      setpoints = _webui_tap_positions_with(setpoints, name, value == "case" ? nothing : value)
    elseif kind === :branch
      parameters = _webui_tap_positions_with(parameters, name, value == "case" ? nothing : value)
    else
      taps = _webui_tap_positions_with(taps, name, value == "case" ? nothing : parse(Int, value))
    end
  end
  rerun = Dict{String,Any}(k => v for (k, v) in _webui_run_repeat_fields(result))
  rerun[_webui_switch_field(case_path)] = join(switches, "; ")
  rerun["model_tap_positions"] = join(taps, "; ")
  rerun["model_unit_setpoints"] = join(setpoints, "; ")
  rerun["model_branch_parameters"] = join(parameters, "; ")
  started = handle_powerflow_run(rerun; default_output_root = output_root, application_root, case_directory, runner, operation_log)
  record_webui_operation!(operation_log, "line_diagram_operate"; route = "/powerflow/result/$(run_id)/operate", method = "POST", user_action = true, run_id = run_id, detail = join(lines, "; "), new_run_id = get(started, "run_id", nothing), message = get(started, "message", nothing))
  if haskey(started, "run_id") && !haskey(started, "reason")
    target = "/powerflow/result/$(_webui_urlencode(started["run_id"]))"
    return _webui_json_response(Dict("result" => target, "state" => target * "/state", "diagram" => target * "/line-diagram"))
  end
  return refuse(400, string(something(get(started, "message", nothing), "The run did not start.")))
end

"""
    handle_powerflow_run_state(run_id) -> SparlectraWebUIResponse

GET /powerflow/result/<run_id>/state, the state of a run as JSON for a page
that waits for it (the line diagram after Recompute): `status`, `active`
while the run is queued, computing or stopping, `success` once it has
finished with a result, and its `message`.
"""
function handle_powerflow_run_state(run_id::AbstractString)::SparlectraWebUIResponse
  job = get_webui_powerflow_job(basename(String(run_id)))
  text(key) = (v = get(job, key, nothing); (v === nothing || v === missing) ? "" : String(strip(string(v))))
  status = lowercase(text("status"))
  return _webui_json_response(Dict("status" => status, "active" => status in _WEBUI_ACTIVE_RUN_STATUSES, "success" => get(job, "success", false) === true, "message" => text("message")))
end
