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
  CGMESStore, loadCGMES, summarizeCGMES, objectsOf, countOf, num, str, boolval, enumval, ref, unresolvedReferences, importFailureAnalysis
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

const _CGMES_SYNTH_SSH = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<md:FullModel rdf:about="urn:uuid:ssh-model">
<md:Model.profile>http://entsoe.eu/CIM/SteadyStateHypothesis/1/1</md:Model.profile>
</md:FullModel>
<cim:SynchronousMachine rdf:about="#_sm1">
<cim:RotatingMachine.p>-120</cim:RotatingMachine.p>
<cim:RotatingMachine.q>-30</cim:RotatingMachine.q>
</cim:SynchronousMachine>
</rdf:RDF>
"""

const _CGMES_SYNTH_DIFF = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:dm="http://iec.ch/TC57/61970-552/DifferenceModel/1#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">
<dm:DifferenceModel rdf:about="urn:uuid:diff-model">
<md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile>
</dm:DifferenceModel>
<cim:ACLineSegment rdf:ID="_should_not_appear">
<cim:ACLineSegment.r>1.0</cim:ACLineSegment.r>
</cim:ACLineSegment>
</rdf:RDF>
"""

isdefined(@__MODULE__, :_cgmes_synth3w_dir) || include(joinpath(pkgdir(SparlectraAdapters), "test", "cgmes_synth3w_fixture.jl"))
isdefined(@__MODULE__, :_cgmes_synth_eb_dir) || include(joinpath(pkgdir(SparlectraAdapters), "test", "cgmes_synth_eb_fixture.jl"))

# Synthetic 3-bus chain (EQ+SSH+TP+SV) for #294 point 3 — remote-regulating
# machines: slack ENI at bus A, machine G_B at bus B whose voltage
# RegulatingControl terminal sits at the LOAD bus C (112.2 kV = 1.02 pu),
# load at C. A second machine G_C at bus C regulates locally but is parked
# behind a disconnected terminal; the `sm2` toggle reconnects it so the same
# delivery also exercises the "target bus already voltage-held" fallback.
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

function _cgmes_synth_rvc_dir(; sm2_connected::Bool = false)::String
  dir = mktempdir()
  write(joinpath(dir, "synthrvc_EQ.xml"), _CGMES_SYNTH_RVC_EQ)
  write(joinpath(dir, "synthrvc_SSH.xml"), replace(_CGMES_SYNTH_RVC_SSH_TEMPLATE, "__SM2CONN__" => sm2_connected ? "true" : "false"))
  write(joinpath(dir, "synthrvc_TP.xml"), _CGMES_SYNTH_RVC_TP)
  write(joinpath(dir, "synthrvc_SV.xml"), _CGMES_SYNTH_RVC_SV)
  return dir
end

# Synthetic 2W delivery (EQ+SSH+TP+SV) with a RatioTapChangerTable: slack ENI
# at a 110 kV bus, a 110/20 kV transformer whose end-1 RatioTapChanger stands
# at step 5 of 1..5, load at the 20 kV bus. The table ratio at step 5 (1.045)
# differs from the linear step formula (1 + 2 * 1.25 % = 1.025), and the
# table is not uniform. The SV profile is the closed-form two-bus solution
# with the table ratio: ideal ratio at the from side, series impedance on the
# end-2 base (the importer's 2W branch model), slack at 1.0 pu. `target_kV`
# is the TapChangerControl target, `point_x` a reactance correction in
# percent written on every table point (the importer applies it to the series
# reactance; the SV profile is computed without it, so a delivery with
# `point_x` is not checked against its SV). `control_enabled = false` writes
# the changer with controlEnabled false, so the import regulates it not.
const _RTC_TABLE_RATIOS = Dict(1 => 0.97, 2 => 0.985, 3 => 1.0, 4 => 1.02, 5 => 1.045)

