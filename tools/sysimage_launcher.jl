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
#
# file: tools/sysimage_launcher.jl
# purpose: the decisions every Sparlectra launcher has to make BEFORE the
#          package can be loaded: is this checkout's environment resolvable
#          at all, and is there a usable sysimage to relaunch through. Deliberately a module on plain Base (TOML and SHA are
#          stdlib): start_webui.jl includes it BEFORE `using Sparlectra`,
#          because the whole point is to decide whether this process should
#          be replaced by one that starts from the image. Being a module also
#          makes the decision testable without starting a Web UI. It also
#          owns the decision about the line diagram renderer
#          (the package SPARLECTRA_LINE_DIAGRAM names), shared by the start
#          and both builds.

module SysimageLauncher

using TOML
using SHA

export handle_sysimage, console_answer, unresolved_dependencies, compat_lower_bound, outdated_dependencies, repair_environment, prepare_environments, sysimage_source_roots, sysimage_build_script, external_sysimage, remove_stale_sysimage, running_on_sysimage, warm_webui_page, remote_requested, ENV_ONLY_FLAG, REMOTE_FLAG
export line_diagram_setting, line_diagram_plan, line_diagram_build_report, line_diagram_meta, line_diagram_image_problem, load_line_diagram, LINE_DIAGRAM_ENV

const REBUILD_FLAG = "--rebuild-sysimage"
const NO_IMAGE_FLAG = "--no-sysimage"
# prepare the environments and compile, then leave: what a fresh checkout
# needs before the first real start, and what a test can run headless
const ENV_ONLY_FLAG = "--env-only"
# remote mode: the Web UI is used from another machine, no browser window
# opens on this one and the server runs until it is stopped. The flag passes
# through the relaunch on the sysimage like every other argument.
const REMOTE_FLAG = "--remote"

"""
    remote_requested(args) -> Bool

Whether the launcher arguments ask for the remote mode of the Web UI
(`--remote`): no browser window on this machine, the server runs until it
is stopped, and `webui.remote_mode` of the configuration decides between
the SSH tunnel and a direct bind.
"""
remote_requested(args::AbstractVector{<:AbstractString})::Bool = REMOTE_FLAG in args

"Path of the Web UI sysimage for this platform (mirrors default_webui_output_root)."
function sysimage_path()::String
  if Sys.isapple()
    return joinpath(homedir(), "Library", "Application Support", "Sparlectra", "WebUI", "sysimage", "sparlectra.dylib")
  elseif Sys.iswindows()
    return joinpath(get(ENV, "LOCALAPPDATA", joinpath(homedir(), "AppData", "Local")), "Sparlectra", "WebUI", "sysimage", "sparlectra.dll")
  end
  state = get(ENV, "XDG_STATE_HOME", joinpath(homedir(), ".local", "state"))
  return joinpath(state, "sparlectra", "webui", "sysimage", "sparlectra.so")
end

"""
    sysimage_source_roots(project_dir) -> Vector{String}

The source trees an image built for `project_dir` depends on: the
project's own `src`, and the `src` of Sparlectra and SparlectraAdapters
when the `Manifest.toml` of `project_dir` takes them from a folder by path
(a Sparlectra checkout developed with `tools/dev_env.jl`). An edit in any of
these trees outdates the image. A registered copy of a package never
changes, so it is not watched. Read from the manifest, no package is loaded.
"""
function sysimage_source_roots(project_dir::AbstractString)::Vector{String}
  roots = [joinpath(project_dir, "src")]
  manifest = joinpath(project_dir, "Manifest.toml")
  isfile(manifest) || return roots
  parsed = try
    TOML.parsefile(manifest)
  catch err
    # expected failure: a truncated or hand-edited manifest; the start
    # reports such an environment as unresolved before it gets here
    err isa TOML.ParserError || rethrow()
    return roots
  end
  deps = get(parsed, "deps", Dict{String,Any}())
  for name in ("Sparlectra", "SparlectraAdapters"), entry in get(deps, name, Any[])
    path = entry isa AbstractDict ? get(entry, "path", nothing) : nothing
    path isa AbstractString && push!(roots, joinpath(normpath(joinpath(project_dir, path)), "src"))
  end
  return roots
end

"""
    developed_library_dirs() -> Vector{String}

The folders of Sparlectra and SparlectraAdapters when the active environment
takes them by path (a Sparlectra checkout developed with `tools/dev_env.jl`),
empty for registered copies. The builds develop these folders into their
own environment, so the image or the app holds the library the Web UI runs
with. Read through the code loading of Base, no package is loaded.
"""
function developed_library_dirs()::Vector{String}
  depots = [joinpath(normpath(abspath(d)), "packages") for d in DEPOT_PATH]
  dirs = String[]
  for name in ("Sparlectra", "SparlectraAdapters")
    id = Base.identify_package(name)
    id === nothing && continue
    entry = Base.locate_package(id)
    entry === nothing && continue
    dir = normpath(dirname(dirname(entry)))
    any(d -> startswith(dir, d), depots) || push!(dirs, dir)
  end
  return dirs
end

# the build script lives in the tools directory of the application package
sysimage_build_script(project_dir::AbstractString)::String = joinpath(project_dir, "tools", "build_sysimage.jl")

# the metadata file that belongs to the managed image, next to it
sysimage_meta_path(image::AbstractString)::String = joinpath(dirname(image), "sysimage_meta.toml")

