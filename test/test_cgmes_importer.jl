# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_cgmes_importer.jl
# purpose: tests the CGMES importer on synthetic in-memory deliveries (RDF
#          reader semantics and profile classification, import-failure
#          analysis, base-voltage inference, mapping of taps, controllers,
#          machines and shunts) and on the checked-in deliveries under
#          data/cgmes_demo that tools/gen_cgmes_fixtures.jl exports
#          from the shipped cases: folder and zip import, SV and source
#          reproduction, the Stage-2 OLTC controller, the PST sign, the
#          Q-limit hull, SCF export, the service runs (API dispatch,
#          import analysis, short circuit, fixed-reference self-check).
#          On the ENTSO-E SmallGrid under test/fixtures/cgmes_smallgrid of
#          the adapters: the DY profile through the import and the service
#          run (the other SmallGrid checks are in the adapters suite).
#          Nothing is downloaded (see docs/src/cgmes_import.md).

using SparlectraAdapters.CGMESImporter:
  CGMESStore, loadCGMES, objectsOf, num, str
import ZipArchives
isdefined(@__MODULE__, :scf_roundtrip_field_diffs) || include("test_scf_support.jl")

const _CGMES_SYNTH_EQ = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:eq-model">
<md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile>
<md:Model.profile>http://entsoe.eu/CIM/EquipmentShortCircuit/3/1</md:Model.profile>
</md:FullModel>
<cim:BaseVoltage rdf:ID="_bv110">
<cim:BaseVoltage.nominalVoltage>110</cim:BaseVoltage.nominalVoltage>
</cim:BaseVoltage>
<cim:ACLineSegment rdf:ID="_line1">
<cim:IdentifiedObject.name>L1</cim:IdentifiedObject.name>
<cim:ACLineSegment.r>2.5</cim:ACLineSegment.r>
<cim:ACLineSegment.x>10.0</cim:ACLineSegment.x>
<cim:ACLineSegment.gch>0.001</cim:ACLineSegment.gch>
<cim:ACLineSegment.r0>7.5</cim:ACLineSegment.r0>
<cim:Conductor.length>12.0</cim:Conductor.length>
<cim:ConductingEquipment.BaseVoltage rdf:resource="#_bv110"/>
</cim:ACLineSegment>
<cim:SynchronousMachine rdf:ID="_sm1">
<cim:IdentifiedObject.name>G1</cim:IdentifiedObject.name>
<cim:SynchronousMachine.operatingMode rdf:resource="http://iec.ch/TC57/2013/CIM-schema-cim16#SynchronousMachineOperatingMode.generator"/>
<cim:RotatingMachine.ratedS>150</cim:RotatingMachine.ratedS>
<cim:SynchronousMachine.earthing>false</cim:SynchronousMachine.earthing>
<cim:Equipment.EquipmentContainer rdf:resource="#_missing_container"/>
</cim:SynchronousMachine>
<cim:TopologicalIsland rdf:ID="_island1">
<cim:IdentifiedObject.name>ISL1</cim:IdentifiedObject.name>
<cim:TopologicalIsland.TopologicalNodes rdf:resource="#_tn_a"/>
<cim:TopologicalIsland.TopologicalNodes rdf:resource="#_tn_b"/>
<cim:TopologicalIsland.TopologicalNodes rdf:resource="#_tn_c"/>
</cim:TopologicalIsland>
</rdf:RDF>
"""

isdefined(@__MODULE__, :_cgmes_synth3w_dir) || include(joinpath(pkgdir(SparlectraAdapters), "test", "cgmes_synth3w_fixture.jl"))

# Synthetic 3-bus chain (EQ+SSH+TP+SV): slack ENI at bus A, machine G_B at bus
# B whose voltage RegulatingControl terminal sits at the LOAD bus C (112.2 kV
# = 1.02 pu), load at C, a second machine G_C at bus C behind a terminal whose
# connection state the test fills in.
const _CGMES_SYNTH_RVC_EQ = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:eqrvc"><md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile></md:FullModel>
<cim:BaseVoltage rdf:ID="_bv110"><cim:BaseVoltage.nominalVoltage>110</cim:BaseVoltage.nominalVoltage></cim:BaseVoltage>
<cim:ExternalNetworkInjection rdf:ID="_eni">
<cim:IdentifiedObject.name>GRID</cim:IdentifiedObject.name>
<cim:ExternalNetworkInjection.referencePriority>1</cim:ExternalNetworkInjection.referencePriority>
<cim:ExternalNetworkInjection.maxP>200</cim:ExternalNetworkInjection.maxP>
</cim:ExternalNetworkInjection>
<cim:Terminal rdf:ID="_t_eni"><cim:Terminal.ConductingEquipment rdf:resource="#_eni"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:SynchronousMachine rdf:ID="_smb">
<cim:IdentifiedObject.name>G_B</cim:IdentifiedObject.name>
<cim:RotatingMachine.ratedS>100</cim:RotatingMachine.ratedS>
<cim:SynchronousMachine.minQ>-50</cim:SynchronousMachine.minQ>
<cim:SynchronousMachine.maxQ>50</cim:SynchronousMachine.maxQ>
<cim:RegulatingCondEq.RegulatingControl rdf:resource="#_rc_smb"/>
</cim:SynchronousMachine>
<cim:Terminal rdf:ID="_t_smb"><cim:Terminal.ConductingEquipment rdf:resource="#_smb"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:RegulatingControl rdf:ID="_rc_smb">
<cim:IdentifiedObject.name>G_B_RC</cim:IdentifiedObject.name>
<cim:RegulatingControl.mode rdf:resource="http://iec.ch/TC57/2013/CIM-schema-cim16#RegulatingControlModeKind.voltage"/>
<cim:RegulatingControl.Terminal rdf:resource="#_t_load"/>
</cim:RegulatingControl>
<cim:SynchronousMachine rdf:ID="_smc">
<cim:IdentifiedObject.name>G_C</cim:IdentifiedObject.name>
<cim:RotatingMachine.ratedS>60</cim:RotatingMachine.ratedS>
<cim:SynchronousMachine.minQ>-30</cim:SynchronousMachine.minQ>
<cim:SynchronousMachine.maxQ>30</cim:SynchronousMachine.maxQ>
<cim:RegulatingCondEq.RegulatingControl rdf:resource="#_rc_smc"/>
</cim:SynchronousMachine>
<cim:Terminal rdf:ID="_t_smc"><cim:Terminal.ConductingEquipment rdf:resource="#_smc"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:RegulatingControl rdf:ID="_rc_smc">
<cim:IdentifiedObject.name>G_C_RC</cim:IdentifiedObject.name>
<cim:RegulatingControl.mode rdf:resource="http://iec.ch/TC57/2013/CIM-schema-cim16#RegulatingControlModeKind.voltage"/>
<cim:RegulatingControl.Terminal rdf:resource="#_t_smc"/>
</cim:RegulatingControl>
<cim:EnergyConsumer rdf:ID="_load"><cim:IdentifiedObject.name>LOAD_C</cim:IdentifiedObject.name></cim:EnergyConsumer>
<cim:Terminal rdf:ID="_t_load"><cim:Terminal.ConductingEquipment rdf:resource="#_load"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:ACLineSegment rdf:ID="_l_ab">
<cim:IdentifiedObject.name>L_AB</cim:IdentifiedObject.name>
<cim:ACLineSegment.r>2.42</cim:ACLineSegment.r>
<cim:ACLineSegment.x>12.1</cim:ACLineSegment.x>
<cim:ACLineSegment.bch>0</cim:ACLineSegment.bch>
<cim:ConductingEquipment.BaseVoltage rdf:resource="#_bv110"/>
</cim:ACLineSegment>
<cim:Terminal rdf:ID="_t_lab_1"><cim:Terminal.ConductingEquipment rdf:resource="#_l_ab"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:Terminal rdf:ID="_t_lab_2"><cim:Terminal.ConductingEquipment rdf:resource="#_l_ab"/><cim:ACDCTerminal.sequenceNumber>2</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:ACLineSegment rdf:ID="_l_bc">
<cim:IdentifiedObject.name>L_BC</cim:IdentifiedObject.name>
<cim:ACLineSegment.r>2.42</cim:ACLineSegment.r>
<cim:ACLineSegment.x>12.1</cim:ACLineSegment.x>
<cim:ACLineSegment.bch>0</cim:ACLineSegment.bch>
<cim:ConductingEquipment.BaseVoltage rdf:resource="#_bv110"/>
</cim:ACLineSegment>
<cim:Terminal rdf:ID="_t_lbc_1"><cim:Terminal.ConductingEquipment rdf:resource="#_l_bc"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:Terminal rdf:ID="_t_lbc_2"><cim:Terminal.ConductingEquipment rdf:resource="#_l_bc"/><cim:ACDCTerminal.sequenceNumber>2</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
</rdf:RDF>
"""

