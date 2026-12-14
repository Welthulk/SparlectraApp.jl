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

# file: test/test_powsybl_importer.jl
# purpose: the PowSyBl adapter on the five shipped bundles under
#          test/fixtures/powsybl: bundle reader failures, the flat start
#          on every fixture, the slack override, the N-1 outage of the PST,
#          the SE self-test, the short-circuit sources, the import_case
#          dispatch on both sources with the Web UI format hint, selector
#          and staging, and the tap changer sets of the state estimation.
#          The voltages, the Y-bus and the branch flows against their
#          references are in fast/ref_openloadflow.jl.

using Sparlectra
using SparlectraApp
using Test
using DelimitedFiles
using LinearAlgebra
using Random
using Dates

const _POWSYBL_FIXTURES = joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "powsybl")
const _POWSYBL_CASES = ("ieee14", "ieee57", "four_substations", "micro_grid_be", "eurostag_tie_lines")

_powsybl_fixture(case::AbstractString) = joinpath(_POWSYBL_FIXTURES, case * ".powsybl")

# reference_buses.csv of a bundle: bus-breaker id => (v_pu, v_angle_deg, component, bus-view id)
function _powsybl_reference(dir::AbstractString)
  data, header = readdlm(joinpath(dir, "reference_buses.csv"), ',', String; quotes = true, header = true)
  cols = Dict(Symbol(strip(h)) => k for (k, h) in enumerate(vec(header)))
  rows = Dict{String,NamedTuple{(:v_pu, :va, :comp, :bus_view),Tuple{Float64,Float64,Int,String}}}()
  for i in axes(data, 1)
    rows[String(data[i, cols[:bus_breaker_id]])] = (v_pu = parse(Float64, data[i, cols[:v_pu]]), va = parse(Float64, data[i, cols[:v_angle_deg]]), comp = parse(Int, data[i, cols[:synchronous_component]]), bus_view = String(data[i, cols[:id]]))
  end
  return rows
end

# The OLF reference bus per synchronous component, from the manifest.
function _powsybl_reference_buses(tables)
  refs = Dict{Int,String}()
  for c in get(get(tables.manifest, "reference", Dict()), "components", [])
    refs[Int(c["synchronous_component_num"])] = String(c["reference_bus_id"])
  end
  return refs
end

# Largest voltage and angle deviation of a solved net against the OLF
# reference; angles relative to the OLF reference bus of each component.
function _powsybl_voltage_deviation(net, tables, dir)
  ref = _powsybl_reference(dir)
  refbuses = _powsybl_reference_buses(tables)
  offsets = Dict{Int,Float64}()
  for (bus, r) in ref
    haskey(net.busDict, bus) || continue
    r.bus_view == get(refbuses, r.comp, "") && (offsets[r.comp] = net.nodeVec[net.busDict[bus]]._va_deg - r.va)
  end
  max_dv = 0.0
  max_da = 0.0
  worst = ""
  for (bus, r) in ref
    haskey(net.busDict, bus) || continue
    node = net.nodeVec[net.busDict[bus]]
    dv = abs(node._vm_pu - r.v_pu)
    da = abs(node._va_deg - r.va - get(offsets, r.comp, 0.0))
    dv > max_dv && (max_dv = dv; worst = bus)
    max_da = max(max_da, da)
  end
  return (max_dv = max_dv, max_da = max_da, worst = worst)
end

# The run configuration that reproduces OpenLoadFlow's defaults: every
# synchronous component solved, the P imbalance shared the way OLF shares
# it (participation factors of the import, proportional to max_p over the
# units with a nonzero target), and a limit switch without hysteresis.
function _powsybl_olf_config(; hysteresis_pu::Float64 = 1e-6)
  pf = PowerFlowConfig(max_iter = 60, tol = 1e-9, islands_enabled = true, qlimits = Sparlectra.QLimitConfig(hysteresis_pu = hysteresis_pu), distributed_slack = Sparlectra.DistributedSlackConfig(enabled = true, p_mode = :imported))
  return SparlectraConfig(powerflow = pf, output = OutputConfig(logfile_results = :off, startup_latency_hint = false), control = ControlConfig())
end