"""
    external_sysimage(managed; current = <image of this process>) -> Union{Nothing,String}

The image this process was started on when it is neither the stock Julia
image nor the managed one: an image given from outside with `-J`. Such an
image is not checked, not rebuilt and never removed; `nothing` otherwise.
"""
function external_sysimage(managed::AbstractString; current::AbstractString = unsafe_string(Base.JLOptions().image_file))::Union{Nothing,String}
  isempty(current) && return nothing
  startswith(basename(current), "sys.") && return nothing
  same = try
    isfile(current) && isfile(managed) && realpath(current) == realpath(managed)
  catch
    false
  end
  return same ? nothing : String(current)
end

"""
    remove_stale_sysimage(image) -> Symbol

Delete the managed image and its metadata file, nothing else: the two known
paths, no wildcard. Returns `:removed`, `:absent` when neither exists, or
`:locked` when the file cannot be deleted (Windows keeps an image open
while another Julia runs on it); then a message says so, the start goes on
without an image and the next start tries again.
"""
function remove_stale_sysimage(image::AbstractString)::Symbol
  meta = sysimage_meta_path(image)
  (isfile(image) || isfile(meta)) || return :absent
  try
    isfile(image) && rm(image)
    isfile(meta) && rm(meta)
    return :removed
  catch err
    println("The outdated sysimage could not be removed (", first(sprint(showerror, err), 120), "); it stays in place and is not used. The next start tries again.")
    return :locked
  end
end

"""
Return `nothing` when the image at `path` can be used, otherwise a short
reason naming what is wrong. Three things are checked, and the third one is
the expensive lesson: the meta file pins the Julia version and the Manifest
hash, i.e. the DEPENDENCIES, and says nothing about this package's own code.
Editing `src/` leaves the Manifest untouched, so an image built before the
edit still looked fresh and the Web UI silently served the old code. A
source file newer than the image therefore counts as outdated.

`Sparlectra.webui_sysimage_problem` makes the same decision for the Web UI's
sysimage page and cannot be called from here: this function decides whether
the current process should be REPLACED by one booting from the image, which
is settled before the package is loaded. `test/test_webui.jl` asserts that
both implementations agree, so the duplication cannot drift unnoticed.
"""
function sysimage_problem(path::AbstractString, project_dir::AbstractString)::Union{Nothing,String}
  meta_path = joinpath(dirname(path), "sysimage_meta.toml")
  (isfile(path) && isfile(meta_path)) || return "no sysimage found"
  meta = try
    TOML.parsefile(meta_path)
  catch
    return "the sysimage metadata is unreadable"
  end
  built_for = get(meta, "julia_version", "")
  built_for == string(VERSION) || return "the sysimage was built for Julia $(built_for), this is $(VERSION)"
  manifest = joinpath(project_dir, "Manifest.toml")
  if isfile(manifest)
    current = bytes2hex(open(sha256, manifest))
    get(meta, "manifest_sha256", "") == current || return "the sysimage does not match the current Manifest.toml"
  end
  image_time = mtime(path)
  for src in sysimage_source_roots(project_dir)
    isdir(src) || continue
    for (root, _, files) in walkdir(src), f in files
      endswith(f, ".jl") || continue
      mtime(joinpath(root, f)) > image_time && return "the sysimage is older than $(src)"
    end
  end
  return nothing
end

# a directory in one spelling: the real path when it exists (symlinked state
# roots, case on Windows), no trailing separator (SPARLECTRA_APP_ROOT ends
# with one, the launcher's project_dir does not)
_comparable_dir(dir::AbstractString)::String = rstrip(isdir(dir) ? realpath(dir) : normpath(abspath(dir)), ['/', '\\'])

"""
    foreign_sysimage_owner(image, project_dir) -> Union{Nothing,String}

The project directory recorded in the image metadata (`project_dir`) when it
names another checkout than `project_dir`, otherwise `nothing`: same
checkout, no such key (an image built before the key existed), or no
readable metadata (`sysimage_problem` reports that case). There is one image
per user, so a second checkout (a release clone next to the development
checkout) finds the image of the first one; it must neither use nor delete
it.
"""
function foreign_sysimage_owner(image::AbstractString, project_dir::AbstractString)::Union{Nothing,String}
  meta_path = sysimage_meta_path(image)
  (isfile(image) && isfile(meta_path)) || return nothing
  meta = try
    TOML.parsefile(meta_path)
  catch err
    # expected failure: a truncated or hand-edited metadata file;
    # sysimage_problem reports it as unreadable
    err isa TOML.ParserError || rethrow()
    return nothing
  end
  recorded = get(meta, "project_dir", "")
  (recorded isa AbstractString && !isempty(recorded)) || return nothing
  return _comparable_dir(recorded) == _comparable_dir(project_dir) ? nothing : String(recorded)
end

# --- line diagram renderer -----------------------------------------------------
# Sparlectra keeps the diagram layout and a registration point for a renderer
# (register_layout_renderer!); the drawing itself is a separate package that
# registers itself there from its __init__. Neither Sparlectra nor this
# application depends on such a package or knows one by name: the package is
# named by SPARLECTRA_LINE_DIAGRAM and looked up through the load path, its
# UUID and version come from its own project file. Whether it is used is
# decided here, on plain Base, for the three places that need the answer: the
# start (start_webui.jl), the sysimage build (tools/build_sysimage.jl) and the
# app build (tools/build_app.jl). One variable, one finder and one set of
# report lines, so the three cannot disagree.

"""
The environment variable that names the line diagram renderer package, for
example `SPARLECTRA_LINE_DIAGRAM=MyRenderer`. Unset, empty or `off`: no
renderer is loaded, the builds leave it out and the Line diagram button
shows its note.
"""
const LINE_DIAGRAM_ENV = "SPARLECTRA_LINE_DIAGRAM"
# The library, for the two calls into its registration point
# (layout_renderer, register_layout_renderer!) after it has been loaded.
const SPARLECTRA_UUID = Base.UUID("31ce9bba-fd9d-44a1-b005-f5f509afda38")