function _cgmes_synth_rtc_table_dir(; target_kV::Float64 = 20.4, point_x::Float64 = 0.0, control_enabled::Bool = true)::String
  t = _RTC_TABLE_RATIOS[5]
  z = complex(0.6, 12.0) / (110.0^2 / 100.0)
  y = 1.0 / z
  s_load = complex(20.0, 5.0) / 100.0
  v1 = complex(1.0, 0.0)
  v2 = v1 / t
  for _ in 1:200
    v2 = v1 / t - z * conj(s_load / v2)
  end
  i = (v1 / t - v2) * y
  # power into the equipment at each terminal, MW/Mvar
  s_from = (v1 / t) * conj(i) * 100.0
  s_to = -v2 * conj(i) * 100.0
  fmt(x) = string(round(x; digits = 12))
  points = join(["<cim:RatioTapChangerTablePoint rdf:ID=\"_rtct_p$(k)\"><cim:TapChangerTablePoint.step>$(k)</cim:TapChangerTablePoint.step><cim:TapChangerTablePoint.ratio>$(r)</cim:TapChangerTablePoint.ratio><cim:TapChangerTablePoint.x>$(point_x)</cim:TapChangerTablePoint.x><cim:RatioTapChangerTablePoint.RatioTapChangerTable rdf:resource=\"#_rtct\"/></cim:RatioTapChangerTablePoint>" for (k, r) in sort(collect(_RTC_TABLE_RATIOS))], "\n")
  hdr = """<?xml version="1.0" encoding="UTF-8"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:cim="http://iec.ch/TC57/2013/CIM-schema-cim16#" xmlns:md="http://iec.ch/TC57/61970-552/ModelDescription/1#">"""
  eq = """$(hdr)
<md:FullModel rdf:about="urn:uuid:eqrtct"><md:Model.profile>http://entsoe.eu/CIM/EquipmentCore/3/1</md:Model.profile></md:FullModel>
<cim:BaseVoltage rdf:ID="_bv110"><cim:BaseVoltage.nominalVoltage>110</cim:BaseVoltage.nominalVoltage></cim:BaseVoltage>
<cim:BaseVoltage rdf:ID="_bv20"><cim:BaseVoltage.nominalVoltage>20</cim:BaseVoltage.nominalVoltage></cim:BaseVoltage>
<cim:ExternalNetworkInjection rdf:ID="_eni"><cim:IdentifiedObject.name>GRID</cim:IdentifiedObject.name><cim:ExternalNetworkInjection.referencePriority>1</cim:ExternalNetworkInjection.referencePriority></cim:ExternalNetworkInjection>
<cim:Terminal rdf:ID="_t_eni"><cim:Terminal.ConductingEquipment rdf:resource="#_eni"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:EnergyConsumer rdf:ID="_load"><cim:IdentifiedObject.name>LOAD_LV</cim:IdentifiedObject.name></cim:EnergyConsumer>
<cim:Terminal rdf:ID="_t_load"><cim:Terminal.ConductingEquipment rdf:resource="#_load"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:PowerTransformer rdf:ID="_t2w"><cim:IdentifiedObject.name>T2W</cim:IdentifiedObject.name></cim:PowerTransformer>
<cim:PowerTransformerEnd rdf:ID="_t2w_e1"><cim:PowerTransformerEnd.PowerTransformer rdf:resource="#_t2w"/><cim:TransformerEnd.endNumber>1</cim:TransformerEnd.endNumber><cim:PowerTransformerEnd.ratedU>110</cim:PowerTransformerEnd.ratedU><cim:PowerTransformerEnd.ratedS>40</cim:PowerTransformerEnd.ratedS><cim:PowerTransformerEnd.r>0.6</cim:PowerTransformerEnd.r><cim:PowerTransformerEnd.x>12.0</cim:PowerTransformerEnd.x><cim:TransformerEnd.Terminal rdf:resource="#_t_t2w_1"/></cim:PowerTransformerEnd>
<cim:PowerTransformerEnd rdf:ID="_t2w_e2"><cim:PowerTransformerEnd.PowerTransformer rdf:resource="#_t2w"/><cim:TransformerEnd.endNumber>2</cim:TransformerEnd.endNumber><cim:PowerTransformerEnd.ratedU>20</cim:PowerTransformerEnd.ratedU><cim:PowerTransformerEnd.ratedS>40</cim:PowerTransformerEnd.ratedS><cim:PowerTransformerEnd.r>0</cim:PowerTransformerEnd.r><cim:PowerTransformerEnd.x>0</cim:PowerTransformerEnd.x><cim:TransformerEnd.Terminal rdf:resource="#_t_t2w_2"/></cim:PowerTransformerEnd>
<cim:Terminal rdf:ID="_t_t2w_1"><cim:Terminal.ConductingEquipment rdf:resource="#_t2w"/><cim:ACDCTerminal.sequenceNumber>1</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:Terminal rdf:ID="_t_t2w_2"><cim:Terminal.ConductingEquipment rdf:resource="#_t2w"/><cim:ACDCTerminal.sequenceNumber>2</cim:ACDCTerminal.sequenceNumber></cim:Terminal>
<cim:RatioTapChanger rdf:ID="_rtc"><cim:IdentifiedObject.name>T2W_OLTC</cim:IdentifiedObject.name><cim:RatioTapChanger.TransformerEnd rdf:resource="#_t2w_e1"/><cim:RatioTapChanger.stepVoltageIncrement>1.25</cim:RatioTapChanger.stepVoltageIncrement><cim:TapChanger.lowStep>1</cim:TapChanger.lowStep><cim:TapChanger.highStep>5</cim:TapChanger.highStep><cim:TapChanger.neutralStep>3</cim:TapChanger.neutralStep><cim:RatioTapChanger.RatioTapChangerTable rdf:resource="#_rtct"/><cim:TapChanger.TapChangerControl rdf:resource="#_tcc"/></cim:RatioTapChanger>
<cim:RatioTapChangerTable rdf:ID="_rtct"><cim:IdentifiedObject.name>T2W_TABLE</cim:IdentifiedObject.name></cim:RatioTapChangerTable>
$(points)
<cim:TapChangerControl rdf:ID="_tcc"><cim:IdentifiedObject.name>T2W_CTRL</cim:IdentifiedObject.name><cim:RegulatingControl.mode rdf:resource="http://iec.ch/TC57/2013/CIM-schema-cim16#RegulatingControlModeKind.voltage"/><cim:RegulatingControl.Terminal rdf:resource="#_t_load"/></cim:TapChangerControl>
</rdf:RDF>
"""
  ssh = """$(hdr)
<md:FullModel rdf:about="urn:uuid:sshrtct"><md:Model.profile>http://entsoe.eu/CIM/SteadyStateHypothesis/1/1</md:Model.profile></md:FullModel>
<cim:ExternalNetworkInjection rdf:about="#_eni"><cim:ExternalNetworkInjection.p>$(fmt(-real(s_from)))</cim:ExternalNetworkInjection.p><cim:ExternalNetworkInjection.q>$(fmt(-imag(s_from)))</cim:ExternalNetworkInjection.q></cim:ExternalNetworkInjection>
<cim:EnergyConsumer rdf:about="#_load"><cim:EnergyConsumer.p>20</cim:EnergyConsumer.p><cim:EnergyConsumer.q>5</cim:EnergyConsumer.q></cim:EnergyConsumer>
<cim:RatioTapChanger rdf:about="#_rtc"><cim:TapChanger.step>5</cim:TapChanger.step><cim:TapChanger.controlEnabled>$(control_enabled)</cim:TapChanger.controlEnabled></cim:RatioTapChanger>
<cim:TapChangerControl rdf:about="#_tcc"><cim:RegulatingControl.enabled>true</cim:RegulatingControl.enabled><cim:RegulatingControl.targetValue>$(target_kV)</cim:RegulatingControl.targetValue><cim:RegulatingControl.targetDeadband>0.5</cim:RegulatingControl.targetDeadband></cim:TapChangerControl>
<cim:Terminal rdf:about="#_t_eni"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_load"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_t2w_1"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
<cim:Terminal rdf:about="#_t_t2w_2"><cim:ACDCTerminal.connected>true</cim:ACDCTerminal.connected></cim:Terminal>
</rdf:RDF>
"""
  tp = """$(hdr)
<md:FullModel rdf:about="urn:uuid:tprtct"><md:Model.profile>http://entsoe.eu/CIM/Topology/4/1</md:Model.profile></md:FullModel>
<cim:TopologicalNode rdf:ID="_tn_hv"><cim:IdentifiedObject.name>HV_BUS</cim:IdentifiedObject.name><cim:TopologicalNode.BaseVoltage rdf:resource="#_bv110"/></cim:TopologicalNode>
<cim:TopologicalNode rdf:ID="_tn_lv"><cim:IdentifiedObject.name>LV_BUS</cim:IdentifiedObject.name><cim:TopologicalNode.BaseVoltage rdf:resource="#_bv20"/></cim:TopologicalNode>
<cim:Terminal rdf:about="#_t_eni"><cim:Terminal.TopologicalNode rdf:resource="#_tn_hv"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_load"><cim:Terminal.TopologicalNode rdf:resource="#_tn_lv"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_t2w_1"><cim:Terminal.TopologicalNode rdf:resource="#_tn_hv"/></cim:Terminal>
<cim:Terminal rdf:about="#_t_t2w_2"><cim:Terminal.TopologicalNode rdf:resource="#_tn_lv"/></cim:Terminal>
</rdf:RDF>
"""
  sv = """$(hdr)
<md:FullModel rdf:about="urn:uuid:svrtct"><md:Model.profile>http://entsoe.eu/CIM/StateVariables/4/1</md:Model.profile></md:FullModel>
<cim:SvVoltage rdf:ID="_sv_hv"><cim:SvVoltage.TopologicalNode rdf:resource="#_tn_hv"/><cim:SvVoltage.v>110</cim:SvVoltage.v><cim:SvVoltage.angle>0</cim:SvVoltage.angle></cim:SvVoltage>
<cim:SvVoltage rdf:ID="_sv_lv"><cim:SvVoltage.TopologicalNode rdf:resource="#_tn_lv"/><cim:SvVoltage.v>$(fmt(20.0 * abs(v2)))</cim:SvVoltage.v><cim:SvVoltage.angle>$(fmt(rad2deg(angle(v2))))</cim:SvVoltage.angle></cim:SvVoltage>
<cim:SvTapStep rdf:ID="_sv_tap"><cim:SvTapStep.TapChanger rdf:resource="#_rtc"/><cim:SvTapStep.position>5</cim:SvTapStep.position></cim:SvTapStep>
<cim:SvPowerFlow rdf:ID="_svpf_1"><cim:SvPowerFlow.Terminal rdf:resource="#_t_t2w_1"/><cim:SvPowerFlow.p>$(fmt(real(s_from)))</cim:SvPowerFlow.p><cim:SvPowerFlow.q>$(fmt(imag(s_from)))</cim:SvPowerFlow.q></cim:SvPowerFlow>
<cim:SvPowerFlow rdf:ID="_svpf_2"><cim:SvPowerFlow.Terminal rdf:resource="#_t_t2w_2"/><cim:SvPowerFlow.p>$(fmt(real(s_to)))</cim:SvPowerFlow.p><cim:SvPowerFlow.q>$(fmt(imag(s_to)))</cim:SvPowerFlow.q></cim:SvPowerFlow>
</rdf:RDF>
"""
  dir = mktempdir()
  write(joinpath(dir, "synthrtct_EQ.xml"), eq)
  write(joinpath(dir, "synthrtct_SSH.xml"), ssh)
  write(joinpath(dir, "synthrtct_TP.xml"), tp)
  write(joinpath(dir, "synthrtct_SV.xml"), sv)
  return dir