const _CGMES_SYNTH_RVC_SSH_TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:sshrvc"><md:Model.profile>http://entsoe.eu/CIM/SteadyStateHypothesis/1/1</md:Model.profile></md:FullModel>
<cim:ExternalNetworkInjection rdf:about="#_eni"><cim:ExternalNetworkInjection.p>-42</cim:ExternalNetworkInjection.p><cim:ExternalNetworkInjection.q>-10</cim:ExternalNetworkInjection.q></cim:ExternalNetworkInjection>
<cim:SynchronousMachine rdf:about="#_smb"><cim:RotatingMachine.p>-20</cim:RotatingMachine.p><cim:RotatingMachine.q>0</cim:RotatingMachine.q></cim:SynchronousMachine>
<cim:SynchronousMachine rdf:about="#_smc"><cim:RotatingMachine.p>-5</cim:RotatingMachine.p><cim:RotatingMachine.q>0</cim:RotatingMachine.q></cim:SynchronousMachine>
<cim:RegulatingControl rdf:about="#_rc_smb"><cim:RegulatingControl.enabled>true</cim:RegulatingControl.enabled><cim:RegulatingControl.targetValue>112.2</cim:RegulatingControl.targetValue></cim:RegulatingControl>
<cim:RegulatingControl rdf:about="#_rc_smc"><cim:RegulatingControl.enabled>true</cim:RegulatingControl.enabled><cim:RegulatingControl.targetValue>112.2</cim:RegulatingControl.targetValue></cim:RegulatingControl>
<cim:EnergyConsumer rdf:about="#_load"><cim:EnergyConsumer.p>60</cim:EnergyConsumer.p><cim:EnergyConsumer.q>15</cim:EnergyConsumer.q></cim:EnergyConsumer>
<cim:Terminal rdf:about="#_t_eni"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_smb"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_smc"><cim:ACDCTerminal.connected>__SM2CONN__</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_load"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_lab_1"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_lab_2"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_lbc_1"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_lbc_2"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
</rdf:RDF>
"""

const _CGMES_SYNTH_RVC_TP = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:tprvc"><md:Model.profile>http://entsoe.eu/CIM/Topology/4/1</md:Model.profile></md:FullModel>
<cim:TopologicalNode rdf:ID="_tn_a"><cim:IdentifiedObject.name>BUS_A</cim:IdentifiedObject.name><cim:TopologicalNode.BaseVoltage rdf:resource="#_bv110"/></cim:TopologicalNode>
<cim:TopologicalNode rdf:ID="_tn_b"><cim:IdentifiedObject.name>BUS_B</cim:IdentifiedObject.name><cim:TopologicalNode.BaseVoltage rdf:resource="#_bv110"/></cim:TopologicalNode>
<cim:TopologicalNode rdf:ID="_tn_c"><cim:IdentifiedObject.name>BUS_C</cim:IdentifiedObject.name><cim:TopologicalNode.BaseVoltage rdf:resource="#_bv110"/></cim:TopologicalNode>
<cim:Terminal rdf:about="#_t_eni"><cim:Terminal.TopologicalNode rdf:resource="#_tn_a"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_smb"><cim:Terminal.TopologicalNode rdf:resource="#_tn_b"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_smc"><cim:Terminal.TopologicalNode rdf:resource="#_tn_c"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_load"><cim:Terminal.TopologicalNode rdf:resource="#_tn_c"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_lab_1"><cim:Terminal.TopologicalNode rdf:resource="#_tn_a"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_lab_2"><cim:Terminal.TopologicalNode rdf:resource="#_tn_b"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_lbc_1"><cim:Terminal.TopologicalNode rdf:resource="#_tn_b"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_lbc_2"><cim:Terminal.TopologicalNode rdf:resource="#_tn_c"/></cim:Terminal>
</rdf:RDF>
"""