# The notice about `auto` or the warning about an invalid value goes out once
# per process. A start reads the setting twice (the sysimage decision and the
# load), and the second read would otherwise repeat the same line.
const _LINE_DIAGRAM_WARNED = Ref(false)

# A package name as Pkg accepts it: a Julia identifier without `!`.
_line_diagram_package_name(value::AbstractString)::Bool = Base.isidentifier(value) && !occursin('!', value)

"""
    line_diagram_setting(; env = ENV, io = stdout, warn = true) -> String

The renderer package `SPARLECTRA_LINE_DIAGRAM` names, or `""` for none.
Surrounding blanks do not matter. Unset, empty and `off` (any case) give
`""` without a word. `auto` (any case), the default of earlier versions that
looked for one fixed package, gives `""` with one notice line: there is no
name to look for. A value that is not a valid package name (a Julia
identifier without `!`) gives `""` with one warning line. Both lines go to
`io`, once per process and only with `warn = true`.
"""
function line_diagram_setting(; env = ENV, io::IO = stdout, warn::Bool = true)::String
  raw = String(get(env, LINE_DIAGRAM_ENV, ""))
  value = String(strip(raw))
  (isempty(value) || lowercase(value) == "off") && return ""
  is_auto = lowercase(value) == "auto"
  !is_auto && _line_diagram_package_name(value) && return value
  # neither must stop the start, and neither may switch the drawing off
  # without a word: say it once, then behave like unset
  if warn && !_LINE_DIAGRAM_WARNED[]
    _LINE_DIAGRAM_WARNED[] = true
    if is_auto
      println(io, "Note: ", LINE_DIAGRAM_ENV, "=", repr(raw), " is no longer used; set it to the name of the renderer package. No renderer is loaded.")
    else
      println(io, "Warning: ", LINE_DIAGRAM_ENV, "=", repr(raw), " is not a package name; no renderer is loaded.")
    end
  end
  return ""
end

# Version and UUID from the package's own project file. A copy without a
# readable one (a hand-made directory on the load path) is still loadable by
# its name alone; the report line then says "unknown" instead of a version
# and the UUID stays `nothing`.
function _line_diagram_project(root::AbstractString)
  for name in ("JuliaProject.toml", "Project.toml")
    path = joinpath(root, name)
    isfile(path) || continue
    project = try
      TOML.parsefile(path)
    catch err
      # expected failure: a broken project file; the version is then unknown,
      # which the report line shows
      err isa TOML.ParserError || rethrow()
      return ("unknown", nothing)
    end
    return (string(get(project, "version", "unknown")), tryparse(Base.UUID, string(get(project, "uuid", ""))))
  end
  return ("unknown", nothing)
end

"""
    line_diagram_plan(; env = ENV, finder = Base.find_package, io = stdout, warn = true) -> NamedTuple

What to do about the line diagram renderer. `package` is the name
`SPARLECTRA_LINE_DIAGRAM` gives ([`line_diagram_setting`](@ref)), `""` for
none. `state` is `:off` (no name), `:absent` (the named package is not found
through the load path) or `:installed`; for `:installed` the fields `root`
(package directory), `entry` (its source file), `version` (from its project
file, `"unknown"` without one) and `uuid` (from its project file, `nothing`
without one) are set, otherwise they are empty and `uuid` is `nothing`.

"Installed" means `Base.find_package(<name>)` finds it through the normal
load path: the active environment, the default environment `@v#.#`, or an
environment stacked in with `JULIA_LOAD_PATH`. `finder` is the seam for a
test: it takes the package name and returns the source file or `nothing`.
"""
function line_diagram_plan(; env = ENV, finder = Base.find_package, io::IO = stdout, warn::Bool = true)
  package = line_diagram_setting(; env, io, warn)
  none = (state = isempty(package) ? :off : :absent, package = package, root = "", entry = "", version = "", uuid = nothing)
  # off: the finder is not even asked, so an installed copy is never touched
  isempty(package) && return none
  entry = finder(package)
  entry === nothing && return none
  # the entry file of a package is <root>/src/<name>.jl
  root = dirname(dirname(abspath(String(entry))))
  version, uuid = _line_diagram_project(root)
  return (state = :installed, package = package, root = root, entry = String(entry), version = version, uuid = uuid)
end

# the line of a start and of a build without a package name
const _LINE_DIAGRAM_OFF_LINE = "line diagram: off ($(LINE_DIAGRAM_ENV) names no renderer package)"

"""
    line_diagram_build_report(plan, target) -> String

The one report line of a build: `target` is `"sysimage"` or `"app"`.
"""
function line_diagram_build_report(plan, target::AbstractString)::String
  plan.state === :off && return _LINE_DIAGRAM_OFF_LINE
  plan.state === :absent && return "line diagram: $(plan.package) not installed, the $(target) has no renderer"
  return "line diagram: $(plan.package) $(plan.version) goes into the $(target)"
end

"""
    line_diagram_meta(plan) -> Dict{String,Any}

The keys a sysimage build adds to `sysimage_meta.toml`: `line_diagram` is
`included`, `not installed` or `off`; `line_diagram_package` names the
package when there is a name; an included copy also records
`line_diagram_version` and `line_diagram_root`, which
[`line_diagram_image_problem`](@ref) compares with the installed copy.
"""
function line_diagram_meta(plan)::Dict{String,Any}
  plan.state === :off && return Dict{String,Any}("line_diagram" => "off")
  plan.state === :absent && return Dict{String,Any}("line_diagram" => "not installed", "line_diagram_package" => plan.package)
  return Dict{String,Any}("line_diagram" => "included", "line_diagram_package" => plan.package, "line_diagram_version" => plan.version, "line_diagram_root" => plan.root)