function run_powsybl_importer_tests()

  @testset "import_case dispatch on the bundle and the .xiidm file (ieee14)" begin (function ()
    cfg = load_sparlectra_config(Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH; reload = true)
    bundle = _powsybl_fixture("ieee14")
    ic = Sparlectra.import_case(bundle, cfg)
    @test ic.format == :powsybl
    @test ic.provenance["powsybl_report"] isa PowsyblImportReport
    @test ic.provenance["powsybl_manifest"]["case"] == "ieee14"
    ite, erg = runpf!(ic.net, 40, 1e-8, 0; method = :rectangular)
    @test erg == 0
    # the .xiidm file imports natively, whether or not the extension is loaded
    xiidm = joinpath(bundle, "ieee14.xiidm")
    @test Sparlectra.can_import_case(PowsyblAdapter, xiidm)
    ix = Sparlectra.import_case(xiidm, cfg)
    @test ix.format == :powsybl
    @test length(ix.net.nodeVec) == 14
    @test ix.provenance["powsybl_manifest"]["source"] == "Sparlectra IIDM reader"
    # the Web UI knows the format of the bundle and of the file
    @test SparlectraApp._webui_case_format_hint(bundle) == :powsybl
    @test SparlectraApp._webui_case_format_hint(xiidm) == :powsybl
    # the shipped IIDM files under data/powsybl are offered in the case
    # selector and staged into the case directory; a table bundle is a
    # test reference and not offered
    root = pkgdir(Sparlectra)
    offered = SparlectraApp._webui_bundled_scf_options(root)
    @test "ieee14.xiidm" in offered && "four_substations.xiidm" in offered && "micro_grid_be.xiidm" in offered && "ieee14_sc.xiidm" in offered
    @test !any(endswith(".powsybl"), offered)
    @test !SparlectraApp._webui_is_user_selectable_case("ieee14.powsybl")
    mktempdir() do cache
      staged = SparlectraApp._webui_stage_bundled_case!(root, cache, "ieee14.xiidm")
      @test staged == joinpath(cache, "ieee14.xiidm")
      @test isfile(staged)
      @test Sparlectra.can_import_case(PowsyblAdapter, staged)
      @test SparlectraApp._webui_stage_bundled_case!(root, cache, "ieee14.powsybl") === nothing
    end
    # every shipped file is the file of its test fixture, whose frozen
    # OpenLoadFlow reference the band tests compare against
    for case in ("ieee14", "four_substations", "micro_grid_be")
      @test read(joinpath(pkgdir(SparlectraAdapters), "data", "powsybl", case * ".xiidm")) == read(joinpath(_powsybl_fixture(case), case * ".xiidm"))
    end
    # the service entry accepts the bundle directory and the file
    run_cfg = SparlectraConfig(powerflow = PowerFlowConfig(max_iter = 40, tol = 1e-8), output = OutputConfig(logfile_results = :off, startup_latency_hint = false))
    res = run_sparlectra(casefile = bundle, config = run_cfg)
    @test res.numerical_converged
    res_file = run_sparlectra(casefile = xiidm, config = run_cfg)
    @test res_file.numerical_converged
    @test length(res_file.net.nodeVec) == 14
    # convert_case captures the network with the report in the meta
    case = convert_case(PowsyblAdapter(), bundle)
    @test case.sparlectra !== nothing
    @test haskey(case.sparlectra.meta, "powsybl_import")
    # IIDM states no frequency: the conversion writes the frequency of
    # its options (from model.nominal_frequency_hz), not the global one
    cfg60 = SparlectraConfig(model = ModelConfig(nominal_frequency_hz = 60.0))
    @test SparlectraAdapters.powsybl_adapter_options(cfg60).f_nom == 60.0
    case60 = convert_case(PowsyblAdapter(), bundle, SparlectraAdapters.powsybl_adapter_options(cfg60))
    @test case60.sparlectra.meta["f_nom"] == 60.0
    # the c1 written at 60 Hz reads back to the same susceptance
    @test Sparlectra.createYBUS(net = Sparlectra.build_net(case60; config = cfg60), sparse = true) == Sparlectra.createYBUS(net = Sparlectra.build_net(case; config = cfg60), sparse = true)
  end)() end

end