end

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

function _cgmes_synth_store()::CGMESStore
  dir = mktempdir()
  write(joinpath(dir, "synth_EQ.xml"), _CGMES_SYNTH_EQ)
  write(joinpath(dir, "synth_SSH.xml"), _CGMES_SYNTH_SSH)
  write(joinpath(dir, "synth_DIFF.xml"), _CGMES_SYNTH_DIFF)
  return loadCGMES(dir)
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

# A copy of a loaded SmallGrid store with small islands on new nodes, each
# node with an SvVoltage of 1.03 pu, for the islands without a slack:
#   A: a2 - a1, a load of 11.3 MW and an EquivalentInjection with P = 0 and
#      Q = 0.7 MVAr: no source
#   B: b1 - b2, a machine with referencePriority 7 and 5 MW at b1, an
#      EquivalentInjection with 20 MW, a load and a machine with
#      referencePriority 1 drawing 3 MW at b2
#   C: c1 - c2, EquivalentInjections with +10 MW and -70.3 MW, no maxP:
#      every bus has degree 1 (the fragment of a network equivalent)
#   D: d1 - d2 - d3, network injections at d1 (10 of 100 MW) and d2 (20 of
#      50 MW), an EquivalentInjection with 40 MW at d3, a load and a network
#      injection drawing 5 MW with maxP 200 MW at d2
#   E: e1 - e2 - e3, no maxP: an EquivalentInjection with +10 MW at e1
#      (degree 1), one drawing 70.3 MW at e2 (degree 2), a load at e3
#   F: f1 - f2, an EquivalentInjection drawing 5 MW and a load: no source
#   G: g1 - g2, a machine drawing 3 MW at g1 whose voltage RegulatingControl
#      (1.02 pu) sits on the terminal of a load at g2
#   H: h1 - h2, an EquivalentInjection drawing 8 MW and a load that feeds
#      10 MW in: no source
# None of these units but the machine on G regulates its voltage.
# With `linked = true` the store gets only island J instead:
#   J: j1 - j2 = jx = j3 - j4, closed Breakers j2 - jx and jx - j3, jx has
#      no branch: EquivalentInjections with 10 MW at j1 and 20 MW at j4,
#      loads at j2 and j3, no regulation
function _cgmes_f2_island_store(loaded::CGMESStore; linked::Bool = false)::CGMESStore
  CI = SparlectraAdapters.CGMESImporter
  s = deepcopy(loaded)
  host = first(objectsOf(s, :EnergyConsumer))
  host_t = only(t for t in objectsOf(s, :Terminal) if get(t.refs, :ConductingEquipment, "") == host.mrid)
  bv = s.objects[host_t.refs[:TopologicalNode]].refs[:BaseVoltage]
  vn = num(s.objects[bv], :nominalVoltage)
  add!(mrid, class, attrs, refs = Dict{Symbol,String}()) = (s.objects[mrid] = CI.CIMObject(mrid, class, Dict{Symbol,String}(attrs), Dict{Symbol,String}(refs), "f2_test"); push!(get!(Vector{String}, s.byclass, class), mrid))
  term!(eq, tn, seq = 1) = add!(string(eq, "_t", seq), :Terminal, Dict(:sequenceNumber => string(seq), :connected => "true"), Dict(:ConductingEquipment => eq, :TopologicalNode => tn))
  function line!(mrid, a, b)
    add!(mrid, :ACLineSegment, Dict(:name => uppercase(mrid), :r => "1.0", :x => "5.0", :bch => "0"), Dict(:BaseVoltage => bv))
    term!(mrid, a, 1)
    term!(mrid, b, 2)
  end
  unit!(mrid, class, tn, attrs) = (add!(mrid, class, merge(Dict(:name => uppercase(mrid)), attrs)); term!(mrid, tn))
  function node!(tn)
    add!(tn, :TopologicalNode, Dict(:name => uppercase(tn)), Dict(:BaseVoltage => bv))
    add!(string(tn, "_sv"), :SvVoltage, Dict(:v => string(1.03 * vn), :angle => "2.0"), Dict(:TopologicalNode => tn))
  end
  if linked
    foreach(node!, ("_f2_j1", "_f2_j2", "_f2_jx", "_f2_j3", "_f2_j4"))
    line!("_f2_lj1", "_f2_j1", "_f2_j2")
    line!("_f2_lj2", "_f2_j3", "_f2_j4")
    for (sw, a, b) in (("_f2_sw_j2", "_f2_j2", "_f2_jx"), ("_f2_sw_j3", "_f2_jx", "_f2_j3"))
      add!(sw, :Breaker, Dict(:name => uppercase(sw), :open => "false"))
      term!(sw, a, 1)
      term!(sw, b, 2)
    end
    unit!("_f2_ei_j1", :EquivalentInjection, "_f2_j1", Dict(:p => "-10", :q => "0"))
    unit!("_f2_ei_j4", :EquivalentInjection, "_f2_j4", Dict(:p => "-20", :q => "0"))
    unit!("_f2_load_j2", :EnergyConsumer, "_f2_j2", Dict(:p => "12", :q => "0"))
    unit!("_f2_load_j3", :EnergyConsumer, "_f2_j3", Dict(:p => "15", :q => "0"))
    return s
  end
  foreach(node!, ("_f2_a1", "_f2_a2", "_f2_b1", "_f2_b2", "_f2_c1", "_f2_c2", "_f2_d1", "_f2_d2", "_f2_d3", "_f2_e1", "_f2_e2", "_f2_e3", "_f2_f1", "_f2_f2", "_f2_g1", "_f2_g2", "_f2_h1", "_f2_h2"))
  line!("_f2_la", "_f2_a1", "_f2_a2")
  unit!("_f2_ei_a", :EquivalentInjection, "_f2_a1", Dict(:p => "0", :q => "-0.7"))
  unit!("_f2_load_a", :EnergyConsumer, "_f2_a2", Dict(:p => "11.3", :q => "2"))
  # CGMES load sign convention: a unit with p < 0 injects
  line!("_f2_lb", "_f2_b1", "_f2_b2")
  unit!("_f2_sm_b", :SynchronousMachine, "_f2_b1", Dict(:p => "-5", :q => "0", :ratedS => "50", :minQ => "-20", :maxQ => "20", :referencePriority => "7"))
  unit!("_f2_ei_b", :EquivalentInjection, "_f2_b2", Dict(:p => "-20", :q => "0"))
  unit!("_f2_load_b", :EnergyConsumer, "_f2_b2", Dict(:p => "24", :q => "1"))
  unit!("_f2_sm_b2", :SynchronousMachine, "_f2_b2", Dict(:p => "3", :q => "0", :ratedS => "50", :minQ => "-20", :maxQ => "20", :referencePriority => "1"))
  line!("_f2_lc", "_f2_c1", "_f2_c2")
  unit!("_f2_ei_c1", :EquivalentInjection, "_f2_c1", Dict(:p => "-10", :q => "0"))
  unit!("_f2_ei_c2", :EquivalentInjection, "_f2_c2", Dict(:p => "70.3", :q => "0"))
  line!("_f2_ld1", "_f2_d1", "_f2_d2")
  line!("_f2_ld2", "_f2_d2", "_f2_d3")
  unit!("_f2_eni_d1", :ExternalNetworkInjection, "_f2_d1", Dict(:p => "-10", :q => "0", :minP => "0", :maxP => "100"))
  unit!("_f2_eni_d2", :ExternalNetworkInjection, "_f2_d2", Dict(:p => "-20", :q => "0", :minP => "0", :maxP => "50"))
  unit!("_f2_ei_d3", :EquivalentInjection, "_f2_d3", Dict(:p => "-40", :q => "0"))
  unit!("_f2_load_d", :EnergyConsumer, "_f2_d2", Dict(:p => "75", :q => "3"))
  unit!("_f2_eni_d2b", :ExternalNetworkInjection, "_f2_d2", Dict(:p => "5", :q => "0", :minP => "-200", :maxP => "200"))
  line!("_f2_le1", "_f2_e1", "_f2_e2")
  line!("_f2_le2", "_f2_e2", "_f2_e3")
  unit!("_f2_ei_e1", :EquivalentInjection, "_f2_e1", Dict(:p => "-10", :q => "0"))
  unit!("_f2_ei_e2", :EquivalentInjection, "_f2_e2", Dict(:p => "70.3", :q => "0"))
  unit!("_f2_load_e", :EnergyConsumer, "_f2_e3", Dict(:p => "1", :q => "0"))
  line!("_f2_lf", "_f2_f1", "_f2_f2")
  unit!("_f2_ei_f", :EquivalentInjection, "_f2_f1", Dict(:p => "5", :q => "0"))
  unit!("_f2_load_f", :EnergyConsumer, "_f2_f2", Dict(:p => "2", :q => "0"))
  line!("_f2_lg", "_f2_g1", "_f2_g2")
  unit!("_f2_load_g", :EnergyConsumer, "_f2_g2", Dict(:p => "2", :q => "0"))
  add!("_f2_rc_g", :RegulatingControl, Dict(:name => "_F2_RC_G", :mode => "http://iec.ch/TC57/2013/CIM-schema-cim16#RegulatingControlModeKind.voltage", :enabled => "true", :targetValue => string(1.02 * vn)), Dict(:Terminal => "_f2_load_g_t1"))
  add!("_f2_sm_g", :SynchronousMachine, Dict(:name => "_F2_SM_G", :p => "3", :q => "0", :ratedS => "50", :minQ => "-20", :maxQ => "20"), Dict(:RegulatingControl => "_f2_rc_g"))
  term!("_f2_sm_g", "_f2_g1")
  line!("_f2_lh", "_f2_h1", "_f2_h2")
  unit!("_f2_ei_h", :EquivalentInjection, "_f2_h1", Dict(:p => "8", :q => "0"))
  unit!("_f2_load_h", :EnergyConsumer, "_f2_h2", Dict(:p => "-10", :q => "0"))
  return s