end

"""
    line_diagram_image_problem(image; plan = nothing) -> Union{Nothing,String}

A short reason when the image carries a renderer package that does not
match the current state, otherwise `nothing`. Only an image whose metadata
records `line_diagram = "included"` is judged; such an image is outdated
when `SPARLECTRA_LINE_DIAGRAM` names another package than the one it
carries (an image without a recorded name counts as another package), when
that package is no longer installed, when the installed copy has another
version or another directory, or when one of its source files is newer than
the image. No name (unset, empty, `off`) is not a reason: the start
switches the renderer of the image off (`load_line_diagram`), and the image
stays usable, so a start without the renderer (to see the info box, for
example) does not throw away an image that took minutes to build. The
module inside the image is the one every process on that image uses, so an
edited or replaced copy would never be seen: the same lesson as the `src/`
check of `sysimage_problem`.

The opposite direction (an image built without a renderer, the named
package installed now) is not a defect: the start loads it on top of the
image and its report line says that a rebuild puts it in.

`plan` defaults to `line_diagram_plan(warn = false)`; the notice about an
unusable value belongs to the load, which follows.
"""
function line_diagram_image_problem(image::AbstractString; plan = nothing)::Union{Nothing,String}
  meta_path = sysimage_meta_path(image)
  (isfile(image) && isfile(meta_path)) || return nothing
  meta = try
    TOML.parsefile(meta_path)
  catch err
    # expected failure: broken metadata; sysimage_problem reports it already
    err isa TOML.ParserError || rethrow()
    return nothing
  end
  get(meta, "line_diagram", "") == "included" || return nothing
  current = plan === nothing ? line_diagram_plan(; warn = false) : plan
  # no name: load_line_diagram switches the image's renderer off; the image
  # itself is fine
  current.state === :off && return nothing
  carried = string(get(meta, "line_diagram_package", ""))
  carried == current.package || return "the sysimage contains $(isempty(carried) ? "a renderer without a recorded name" : carried), $(LINE_DIAGRAM_ENV) names $(current.package)"
  current.state === :absent && return "the sysimage contains $(carried), which is no longer installed"
  built = string(get(meta, "line_diagram_version", ""))
  built == current.version || return "the sysimage contains $(carried) $(built), the installed one is $(current.version)"
  recorded = string(get(meta, "line_diagram_root", ""))
  _comparable_dir(recorded) == _comparable_dir(current.root) || return "the sysimage contains $(carried) from $(recorded), the installed one is in $(current.root)"
  # an edit of the developed copy: the same mtime rule as for src/
  src = joinpath(current.root, "src")
  if isdir(src)
    image_time = mtime(image)
    for (root, _, files) in walkdir(src), f in files
      endswith(f, ".jl") || continue
      mtime(joinpath(root, f)) > image_time && return "the sysimage is older than $(src)"
    end
  end
  return nothing
end

# the loaded library module, or nothing while it is not loaded
function _loaded_sparlectra()
  id = Base.PkgId(SPARLECTRA_UUID, "Sparlectra")
  return Base.root_module_exists(id) ? Base.root_module(id) : nothing
end

# Whether the library has a renderer registered now. invokelatest: the
# library was loaded after this module was defined (Julia 1.12 world age).
function _renderer_registered()::Bool
  lib = _loaded_sparlectra()
  lib === nothing && return false
  return Base.invokelatest(Base.invokelatest(getglobal, lib, :layout_renderer)) !== nothing
end

# remove the registered renderer: the variable names no package, but the
# image this process runs on carries one and its __init__ registered it
function _switch_off_renderer()
  lib = _loaded_sparlectra()
  lib === nothing && return nothing
  Base.invokelatest(Base.invokelatest(getglobal, lib, :register_layout_renderer!), nothing)
  return nothing
end

# The PkgId of the planned package: with the UUID of its project file, or by
# name alone for a copy without one.
_line_diagram_pkgid(plan) = plan.uuid === nothing ? Base.PkgId(plan.package) : Base.PkgId(plan.uuid, plan.package)

# Base.require with the PkgId runs the package's __init__, which registers
# the renderer. On a sysimage that carries the package this returns at once.
_require_line_diagram(plan) = Base.require(_line_diagram_pkgid(plan))

# The module of the planned package when it is loaded already (inside the
# sysimage), otherwise nothing. An installed copy is matched by its PkgId; a
# package that is not installed (the image brought its own copy) by name.
function _loaded_line_diagram(plan)::Union{Nothing,Module}
  if plan.state === :installed
    id = _line_diagram_pkgid(plan)
    return Base.root_module_exists(id) ? Base.root_module(id) : nothing
  end
  for m in Base.loaded_modules_array()
    String(nameof(m)) == plan.package && return m
  end
  return nothing
end

# the version of a loaded module, "unknown" without one
function _module_version(m::Module)::String
  v = Base.pkgversion(m)
  return v === nothing ? "unknown" : string(v)
end