const _CGMES_SYNTH_RVC_SV = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:svrvc"><md:Model.profile>http://entsoe.eu/CIM/StateVariables/4/1</md:Model.profile></md:FullModel>
<cim:SvVoltage rdf:ID="_sv_a"><cim:SvVoltage.TopologicalNode rdf:resource="#_tn_a"/><cim:SvVoltage.v>113.3</cim:SvVoltage.v><cim:SvVoltage.angle>0</cim:SvVoltage.angle></cim:SvVoltage>
<cim:SvVoltage rdf:ID="_sv_b"><cim:SvVoltage.TopologicalNode rdf:resource="#_tn_b"/><cim:SvVoltage.v>112.5</cim:SvVoltage.v><cim:SvVoltage.angle>-0.8</cim:SvVoltage.angle></cim:SvVoltage>
<cim:SvVoltage rdf:ID="_sv_c"><cim:SvVoltage.TopologicalNode rdf:resource="#_tn_c"/><cim:SvVoltage.v>111.8</cim:SvVoltage.v><cim:SvVoltage.angle>-1.4</cim:SvVoltage.angle></cim:SvVoltage>
</rdf:RDF>
"""

# The service layer takes case FILES: pack the four profile files of a
# checked-in delivery (cgmes_fixture_dir) into one zip at test time; no zip
# is checked in.
_pack_cgmes_fixture_zip(case::AbstractString)::String = _pack_cgmes_dir_zip(cgmes_fixture_dir(case), case)

# the same for a delivery written to a directory at test time
function _pack_cgmes_dir_zip(dir::AbstractString, stem::AbstractString)::String
  z = joinpath(mktempdir(), string(stem, "_CGMES.zip"))
  ZipArchives.ZipWriter(z) do w
    for f in sort(readdir(dir; join = true))
      ZipArchives.zip_newfile(w, basename(f))
      write(w, read(f))
    end
  end
  return z
end

# A copy of the sp_case14 delivery whose SV states an SvTapStep four steps
# off the SSH step of the uncontrolled ratio tap changer; the SV flows were
# solved at the SSH step.
function _sp_case14_off_sv_tap_step()
  dir = mktempdir()
  for f in readdir(cgmes_fixture_dir("sp_case14"))
    # writable copies: an installed package is read only, and cp keeps the mode
    chmod(cp(joinpath(cgmes_fixture_dir("sp_case14"), f), joinpath(dir, f)), 0o644)
  end
  rtc = only(tc for tc in objectsOf(loadCGMES(dir), :RatioTapChanger) if !haskey(tc.refs, :TapChangerControl))
  ssh_step = Int(num(rtc, :step))
  svfile = joinpath(dir, "sp_case14_SV.xml")
  write(svfile, replace(read(svfile, String), "</rdf:RDF>" => """<cim:SvTapStep rdf:ID="_sv_tap_step"><cim:SvTapStep.position>$(ssh_step - 4)</cim:SvTapStep.position><cim:SvTapStep.TapChanger rdf:resource="#$(rtc.mrid)"/></cim:SvTapStep></rdf:RDF>"""))
  return (dir = dir, ssh_step = ssh_step, sv_step = ssh_step - 4)
end

# A copy of a loaded SmallGrid store with DY objects added in memory under
# a file of profile DY (SmallGrid ships no DY):
#   TwinBrch SM (200 MVA): SynchronousMachineTimeConstantReactance with
#     inertia 4.25 and damping 0.5, GovSteam1 with k 25, t1 0.4, mwbase 100,
#     an ExcIEEEAC4A on that machine model
#   Breed SM (750 MVA): SynchronousMachineSimplified with inertia 6, no
#     damping, GovSteam0 with r 0.05 and mwbase 0
#   DeerCrk SM: a disabled SynchronousMachineTimeConstantReactance
#   a SynchronousMachineEquivalentCircuit and a GovHydro1 on a machine the
#   delivery does not have
#   a LoadAggregate with a LoadStatic, referred to by an EQ EnergyConsumer,
#   and a LoadAggregate nothing refers to
function _cgmes_dy_store(loaded::CGMESStore)::CGMESStore
  CI = SparlectraAdapters.CGMESImporter
  s = deepcopy(loaded)
  add!(mrid, class, attrs, refs = Dict{Symbol,String}()) = (s.objects[mrid] = CI.CIMObject(mrid, class, Dict{Symbol,String}(attrs), Dict{Symbol,String}(refs), "dy_test.xml"); push!(get!(Vector{String}, s.byclass, class), mrid))
  sm(name) = only(o for o in objectsOf(s, :SynchronousMachine) if str(o, :name) == name).mrid
  add!("_dy_m1", :SynchronousMachineTimeConstantReactance, Dict(:enabled => "true", :inertia => "4.25", :damping => "0.5"), Dict(:SynchronousMachine => sm("TwinBrch SM")))
  add!("_dy_g1", :GovSteam1, Dict(:enabled => "true", :k => "25", :t1 => "0.4", :mwbase => "100"), Dict(:SynchronousMachineDynamics => "_dy_m1"))
  add!("_dy_x1", :ExcIEEEAC4A, Dict(:enabled => "true", :ka => "200"), Dict(:SynchronousMachineDynamics => "_dy_m1"))
  add!("_dy_m2", :SynchronousMachineSimplified, Dict(:enabled => "true", :inertia => "6"), Dict(:SynchronousMachine => sm("Breed SM")))
  add!("_dy_g2", :GovSteam0, Dict(:enabled => "true", :r => "0.05", :t1 => "0.3", :mwbase => "0"), Dict(:SynchronousMachineDynamics => "_dy_m2"))
  add!("_dy_m3", :SynchronousMachineTimeConstantReactance, Dict(:enabled => "false", :inertia => "3"), Dict(:SynchronousMachine => sm("DeerCrk SM")))
  add!("_dy_m4", :SynchronousMachineEquivalentCircuit, Dict(:enabled => "true", :inertia => "5"), Dict(:SynchronousMachine => "_dy_no_such_machine"))
  add!("_dy_g4", :GovHydro1, Dict(:enabled => "true", :rperm => "0.04", :mwbase => "100"), Dict(:SynchronousMachineDynamics => "_dy_m4"))
  add!("_dy_la", :LoadAggregate, Dict(:name => "LA"))
  add!("_dy_ls", :LoadStatic, Dict(:name => "LS"), Dict(:LoadAggregate => "_dy_la"))
  add!("_dy_la_orphan", :LoadAggregate, Dict(:name => "LA2"))
  first(objectsOf(s, :EnergyConsumer)).refs[:LoadDynamics] = "_dy_la"
  push!(s.files, CI.CGMESFileInfo("dy_test.xml", :FullModel, ["http://entsoe.eu/CIM/Dynamics/3/1"], Set([:DY]), "2.4.15", 11, false, ""))
  return s
end

function run_cgmes_importer_tests()
  @testset "CGMES importer" begin (function ()
    @testset "infer_base_voltages reconstructs missing nominal voltages" begin (function ()
      # The RVC delivery with its BaseVoltage catalog stripped — the exact
      # shape of a real delivery whose catalog lives in a missing boundary EQ.
      nobv_dir = mktempdir()
      write(joinpath(nobv_dir, "nobv_EQ.xml"), replace(_CGMES_SYNTH_RVC_EQ, "<cim:BaseVoltage rdf:ID=\"_bv110\"><cim:BaseVoltage.nominalVoltage>110</cim:BaseVoltage.nominalVoltage></cim:BaseVoltage>" => ""))
      write(joinpath(nobv_dir, "nobv_TP.xml"), replace(_CGMES_SYNTH_RVC_TP, "<cim:TopologicalNode.BaseVoltage rdf:resource=\"#_bv110\"/>" => ""))
      write(joinpath(nobv_dir, "nobv_SSH.xml"), replace(_CGMES_SYNTH_RVC_SSH_TEMPLATE, "__SM2CONN__" => "false"))
      write(joinpath(nobv_dir, "nobv_SV.xml"), _CGMES_SYNTH_RVC_SV)

      # Without the option the import aborts with the typed analysis error.
      @test_throws SparlectraAdapters.CGMESImporter.CGMESImportError importCGMES(path = nobv_dir, name = "nobv_off")
      # A service run writes the analysis of that error into the import
      # report, the file its message points at: the power-flow service adds
      # what summarizeCGMES still reads, the short-circuit service the
      # analysis alone.
      local pf_out = mktempdir()
      local pf_fail = run_sparlectra_api(casefile = nobv_dir, output_dir = pf_out, case_format = :cgmes)
      @test pf_fail.status == :failed
      @test occursin("cgmes_import_report.md", something(pf_fail.message, ""))
      local pf_text = cgmes_report_plain(pf_out)
      @test startswith(pf_text, "CGMES import report: IMPORT FAILED\n")
      @test occursin("\nImport analysis\nCGMES import analysis\n", pf_text)
      @test occursin("\nnobv_EQ.xml | EQ | ", pf_text)
      local sc_out = mktempdir()
      local sc_fail = SparlectraApp._run_short_circuit_service(nobv_dir, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, sc_out, "sc_nobv")
      @test sc_fail.status == :failed
      @test occursin("\nImport analysis\nCGMES import analysis\n", cgmes_report_plain(sc_out))

      # With the option every bus level is reconstructed from the SV state
      # (111.8–115.5 kV snap to 110), the substitution is summarized as one
      # warning, and the network still solves.
      res = run_with_expected_warnings(() -> importCGMES(path = nobv_dir, name = "nobv_on", infer_base_voltages = true), ["data defect"])
      @test length(res.net.nodeVec) == 3
      @test all(Sparlectra.getNodeVn(b) == 110.0 for b in res.net.nodeVec)
      @test count(m -> occursin("inferred base voltages", m), res.messages) == 1
      @test last(runpf!(res.net, 30, 1e-8, 0)) == 0
    end)() end

    # A converged solution on the low-voltage branch stays converged and
    # carries the plausibility warning (power_flow.plausibility.vmin_warn,
    # default 0.7 pu) in the result diagnostics, the log, the service
    # metadata and run.log. The heavy 3W delivery has two solutions, MV bus
    # 0.954 pu and 0.456 pu. Before the star-point start of the importer and
    # the tap-side fix, the HV-side star start led Newton from the operating
    # SV to the low-voltage solution; on the corrected model it no longer
    # does, so the low-voltage solution is reached from its own SV
    # (`sv = :low`), a synthetic trigger.
    @testset "converged low-voltage solution gets the plausibility warning" begin (function ()
      cfg = SparlectraConfig(powerflow = PowerFlowConfig(max_iter = 30, tol = 1e-8), output = OutputConfig(logfile_results = :off, console_summary = false))
      res = importCGMES(path = _cgmes_synth3w_heavy_dir(sv = :low), name = "synth3w_heavy_low")
      r = @test_logs (:warn, r"lowest voltage 0\.4560 pu at bus MV_BUS \(110\.0 kV\), 2 energized bus\(es\) below power_flow\.plausibility\.vmin_warn = 0\.7 pu") match_mode = :any run_sparlectra(net = res.net, config = cfg)
      # a warning, no abort
      @test r.numerical_converged && r.final_converged && r.solution_available
      d = r.diagnostics
      @test d.plausibility_status === :low_voltage
      @test d.plausibility_min_vm_bus == "MV_BUS"
      @test isapprox(d.plausibility_min_vm_pu, 0.4560; atol = 1e-4)
      @test d.plausibility_low_vm_count == 2
      @test occursin("MV_BUS", d.plausibility_warning)
      # the threshold comes from the configuration: at 0.4 the same
      # solution passes, 0 switches the check off
      cfg04 = SparlectraConfig(Dict("power_flow" => Dict("max_iter" => 30, "tol" => 1e-8, "plausibility" => Dict("vmin_warn" => 0.4)), "output" => Dict("logfile_results" => "off", "console_summary" => false)))
      @test cfg04.powerflow.plausibility.vmin_warn == 0.4
      r04 = @test_logs min_level = Logging.Warn run_sparlectra(net = res.net, config = cfg04)
      @test r04.diagnostics.plausibility_status === :ok
      @test isapprox(r04.diagnostics.plausibility_min_vm_pu, 0.4560; atol = 1e-4)
      @test isempty(r04.diagnostics.plausibility_warning)
      cfg0 = SparlectraConfig(powerflow = PowerFlowConfig(max_iter = 30, tol = 1e-8, plausibility = Sparlectra.PowerFlowPlausibilityConfig(vmin_warn = 0.0)), output = OutputConfig(logfile_results = :off, console_summary = false))
      @test (@test_logs min_level = Logging.Warn run_sparlectra(net = res.net, config = cfg0)).diagnostics.plausibility_status === :not_checked
      # the same injections from a flat start reach the operating solution:
      # checked, no warning
      flat = importCGMES(path = _cgmes_synth3w_heavy_dir(), name = "synth3w_heavy_flat")
      cfg_flat = SparlectraConfig(powerflow = PowerFlowConfig(max_iter = 30, tol = 1e-8, start_mode = StartModeConfig(flatstart = true)), output = OutputConfig(logfile_results = :off, console_summary = false))
      rf = @test_logs min_level = Logging.Warn run_sparlectra(net = flat.net, config = cfg_flat)
      @test rf.diagnostics.plausibility_status === :ok
      @test isapprox(rf.diagnostics.plausibility_min_vm_pu, 0.9536; atol = 1e-4)
      # the service run on the delivery with the low-voltage SV: run.log and
      # the result metadata
      out = mktempdir()
      rs = run_sparlectra_api(casefile = _pack_cgmes_dir_zip(_cgmes_synth3w_heavy_dir(sv = :low), "synth3w_heavy_low"), output_dir = out)
      @test rs.status == :succeeded
      @test rs.metadata["plausibility_status"] == "low_voltage"
      @test rs.metadata["plausibility_min_vm_bus"] == "MV_BUS"
      @test isapprox(rs.metadata["plausibility_min_vm_pu"], 0.4560; atol = 1e-4)
      @test occursin("power flow plausibility: lowest voltage 0.4560 pu at bus MV_BUS", read(joinpath(out, "run.log"), String))
    end)() end

    # The checked-in deliveries (data/cgmes_demo) are exports of shipped
    # cases, written by tools/gen_cgmes_fixtures.jl. Their SV profile is the
    # source's solution with the Q limits of the EQ file, so it is the
    # solution of the delivery itself.

    # Fixed-reference self-check on a delivery: the SV voltages reach the
    # solver verbatim (a base config with flatstart: true must not wipe
    # them) and the residual/attribution artifacts are written. The fixture
    # SV is a solution, so the start residual is noise; a flat start would
    # leave MW-sized residuals on the loaded buses.
    @testset "CGMES fixed-reference self-check (SV start, artifacts)" begin (function ()
      out = mktempdir()
      cfg = joinpath(out, "c.yaml")
      write(cfg, "config_version: 1\npower_flow:\n  flatstart: true\n")
      rsc = run_fixed_reference_self_check(casefile = cgmes_fixture_dir("sp_casePST"), config_file = cfg, output_dir = out, case_format = :cgmes)
      @test rsc.status == :succeeded
      @test rsc.raw_result !== nothing
      @test rsc.raw_result.iterations == 1
      @test rsc.metadata["cgmes_no_sv_buses"] == 0
      summary = read(joinpath(out, "self_check.log"), String)
      @test occursin("start values taken verbatim from import", summary)
      m = match(r"start_state_residual_inf: ([0-9.eE+-]+)", summary)
      @test m !== nothing
      # the fixture SV is written with 9 significant digits
      # (tools/gen_cgmes_fixtures.jl): |dV| <= 5e-9 pu, times the largest
      # row sum of |Y| of sp_casePST (903 pu) gives at most 4.5e-6 pu
      # (measured 6.2e-7); a flat start leaves more than 1e-2
      @test parse(Float64, m.captures[1]) < 5e-6
      residuals = run_csv(joinpath(out, "self_check_residuals.csv"))
      @test residuals.header == ["bus_id", "bus_name", "vn_kV", "bus_type", "vm_pu_start", "va_deg_start", "p_residual", "q_residual", "has_sv", "n_transformer_terminals", "n_shunts"]
      @test length(residuals.rows) == 9
      @test all(row[9] == "true" for row in residuals.rows)
      @test any(residuals.number(row[10]) > 0 for row in residuals.rows)
      @test occursin("No-SV buses: 0", cgmes_report_plain(out))
      # a delivery without DY profile gets no DY section
      @test !occursin("Dynamic data (DY profile)", cgmes_report_plain(out))
      # the tap changer of the import notice (SvTapStep four steps off the
      # SSH step) is listed in self_check.log with both steps
      off = _sp_case14_off_sv_tap_step()
      tout = mktempdir()
      rtap = run_fixed_reference_self_check(casefile = off.dir, config_file = cfg, output_dir = tout, case_format = :cgmes)
      fit = only(rtap.metadata["cgmes_sv_tap_step_fits"])
      @test (fit.sv_step, fit.best_step) == (off.sv_step, off.ssh_step)
      tap_summary = read(joinpath(tout, "self_check.log"), String)
      @test occursin("cgmes_sv_tap_step_fits: 1 ", tap_summary)
      @test occursin(": SvTapStep $(off.sv_step) mismatch ", tap_summary) && occursin(", best step $(off.ssh_step) mismatch ", tap_summary)
      @test occursin("notice: 1 tap changer(s) whose SvTapStep fits", cgmes_report_plain(tout))
    end)() end

    @testset "import_analysis_mode service runs, rejections of import_analysis_mode and short_circuit_mode" begin (function ()
      root = mktempdir()
      cfgia = joinpath(root, "c.yaml")
      write(cfgia, "config_version: 1\npower_flow:\n  max_iter: 40\n")

      # Healthy delivery: succeeded, importable, artifact written. The SSH,
      # TP, SV and DL headers of sp_case14 declare the models they depend on,
      # all supplied, so none counts as missing.
      okcase = _pack_cgmes_fixture_zip("sp_case14")
      okresp = start_powerflow_run(Dict("casefile" => okcase, "config_file" => cfgia, "output_root" => root, "import_analysis_mode" => true))
      @test okresp["success"] === true
      @test okresp["metadata"]["run_mode"] == "import_analysis"
      @test okresp["metadata"]["import_analysis_missing_dependencies"] == 0
      okreport = read(joinpath(root, okresp["run_id"], "import_analysis.txt"), String)
      @test occursin("Supplied models:", okreport)
      @test occursin("Verdict:", okreport)

      # A delivery declaring an absent prerequisite: FAILED with the
      # explicit reason, analysis artifact still written.
      badzip = joinpath(mktempdir(), "bad_delivery.zip")
      ZipArchives.ZipWriter(badzip) do w
        ZipArchives.zip_newfile(w, "bad_EQ.xml")
        write(w, replace(
          _CGMES_SYNTH_EQ,
          "<md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile>" =>
            "<md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile>\n<md:Model.DependentOn rdf:resource=\"urn:uuid:absent-boundary\"/>",
        ))
      end
      badresp = start_powerflow_run(Dict("casefile" => badzip, "config_file" => cfgia, "output_root" => root, "import_analysis_mode" => true))
      @test badresp["success"] === false
      @test badresp["reason"] == "import_analysis_not_importable"
      @test badresp["metadata"]["import_analysis_missing_dependencies"] == 1
      @test occursin("absent-boundary", read(joinpath(root, badresp["run_id"], "import_analysis.txt"), String))

      # Non-CGMES case: explicit rejection.
      mpcase = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m"))
      mpia = start_powerflow_run(Dict("casefile" => mpcase, "config_file" => cfgia, "output_root" => root, "import_analysis_mode" => true))
      @test mpia["success"] === false
      @test mpia["reason"] == "import_analysis_requires_cgmes"

      # Mode exclusivity (checked before the case is touched).
      exia = start_powerflow_run(Dict("casefile" => okcase, "config_file" => cfgia, "output_root" => root, "import_analysis_mode" => true, "short_circuit_mode" => true))
      @test exia["success"] === false
      @test occursin("excludes", exia["message"])

      # The "Short circuit" button's service path on the same MATPOWER case:
      # explicit rejection, no artifacts, never empty tables (its runs on the
      # deliveries are in test_legacy_cgmes_importer.jl).
      mp = start_powerflow_run(Dict("casefile" => mpcase, "config_file" => cfgia, "output_root" => root, "short_circuit_mode" => true))
      @test mp["success"] === false
      @test mp["reason"] == "short_circuit_requires_cgmes"
      # diagnose_mode and short_circuit_mode are mutually exclusive
      both = start_powerflow_run(Dict("casefile" => mpcase, "config_file" => cfgia, "output_root" => root, "short_circuit_mode" => true, "diagnose_mode" => true))
      @test both["success"] === false
      @test occursin("mutually exclusive", both["message"])
    end)() end

    # cgmes_import.start_values is a CGMES-only key: a MATPOWER run ignores
    # it completely (no decision line, no SV artifacts, no metadata keys).
    @testset "cgmes_import.start_values has no effect on a MATPOWER run" begin (function ()
      mp_out = mktempdir()
      mp_cfg = joinpath(mp_out, "c.yaml")
      write(mp_cfg, "config_version: 1\ncgmes_import:\n  start_values: sv\n")
      mp = run_sparlectra_api(casefile = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m")), config_file = mp_cfg, output_dir = mp_out)
      @test mp.status == :succeeded
      @test !isfile(joinpath(mp_out, "sv_compare.csv"))
      @test !haskey(mp.metadata, "cgmes_start_values")
      @test !haskey(mp.metadata, "cgmes_sv_compare_status")
      @test !occursin("CGMES start values", read(joinpath(mp_out, "run.log"), String))
    end)() end

    # ENTSO-E SmallGrid (118 buses, boundary set, node-breaker with TP) with
    # a DY profile: the dynamic data through the import and the service run.
    @testset "SmallGrid: element_by_mrid and import from a loaded store" begin (function ()
      CI = SparlectraAdapters.CGMESImporter
      # The checks of the SmallGrid import (element_by_mrid, the import from a
      # loaded store, the configured import, the ENTSO-E cache cases) are in
      # the suite of SparlectraAdapters; the application keeps the DY profile
      # part, which ends in a service run (run_sparlectra_api).
      files = sort!(filter(f -> endswith(f, ".zip"), readdir(joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "cgmes_smallgrid"); join = true)))
      loaded = loadCGMES(files; profile_filter = union(Set(CI.IMPORT_PROFILE_TAGS), Set([:DL])))

      # the DY profile behind cgmes_import.read_dynamics (#506), on the
      # store copy of _cgmes_dy_store and on a DY file next to the SmallGrid
      # zips: off, nothing is read and the network is the plain one; on,
      # inertia, damping, rating and droop land on the right machines, the
      # report counts every DY class, and the data survive SCF
      @testset "dynamic data from the DY profile" begin (function ()
        local plain = importCGMES(path = loaded, name = "sg_dy_plain")
        local dys = _cgmes_dy_store(loaded)
        local ps_of(r, name) = r.net.prosumpsVec[last(r.element_by_mrid[only(o for o in objectsOf(loaded, :SynchronousMachine) if str(o, :name) == name).mrid])]
        # no DY profile: no DY summary, no report line
        @test plain.dynamics === nothing && isempty(dynamicsReportLines(plain))
        # off: no DynamicData, one DY line naming the switch (also the whole
        # report section), the network of the plain import
        local off = importCGMES(path = dys, name = "sg_dy_off")
        @test all(ps -> ps.dynamics === nothing, off.net.prosumpsVec)
        local off_line = "DY profile present (1 file(s)), not read: cgmes_import.read_dynamics = false"
        @test filter(m -> startswith(m, "notice: DY"), off.messages) == ["notice: " * off_line]
        @test dynamicsReportLines(off) == [off_line]
        @test isempty(scf_roundtrip_field_diffs(plain.net, off.net))
        # on: TwinBrch carries inertia, damping, its EQ rating and the droop
        # of GovSteam1 (1/k on mwbase 100, converted to 200 MVA) with its t1
        local on = importCGMES(path = dys, name = "sg_dy_on", read_dynamics = true)
        local tw = ps_of(on, "TwinBrch SM").dynamics
        @test tw === DynamicData(inertia_s = 4.25, damping_pu = 0.5, rating_mva = 200.0, droop_pu = (1 / 25) * 200.0 / 100.0, governor_time_s = 0.4, unit_type = SynchronousUnit)
        # Breed: inertia without damping; the droop of GovSteam0 is left out
        # (mwbase 0), and its t1 is a steam bowl, not the governor lag
        @test ps_of(on, "Breed SM").dynamics === DynamicData(inertia_s = 6.0, rating_mva = 750.0)
        @test ps_of(on, "DeerCrk SM").dynamics === nothing
        @test count(ps -> ps.dynamics !== nothing, on.net.prosumpsVec) == 2
        # nothing else of the network changed
        @test all(m -> startswith(m, "prosumer.dynamics"), scf_roundtrip_field_diffs(plain.net, on.net))
        for line in ("notice: DY profile read (cgmes_import.read_dynamics): 2 unit(s) with dynamic data",
                     "notice: DY class SynchronousMachineTimeConstantReactance: 1 mapped, 1 not mapped, 0 without counterpart in EQ",
                     "notice: DY class SynchronousMachineSimplified: 1 mapped, 0 not mapped, 0 without counterpart in EQ",
                     "notice: DY class SynchronousMachineEquivalentCircuit: 0 mapped, 0 not mapped, 1 without counterpart in EQ",
                     "notice: DY class GovSteam1: 1 mapped, 0 not mapped, 0 without counterpart in EQ",
                     "notice: DY class GovSteam0: 0 mapped, 1 not mapped, 0 without counterpart in EQ",
                     "notice: DY class GovHydro1: 0 mapped, 0 not mapped, 1 without counterpart in EQ",
                     "notice: DY class ExcIEEEAC4A: 0 mapped, 1 not mapped, 0 without counterpart in EQ",
                     "notice: DY class LoadAggregate: 0 mapped, 1 not mapped, 1 without counterpart in EQ",
                     "notice: DY class LoadStatic: 0 mapped, 1 not mapped, 0 without counterpart in EQ",
                     "notice: DY SynchronousMachineTimeConstantReactance: 1 object(s), function block disabled",
                     "notice: DY GovSteam0: 1 object(s), droop left out: mwbase 0 or absent, the base of the droop is not stated",
                     "notice: DY GovSteam0: 1 object(s), neither a usable droop nor a governor time constant")
          @test line in on.messages
        end
        @test count(m -> startswith(m, "notice: DY class "), on.messages) == 9
        # the report section: the notices of the import, the DY file and the
        # two units under their SynchronousMachine names
        local rep = dynamicsReportLines(on)
        @test filter(l -> !startswith(l, "DY files: ") && !startswith(l, "units with dynamic data: "), rep) == [m[9:end] for m in on.messages if startswith(m, "notice: DY")]
        @test "DY files: dy_test.xml" in rep
        @test Set(split(only(l for l in rep if startswith(l, "units with dynamic data: "))[26:end], ", ")) == Set(["TwinBrch SM", "Breed SM"])
        # a record against the DynamicData rules is dropped with a warning
        local neg = deepcopy(dys)
        neg.objects["_dy_m2"].attrs[:inertia] = "-6"
        local on_neg = @test_logs (:warn, r"^CGMES import: 1 data defect") importCGMES(path = neg, name = "sg_dy_neg", read_dynamics = true)
        @test ps_of(on_neg, "Breed SM").dynamics === nothing
        @test "warning: DY data of $(Sparlectra.getCompName(ps_of(on_neg, "Breed SM").comp)) not taken: DynamicDataError: inertia_s = -6.0 must be >= 0" in on_neg.messages
        @test "notice: DY class SynchronousMachineSimplified: 0 mapped, 1 not mapped, 0 without counterpart in EQ" in on_neg.messages
        # a machine model without inertia still makes the unit synchronous
        # (the keyword default would say grid-following), and GovHydro1 on
        # it gives rperm 0.04 on mwbase 100 converted to 750 MVA: 0.3 pu
        local hyd = deepcopy(dys)
        delete!(hyd.objects["_dy_m2"].attrs, :inertia)
        hyd.objects["_dy_g4"].refs[:SynchronousMachineDynamics] = "_dy_m2"
        local on_hyd = importCGMES(path = hyd, name = "sg_dy_hyd", read_dynamics = true)
        @test ps_of(on_hyd, "Breed SM").dynamics === DynamicData(rating_mva = 750.0, droop_pu = 0.04 * 750.0 / 100.0, unit_type = SynchronousUnit)
        @test "notice: DY class GovHydro1: 1 mapped, 0 not mapped, 0 without counterpart in EQ" in on_hyd.messages
        # CGMES with DY to SCF and back: every value bit for bit
        local f = exportSCF(on.net; file = joinpath(mktempdir(), "sg_dy.scf.json"))
        local back = importSCF(f)
        @test [ps.dynamics for ps in back.prosumpsVec] == [ps.dynamics for ps in on.net.prosumpsVec]
        @test all(k -> back.prosumpsVec[k].dynamics === on.net.prosumpsVec[k].dynamics, eachindex(on.net.prosumpsVec))
        # from files: off, the DY file is skipped by name; on, it is read
        local dir = mktempdir()
        local tw_mrid = only(o for o in objectsOf(loaded, :SynchronousMachine) if str(o, :name) == "TwinBrch SM").mrid
        local ec_mrid = first(objectsOf(loaded, :EnergyConsumer)).mrid
        write(joinpath(dir, "sg_DY.xml"), """<?xml version="1.0" encoding="UTF-8"?>
        <rdf:RDF xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#" xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <md:FullModel rdf:about="urn:uuid:5f0e4c1a-0000-4000-8000-000000000506">
            <md:Model.profile>http://entsoe.eu/CIM/Dynamics/3/1</md:Model.profile>
          </md:FullModel>
          <cim:SynchronousMachineTimeConstantReactance rdf:ID="_dyf_m1">
            <cim:DynamicsFunctionBlock.enabled>true</cim:DynamicsFunctionBlock.enabled>
            <cim:RotatingMachineDynamics.inertia>4.25</cim:RotatingMachineDynamics.inertia>
            <cim:RotatingMachineDynamics.damping>0.5</cim:RotatingMachineDynamics.damping>
            <cim:SynchronousMachineDynamics.SynchronousMachine rdf:resource="#$(tw_mrid)"/>
          </cim:SynchronousMachineTimeConstantReactance>
          <cim:EnergyConsumer rdf:about="#$(ec_mrid)">
            <cim:EnergyConsumer.LoadDynamics rdf:resource="#_dyf_la"/>
          </cim:EnergyConsumer>
          <cim:LoadAggregate rdf:ID="_dyf_la">
            <cim:IdentifiedObject.name>LA</cim:IdentifiedObject.name>
          </cim:LoadAggregate>
        </rdf:RDF>
        """)
        local paths = vcat(sort!(filter(f -> endswith(f, ".zip"), readdir(joinpath(pkgdir(SparlectraAdapters), "test", "fixtures", "cgmes_smallgrid"); join = true))), [joinpath(dir, "sg_DY.xml")])
        local f_off = importCGMES(path = paths, name = "sg_dyf_off")
        @test count(m -> startswith(m, "file skipped: sg_DY.xml") && endswith(m, "profile not in import set"), f_off.messages) == 1
        @test !any(o -> o.source == "sg_DY.xml", values(f_off.store.objects))
        @test dynamicsReportLines(f_off) == ["DY profile present (1 file(s)), not read: cgmes_import.read_dynamics = false"]
        @test isempty(scf_roundtrip_field_diffs(plain.net, f_off.net))
        local f_on = importCGMES(path = paths, name = "sg_dyf_on", read_dynamics = true)
        @test ps_of(f_on, "TwinBrch SM").dynamics === DynamicData(inertia_s = 4.25, damping_pu = 0.5, rating_mva = 200.0)
        @test "notice: DY class LoadAggregate: 0 mapped, 1 not mapped, 0 without counterpart in EQ" in f_on.messages
        @test all(m -> startswith(m, "prosumer.dynamics"), scf_roundtrip_field_diffs(plain.net, f_on.net))
        # the service run writes the same lines into the DY section of
        # cgmes_import_report.md (the run without the switch, whose section
        # is the one line, is in test_webui.jl)
        local out = mktempdir()
        local cfg = joinpath(out, "c.yaml")
        write(cfg, "config_version: 1\ncgmes_import:\n  path: \"" * paths[2] * ";" * paths[3] * "\"\n  read_dynamics: true\n")
        local r = run_sparlectra_api(casefile = paths[1], config_file = cfg, output_dir = out, case_format = :cgmes)
        @test r.status == :succeeded
        @test occursin("\nDynamic data (DY profile)\n" * join(dynamicsReportLines(f_on), "\n") * "\nShort-circuit source data", cgmes_report_plain(out))
        # the configured import forwards the switch
        @test ps_of(importCGMES(SparlectraConfig(cgmes = SparlectraAdapters.CGMESImportConfig(read_dynamics = true)); path = dys, name = "sg_dy_cfg"), "TwinBrch SM").dynamics === tw
      end)() end
    end)() end
  end)() end
end
