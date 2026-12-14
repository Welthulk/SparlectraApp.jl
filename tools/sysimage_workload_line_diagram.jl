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

# file: tools/sysimage_workload_line_diagram.jl
# purpose: precompile execution workload for the line diagram renderer
#          package that SPARLECTRA_LINE_DIAGRAM names. tools/build_sysimage.jl
#          and tools/build_app.jl add this file to the workload only when
#          that package goes into the image, so the file can load it
#          unconditionally. The package is not named here: the build process
#          that runs this file inherits the variable, and the package is
#          loaded by that name through Base.require, from the environment
#          the build put it into. It draws one small hand-built layout (no
#          external data, no download) the way the Web UI does: through the
#          registered renderer with the diagram and width keywords, plus the
#          item data a renderer reads. Never run this file directly;
#          PackageCompiler executes it in a child process during the build.
#
#          Deliberately no `if` anywhere in this file: a guarded block of a
#          workload is compiled as a whole before it runs, the decision
#          belongs to the build script that picks the workload files.

using Sparlectra

# the renderer package by the name the build planned with (the same
# variable, surrounding blanks dropped as in tools/sysimage_launcher.jl);
# its __init__ registers the renderer with Sparlectra
Base.require(Base.identify_package(String(strip(ENV["SPARLECTRA_LINE_DIAGRAM"]))))

# Same progress protocol as tools/sysimage_workload.jl: one prefixed line on
# stdout moves the console progress line of the parent build script.
println(stdout, "@@SPARLECTRA_STEP@@ line diagram")
flush(stdout)

# A 110 kV busbar with an external grid, a transformer to a 20 kV busbar
# with a shunt, a line to a second 20 kV busbar with a load, an open switch
# to a third with a generator, and a wire without an element: one item of
# every kind a CGMES DL profile or an SCF layout block delivers, except the
# three-winding transformer, which draws with the same primitives.
function _line_diagram_workload_net()
  net = Net(name = "line_diagram_workload", baseMVA = 100.0)
  addBus!(net = net, busName = "HV", vn_kV = 110.0)
  addBus!(net = net, busName = "MV", vn_kV = 20.0)
  addBus!(net = net, busName = "MV2", vn_kV = 20.0)
  addBus!(net = net, busName = "MV3", vn_kV = 20.0)
  add2WTrafo!(net = net, fromBus = "HV", toBus = "MV", sn_mva = 40.0, vk_percent = 12.0, vkr_percent = 0.5, pfe_kw = 20.0, i0_percent = 0.1)
  trafo = length(net.branchVec)
  addPIModelACLine!(net = net, fromBus = "MV", toBus = "MV2", r_pu = 0.01, x_pu = 0.05, b_pu = 0.0, status = 1)
  line = length(net.branchVec)
  switch = addLink!(net = net, fromBus = "MV2", toBus = "MV3", status = 0)
  addProsumer!(net = net, busName = "HV", type = "EXTERNALNETWORKINJECTION", referencePri = "HV", vm_pu = 1.0, va_deg = 0.0)
  addProsumer!(net = net, busName = "MV2", type = "ENERGYCONSUMER", p = 10.0, q = 3.0)
  addProsumer!(net = net, busName = "MV3", type = "SYNCHRONOUSMACHINE", p = 5.0, q = 0.0)
  addShunt!(net = net, busName = "MV", pShunt = 0.0, qShunt = 5.0)
  bus(name) = net.busDict[name]
  # the coordinates as Float64 tuples, the type LayoutItem stores
  item(kind, index, points) = LayoutItem(kind, index, Int[], [(Float64(x), Float64(y)) for (x, y) in points], 0.0)
  items = [
    item(:node, bus("HV"), [(0, 0), (200, 0)]),
    item(:branch, trafo, [(100, 40)]),
    item(:node, bus("MV"), [(0, 80), (200, 80)]),
    item(:branch, line, [(150, 80), (150, 160)]),
    item(:node, bus("MV2"), [(100, 160), (250, 160)]),
    item(:wire, 0, [(250, 160), (250, 220)]),
    item(:switch, switch, [(250, 190)]),
    item(:node, bus("MV3"), [(200, 220), (300, 220)]),
    item(:unit, 1, [(50, -20)]),
    item(:unit, 2, [(120, 190)]),
    item(:unit, 3, [(280, 250)]),
    item(:shunt, 1, [(30, 100)]),
  ]
  net.layout = NetLayout([NetDiagram("line_diagram_workload", items)], true, String[])
  return net
end

function _line_diagram_workload()
  net = _line_diagram_workload_net()
  # the call of the Web UI (src/webui/line_diagram.jl): the registered
  # renderer with both keywords, and the data of every item
  svg = layout_renderer()(net; diagram = 1, width = 1600)
  infos = [layout_item_info(net, it) for it in net.layout.diagrams[1].items]
  println("line diagram workload: ", length(svg), " bytes of SVG, ", length(infos), " items")
  return nothing
end

# A failed draw is a gap in the trace, not a broken image (the rule of
# tools/sysimage_workload.jl): the error is printed into the build log and
# the build goes on.
try
  _line_diagram_workload()
catch err
  println("line diagram workload FAILED (a trace gap, not a broken image): ", sprint(showerror, err))
end