"""
    load_line_diagram(; plan = nothing, io = stdout, ...) -> Symbol

Load the renderer package `SPARLECTRA_LINE_DIAGRAM` names when the plan says
so, so that its `__init__` registers the renderer with Sparlectra, and print
exactly one report line on `io`. Called by `start_webui.jl` after
`using SparlectraApp`, on the plain start and in the process relaunched on
the sysimage. Returns `:loaded`, `:absent`, `:off` or `:failed`.

A load error never stops the start: its text goes into the report line and
the Web UI starts without a renderer, so the Line diagram button shows its
note. A package that loads but registers no renderer is reported the same
way.

The keywords after `io` are the seams of a test: `loader(plan)` loads the
package, `registered()` tells whether a renderer is registered afterwards,
`switch_off()` removes a renderer the image registered, `preloaded` says
whether the package was loaded before this call (it is part of the image;
default: the named module is loaded, and without a name a renderer is
registered already), and `on_image` whether this process runs on a sysimage.
"""
function load_line_diagram(; plan = nothing, io::IO = stdout, loader = _require_line_diagram, registered = _renderer_registered,
                           switch_off = _switch_off_renderer, preloaded::Union{Nothing,Bool} = nothing,
                           on_image::Bool = running_on_sysimage())::Symbol
  current = plan === nothing ? line_diagram_plan(; io) : plan
  if current.state === :off
    # The managed image or one given with -J can carry a renderer built in
    # while the variable named it; its __init__ registered it already, so it
    # is switched off again. Without a name, "the image carries one" is "a
    # renderer is registered before anything was loaded here".
    carried = preloaded === nothing ? registered() : preloaded
    carried && switch_off()
    println(io, _LINE_DIAGRAM_OFF_LINE, carried ? "; the renderer of the sysimage is switched off" : "")
    return :off
  end
  name = current.package
  module_before = _loaded_line_diagram(current)
  was_loaded = preloaded === nothing ? module_before !== nothing : preloaded
  if current.state === :absent
    if was_loaded
      # again only an image given from outside: it brought its own copy
      version = module_before === nothing ? "unknown" : _module_version(module_before)
      println(io, "line diagram: ", name, " ", version, " loaded from the sysimage (not installed)")
      return :loaded
    end
    println(io, "line diagram: ", name, " not installed, the Line diagram button shows a note")
    return :absent
  end
  try
    loader(current)
  catch err
    # never a silent catch: the error text goes into the one report line,
    # blanks and line breaks of a long precompile error folded into spaces
    text = replace(first(sprint(showerror, err), 300), r"\s+" => " ")
    println(io, "line diagram: ", name, " ", current.version, " failed to load (", text, "); the Line diagram button shows a note")
    return :failed
  end
  if !registered()
    println(io, "line diagram: ", name, " ", current.version, " loaded but registered no renderer; the Line diagram button shows a note")
    return :failed
  end
  # loaded on top of a sysimage that does not contain it: works, but the
  # first drawing compiles; a rebuild puts it into the image
  note = on_image && !was_loaded ? " (not in the sysimage; --rebuild-sysimage puts it in)" : ""
  println(io, "line diagram: ", name, " ", current.version, " loaded", note)
  return :loaded
end

# The console reader of the last question that got no answer in time, with
# the stream it reads. A readline on a terminal cannot be cancelled: after a
# timeout the task stays and takes the next line typed. A second readline on
# the same stream would race with it, and the older task would take the answer
# meant for the later question. So the next question on the same stream waits
# on this task instead of starting another one.
const _PENDING_CONSOLE_READER = Ref{Union{Nothing,Tuple{IO,Task}}}(nothing)

"""
    console_answer(prompt; io = stdout, input = stdin, seconds = 30.0) -> String

Print `prompt` to `io` and return the next line from `input`, or "" when
nobody answers within `seconds`, at the end of the input or when the input
is closed while the question waits. A reader left over from an earlier
question on the same `input` that timed out is reused, so one line typed on
the console always answers the question on screen. Both console questions of
`start_webui.jl` (sysimage build, update install) go through this function.
"""
function console_answer(prompt::AbstractString; io::IO = stdout, input::IO = stdin, seconds::Real = 30.0)::String
  print(io, prompt)
  flush(io)
  pending = _PENDING_CONSOLE_READER[]
  reader = if pending !== nothing && pending[1] === input && !istaskdone(pending[2])
    pending[2]
  else
    # a finished leftover task holds a line typed after its own timeout; it
    # is dropped, it was not typed for this question
    @async try
      readline(input)
    catch err
      # expected failure: the input is closed while the question waits
      err isa EOFError || err isa Base.IOError || rethrow()
      ""
    end
  end
  _PENDING_CONSOLE_READER[] = (input, reader)
  if timedwait(() -> istaskdone(reader), Float64(seconds); pollint = 0.1) !== :ok
    println(io)
    return ""
  end
  _PENDING_CONSOLE_READER[] = nothing
  return fetch(reader)
end

"""
Ask `prompt` and return true only when the user answers yes. The build is
opt-in: Enter, a timeout and a start without a terminal all mean no. A build
takes minutes, on a machine with a virus scanner on the compile cache far
longer, and a user who did not ask for it should not wait for it;
`--rebuild-sysimage` and a plain `y` start one.
"""
function ask_build(prompt::AbstractString; seconds::Real = 30.0)::Bool
  isa(stdin, Base.TTY) || return false
  answer = console_answer(prompt; seconds)
  return lowercase(strip(answer)) in ("y", "yes", "j", "ja")
end

function build_sysimage(project_dir::AbstractString)::Bool
  exe = joinpath(Sys.BINDIR, Base.julia_exename())
  # No banner here: the build script prints its own header and then keeps ONE
  # progress line up to date. Anything printed around it would scroll that
  # line away, which is exactly what the quiet console is for.
  # The build script directly, not through `using Sparlectra; buildSysimage()`:
  # that intermediate process would load (and possibly precompile) the whole
  # package just to spawn the same script. A checkout without tools/ (an
  # installation from the registry) falls back to the package entry point.
  script = sysimage_build_script(project_dir)
  cmd = isfile(script) ? `$(exe) --startup-file=no --project=$(project_dir) $(script)` :
        `$(exe) --startup-file=no --project=$(project_dir) -e "using SparlectraApp; buildSysimage()"`
  try
    run(cmd)
    return true
  catch err
    @warn "The sysimage build failed; starting without it" exception = err
    return false
  end