end

function run_cgmes_importer_tests()
  @testset "CGMES importer" begin (function ()
    store = _cgmes_synth_store()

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
    # SV profile is the source's solution with the Q limits of the EQ file
    # (ten units of sp_case118 at a limit, holding it as their SSH q), so the
    # profile is the solution of the delivery itself and an import that
    # rebuilds the model reproduces it to the rounding of the files. Every
    # solve below runs with Q limits for the same reason.
    fixture_cases = [
      # (case, buses, branches, links, slack, source loader)
      ("sp_case14", 14, 17, 0, "Ostheim_110", () -> importSCF(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_case14.scf.json"))),
      ("sp_case118", 118, 186, 0, "Westeck_138", () -> createNetFromMatPowerFile(filename = joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "sp_case118.m"), flatstart = false, enable_pq_gen_controllers = true, bus_shunt_model = :admittance, matpower_shift_sign = 1.0, matpower_shift_unit = :deg, matpower_ratio = :normal, tap_changer_model = :ideal, apply_bus_names = true)),
      ("sp_casePST", 9, 8, 1, "1", () -> importSCF(joinpath(pkgdir(Sparlectra), "data", "scf", "sp_casePST.scf.json"))),
    ]
    solve_fixture!(net; kwargs...) = runpf!(net, 60, 1e-8, 0; method = :rectangular, qlimits_enabled = true, kwargs...)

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

    @testset "import_analysis_mode service run (synthetic deliveries)" begin (function ()
      root = mktempdir()
      cfgia = joinpath(root, "c.yaml")
      write(cfgia, "config_version: 1\npower_flow:\n  max_iter: 40\n")

      # Healthy delivery: succeeded, importable, artifact written. The
      # service accepts case FILES, so the synthetic delivery is packed as
      # a zip.
      okcase = joinpath(mktempdir(), "synth3w.zip")
      ZipArchives.ZipWriter(okcase) do w
        for f in readdir(_cgmes_synth3w_dir(); join = true)
          ZipArchives.zip_newfile(w, basename(f))
          write(w, read(f, String))
        end
      end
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
    end)() end

    # The Web UI "Short circuit" button's service path: negative cases must
    # fail with explicit reasons, never with empty tables (the run on a
    # checked-in delivery is above).
    @testset "short_circuit_mode service run rejects non-CGMES cases and mode mixing" begin (function ()
      root = mktempdir()
      cfgsc = joinpath(root, "c.yaml")
      write(cfgsc, "config_version: 1\npower_flow:\n  max_iter: 40\n")
      mpcase = abspath(joinpath(pkgdir(SparlectraAdapters), "data", "mpower", "warmup_casePST.m"))
      # MATPOWER case: explicit rejection, no artifacts
      mp = start_powerflow_run(Dict("casefile" => mpcase, "config_file" => cfgsc, "output_root" => root, "short_circuit_mode" => true))
      @test mp["success"] === false
      @test mp["reason"] == "short_circuit_requires_cgmes"
      # diagnose_mode and short_circuit_mode are mutually exclusive
      both = start_powerflow_run(Dict("casefile" => mpcase, "config_file" => cfgsc, "output_root" => root, "short_circuit_mode" => true, "diagnose_mode" => true))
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
        # cgmes_import_report.md: with the switch the counts, without it the
        # one line
        for (rd, expected) in ((true, dynamicsReportLines(f_on)), (false, dynamicsReportLines(f_off)))
          local out = mktempdir()
          local cfg = joinpath(out, "c.yaml")
          write(cfg, "config_version: 1\ncgmes_import:\n  path: \"" * paths[2] * ";" * paths[3] * "\"\n  read_dynamics: " * string(rd) * "\n")
          local r = run_sparlectra_api(casefile = paths[1], config_file = cfg, output_dir = out, case_format = :cgmes)
          @test r.status == :succeeded
          local text = cgmes_report_plain(out)
          @test occursin("\nDynamic data (DY profile)\n" * join(expected, "\n") * "\nShort-circuit source data", text)
        end
        # the configured import, the YAML loader and the adapter options
        # forward the switch
        @test !SparlectraConfig().cgmes.read_dynamics
        @test ps_of(importCGMES(SparlectraConfig(cgmes = SparlectraAdapters.CGMESImportConfig(read_dynamics = true)); path = dys, name = "sg_dy_cfg"), "TwinBrch SM").dynamics === tw
        @test SparlectraAdapters.CGMESImportConfig(Dict{String,Any}("cgmes_import" => Dict{String,Any}("read_dynamics" => true))).read_dynamics
        @test SparlectraAdapters.cgmes_adapter_options(SparlectraConfig(cgmes = SparlectraAdapters.CGMESImportConfig(read_dynamics = true))).read_dynamics
      end)() end
    end)() end
  end)() end
end