end

"""
    relaunch_with_sysimage(image, script, project_dir, args)

Start `script` again in a new process that boots from `image`, then exit
with that process's result.

Threads need care. They are fixed at process start, so the child has to be
told. JULIA_NUM_THREADS is inherited and may say `auto` or carry an
interactive pool (`auto,1`), which `Threads.nthreads()` cannot express: it
only counts the default pool. So the variable wins where it exists, and
only a caller who passed `-t` on the command line gets an explicit
`--threads`.
"""
function relaunch_with_sysimage(image::AbstractString, script::AbstractString, project_dir::AbstractString, args::Vector{String})
  exe = joinpath(Sys.BINDIR, Base.julia_exename())
  ENV["SPARLECTRA_SYSIMAGE_CHECKED"] = "1"
  thread_flag = String[]
  haskey(ENV, "JULIA_NUM_THREADS") || push!(thread_flag, "--threads=$(Threads.nthreads())")
  # NO startup file in the child, unless the caller insists. The child is the
  # process that RUNS on the image, and a personal startup.jl usually loads
  # Revise: measured, loading Revise invalidates 1530 precompiled method
  # instances of this image, which then have to be inferred again on first
  # use. Building an image and then throwing a third of it away on startup is
  # the "still slow with the sysimage" report.
  startup = get(ENV, "SPARLECTRA_STARTUP_FILE", "no")
  cmd = `$(exe) -J$(image) --startup-file=$(startup) --project=$(project_dir) $(thread_flag) $(script) $(args)`
  println("Sysimage: ", image)
  # Ctrl+C reaches the whole process group, so it hits this process too. A
  # script run would end on it with the signal and a native backtrace, and
  # the shell prompt would come back before the child has printed its own
  # "Sparlectra Web UI stopped by Ctrl+C." So SIGINT becomes an exception
  # here, and this process keeps waiting until the child has stopped; the
  # child ends at the latest on a second Ctrl+C. ignorestatus keeps a
  # non-zero child exit from raising here as well - it is forwarded instead.
  Base.exit_on_sigint(false)
  # run(...; wait = false) points the streams at devnull unless they are given
  child = run(pipeline(ignorestatus(cmd); stdin = stdin, stdout = stdout, stderr = stderr); wait = false)
  while true
    try
      wait(child)
      break
    catch err
      err isa InterruptException || rethrow()
    end
  end
  exit(child.exitcode)
end

"""
    unresolved_dependencies(project_dir) -> Vector{String}

Direct dependencies of `Project.toml` that `Manifest.toml` does not know, or
whose manifest version lies below the lower bound of the `[compat]` entry
(reported as `"<name> <manifest version> < <bound>"`), or
`["<no Manifest.toml>"]` when there is no manifest at all. Empty means the
environment can be loaded.

The compat case matters because Julia does not check a Manifest against
the compat: a checkout whose manifest predates a dependency bump loads the
old version without a message, and an old solver version can compute wrong
numbers. Only the plain caret form of a compat entry (`"0.9.15"`,
`"^0.9.15"`, `"~0.9.15"`, `"=0.9.15"`, first entry of a comma list) is read;
ranges and inequalities need Pkg and are left to the resolve.

Two TOML reads, no package load, a few milliseconds. That cheapness is the
point: it runs BEFORE the sysimage question, and the order matters. Answering
"no" to that question and then walking into an unloadable environment is what
happened on a Windows 11 checkout; answering "yes" would have been
worse, because the build works in the SEPARATE @sparlectra-sysimage-build
environment and would have spent eleven minutes before the checkout's own
manifest turned out to be the problem.
"""
function unresolved_dependencies(project_dir::AbstractString)::Vector{String}
  project = joinpath(project_dir, "Project.toml")
  manifest = joinpath(project_dir, "Manifest.toml")
  isfile(project) || return String[]
  isfile(manifest) || return ["<no Manifest.toml>"]
  deps, known, compat, entries = try
    pt = TOML.parsefile(project)
    d = get(pt, "deps", Dict{String,Any}())
    m = TOML.parsefile(manifest)
    # manifest_format 2.0 nests everything under [deps]; 1.0 puts the packages
    # at the top level next to the metadata keys
    e = haskey(m, "deps") ? m["deps"] : Dict{String,Any}(k => v for (k, v) in m if !(k in ("julia_version", "manifest_format", "project_hash", "manifest_version")))
    (keys(d), keys(e), get(pt, "compat", Dict{String,Any}()), e)
  catch err
    # expected failure: a truncated or hand-edited TOML. Saying "unresolved"
    # here is right - the environment cannot be trusted either way - and the
    # repair below reports what Pkg makes of it.
    println("Could not read the package environment (", first(sprint(showerror, err), 120), "); trying to repair it.")
    return ["<unreadable Project.toml or Manifest.toml>"]
  end
  missing = [String(d) for d in deps if !(d in known)]
  # a known dependency whose manifest version is below the compat bound
  for d in deps
    d in known || continue
    bound = compat_lower_bound(get(compat, d, ""))
    bound === nothing && continue
    entry = entries[d]
    # manifest 2.0 lists one dict per package name; stdlibs carry no version
    versions = [get(x, "version", "") for x in (entry isa AbstractVector ? entry : [entry]) if x isa AbstractDict]
    for v in versions
      isempty(v) && continue
      parsed = tryparse(VersionNumber, String(v))
      parsed === nothing && continue
      parsed < bound && push!(missing, string(d, " ", parsed, " < ", bound))
    end
  end
  return sort!(missing)
end

"""
    compat_lower_bound(spec) -> Union{Nothing,VersionNumber}

The lower bound of a `[compat]` entry in its plain caret form (`"0.9.15"`,
`"^0.9.15"`, `"~0.9.15"`, `"=0.9.15"`; a comma list contributes its first
entry). Missing components count as zero. Anything else (ranges, `>=`,
hyphens) returns `nothing`: Pkg's parser is the authority for those and it
is not loaded here on purpose.
"""
function compat_lower_bound(spec::AbstractString)::Union{Nothing,VersionNumber}
  first_entry = strip(first(split(spec, ','; limit = 2)))
  isempty(first_entry) && return nothing
  first_entry = lstrip(first_entry, ('^', '~', '='))
  occursin(r"^\d+(\.\d+){0,2}$", first_entry) || return nothing
  return VersionNumber(first_entry)
end

"""
Bring the environment into a loadable state, printing only when something is
actually wrong. `resolve` before `instantiate`, in that order: instantiate
installs what the manifest lists and cannot add a package the manifest never
mentioned.

`update` names packages whose manifest version lies below the compat bound
(the `"<name> <version> < <bound>"` entries of `unresolved_dependencies`).
They are updated FIRST: `resolve` treats every manifest version as an
explicit requirement and fails with "Unsatisfiable requirements" on such a
manifest instead of lifting the version; `Pkg.update` of the named packages
lifts it.
"""
function repair_environment(project_dir::AbstractString, reason::AbstractString; update::Vector{String} = String[], label::AbstractString = "package")
  println(reason)
  println("Resolving and compiling the ", label, " environment; this happens once after a checkout or a dependency change and takes a while.")
  @eval using Pkg
  pkgm = Base.invokelatest(getfield, @__MODULE__, :Pkg)
  started = time()
  try
    # the environment to repair is the one named, not whichever project the
    # process was started with
    Base.invokelatest(pkgm.activate, project_dir; io = devnull)
    isempty(update) || Base.invokelatest(pkgm.update, update)
    Base.invokelatest(pkgm.resolve)
    # instantiate installs and precompiles what the manifest lists
    Base.invokelatest(pkgm.instantiate)
    println("The ", label, " environment is ready after ", round(Int, time() - started), " s.")
  catch err
    println()
    println("Could not prepare the dependencies of this checkout.")
    println("Run this once in the checkout directory and start again:")
    if isempty(update)
      println("    julia --project=$(project_dir) -e \"using Pkg; Pkg.resolve(); Pkg.instantiate()\"")
    else
      println("    julia --project=$(project_dir) -e \"using Pkg; Pkg.update([" * join(("\\\"" * u * "\\\"" for u in update), ", ") * "]); Pkg.instantiate()\"")
    end
    println()
    println("If that fails too, delete Manifest.toml and repeat. It is not tracked,")
    println("and a manifest left over from an older Sparlectra is the usual reason.")
    println()
    rethrow(err)
  end
  return nothing
end

"""
    prepare_environments(app_dir) -> (application = Bool,)

Bring the environment of the application package into a loadable state and
say what was done. The library and the format adapters come with it (from
the registry, or by path from a Sparlectra checkout, see `tools/dev_env.jl`).
The flag is true when the environment was resolved and compiled here. A
second start finds it up to date and does nothing beyond the two TOML reads.
"""
function prepare_environments(app_dir::AbstractString)
  missing_deps = unresolved_dependencies(app_dir)
  if isempty(missing_deps)
    println("Environment up to date: application.")
    return (application = false,)
  end
  println("First start: setting up the application environment (", app_dir, "): ", join(missing_deps, ", "), ".")
  repair_environment(app_dir, "This checkout has no ready application environment yet."; update = outdated_dependencies(missing_deps), label = "application")
  return (application = true,)
end

"""
    outdated_dependencies(unresolved) -> Vector{String}

The package names among the entries of `unresolved_dependencies` that report
a manifest version below the compat bound; the argument for `update` of
`repair_environment`.
"""
function outdated_dependencies(unresolved::AbstractVector{<:AbstractString})::Vector{String}
  return [String(first(split(d, ' '))) for d in unresolved if occursin(" < ", d)]
end

# The verdict of the launcher on an image of this checkout: the checks shared
# with the Web UI's Sysimage page first (sysimage_problem, kept identical to
# SparlectraApp.webui_sysimage_problem), then the line diagram record,
# which only the launcher judges. Kept apart so the parity of the first two
# stays exact.
function _image_verdict(image::AbstractString, project_dir::AbstractString, line_diagram)::Union{Nothing,String}
  problem = sysimage_problem(image, project_dir)
  problem === nothing || return problem
  return line_diagram_image_problem(image; plan = line_diagram)
end

# `image`, `ask`, `relaunch`, `current_image` and `line_diagram` are the
# seams a test uses: a fixture image, a fixed answer, a recorded relaunch
# instead of a new process, the image this process runs on, and a
# line_diagram_plan instead of the lookup through the load path.
"""
    handle_sysimage(args, script, project_dir)

The whole decision, shared by every platform: skip when asked to
(`SPARLECTRA_NO_SYSIMAGE=1`, `--no-sysimage`) or when this process already
booted from the image; relaunch through a usable image; otherwise offer the
build and relaunch through the fresh one. `--rebuild-sysimage` builds even
when the current image is fine. An image whose metadata names another
project directory (`foreign_sysimage_owner`) is neither used nor removed;
the build question says that a build replaces it. An image that carries a
renderer package the current state does not match
([`line_diagram_image_problem`](@ref)) counts as outdated. Returns `nothing`
when the caller should just continue in this process.
"""
function handle_sysimage(args::Vector{String}, script::AbstractString, project_dir::AbstractString;
                         image::AbstractString = sysimage_path(), ask = ask_build, relaunch = relaunch_with_sysimage,
                         current_image::AbstractString = unsafe_string(Base.JLOptions().image_file), line_diagram = nothing)
  get(ENV, "SPARLECTRA_NO_SYSIMAGE", "0") == "1" && return nothing
  NO_IMAGE_FLAG in args && return nothing
  # set by relaunch_with_sysimage: this process IS the relaunched one
  get(ENV, "SPARLECTRA_SYSIMAGE_CHECKED", "0") == "1" && return nothing

  # an image given from outside (-J) is neither judged nor touched
  external = external_sysimage(image; current = current_image)
  if external !== nothing
    println("Running on a sysimage given from outside (", external, "): it is not checked, not rebuilt and not removed.")
    return nothing
  end

  rebuild = REBUILD_FLAG in args
  passthrough = filter(a -> a != REBUILD_FLAG && a != NO_IMAGE_FLAG, args)
  # the image of another checkout is not judged against this one: it is not
  # used, and not stale either, so it is never removed from here
  owner = foreign_sysimage_owner(image, project_dir)
  problem = owner === nothing ? _image_verdict(image, project_dir, line_diagram) : "belongs to $(owner)"

  if !rebuild && problem === nothing
    relaunch(image, script, project_dir, passthrough)
    return nothing
  end

  # an image that exists but cannot be used (Manifest or a source tree
  # changed, other Julia, unreadable metadata, metadata missing) is stale;
  # the Web UI never starts on it, and unless a new one replaces it now, it
  # goes
  stale = owner === nothing && problem !== nothing && (isfile(image) || isfile(sysimage_meta_path(image)))

  if rebuild
    println("Rebuilding the sysimage on request ($(REBUILD_FLAG)).")
    owner === nothing || println("This replaces the sysimage of ", owner, ".")
  else
    if owner === nothing
      println("Sysimage: ", problem, ".")
    else
      println("Sysimage: the sysimage belongs to ", owner, "; it is kept and the start goes on without it.")
    end
    println("Building one takes a few minutes. Afterwards the Web UI starts in seconds")
    println("and no page has to compile on first use.")
    question = owner === nothing ? "Build the sysimage now? [y/N] " : "Build a sysimage for this checkout now? It replaces the sysimage of $(owner). [y/N] "
    if !ask(question)
      if stale && remove_stale_sysimage(image) === :removed
        println("Sysimage is out of date and was removed. Start with $(basename(script)) $(REBUILD_FLAG) to build a new one.")
      end
      println("Starting without a sysimage: Julia compiles every code path on first")
      println("use, so the first click on each page takes noticeably longer.")
      println("You can build one later with:  $(basename(script)) $(REBUILD_FLAG)")
      return nothing
    end
  end

  # the build writes to a staging file and replaces the image only when it
  # succeeded; a failed build leaves the old image, which is stale and goes
  if build_sysimage(project_dir)
    owner = foreign_sysimage_owner(image, project_dir)
    problem = owner === nothing ? _image_verdict(image, project_dir, line_diagram) : "belongs to $(owner)"
    if problem === nothing
      relaunch(image, script, project_dir, passthrough)
      return nothing
    end
    println("The build produced no usable image ($(problem)); starting without it.")
  end
  if stale && remove_stale_sysimage(image) === :removed
    println("The outdated sysimage was removed; start with $(basename(script)) $(REBUILD_FLAG) to build a new one.")
  end
  return nothing
end

"""
    running_on_sysimage(; current = <image of this process>) -> Bool

Whether this process runs on a sysimage of its own (the managed Web UI
image or one given with `-J`) rather than the stock Julia image `sys.*`.
On such an image the Web UI pages are compiled already.
"""
running_on_sysimage(; current::AbstractString = unsafe_string(Base.JLOptions().image_file))::Bool = !isempty(current) && !startswith(basename(current), "sys.")

"""
    warm_webui_page(render; io = stdout, window = true) -> Bool

Run `render()` once and report it on `io`: `Preparing the first page`,
then `ready in N s`. `render` produces the Web UI start page the way the
server does for a request (the launcher passes the server's own routing
call), so the window that opens next shows a usable page at once. The
package image of the application carries the start page compiled, so this
takes a few seconds; the long compile after an installation or update
happens earlier, when the packages load. Returns what `render` returns
(`true` for a usable page). An error from `render` is printed with its
message and `false` returned; the window opens anyway and shows the same
error on its own request.

`render` runs on the calling task, which yields as usual: a render that
logs a warning or touches the event loop needs that, a busy wait on the
calling thread deadlocked exactly there. `window = false` (remote mode, no
window opens here) drops the words about the window from the messages.
"""
function warm_webui_page(render; io::IO = stdout, window::Bool = true)::Bool
  print(io, "Preparing the first page ... ")
  flush(io)
  started = time()
  anyway = window ? "; opening the window anyway." : "."
  outcome = try
    render()
  catch err
    # the page itself failed to render: the window shows the same error on
    # its own request, so the start goes on and the console names the reason
    println(io, "not prepared (", sprint(showerror, err), ")", anyway)
    return false
  end
  ok = outcome === true
  println(io, ok ? "ready in $(round(Int, time() - started)) s." : "not ready$(anyway)")
  return ok
end

end # module
