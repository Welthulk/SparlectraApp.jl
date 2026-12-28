# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: src/webui/workshops.jl
# purpose: the Workshops page: the workshop notebooks in Jupyter, started
#          from the Web UI. The page sets the workshop folder up with the
#          installer of SparlectraWorkshops.jl, lists its notebooks, starts
#          Jupyter for the folder as a process of its own and opens a
#          notebook in a new tab. The work is done by
#          tools/workshop_jupyter.jl in a child process. On a remote server
#          the page only names the install command, since the notebooks run
#          on the machine of the user.

const WEBUI_WORKSHOPS_INSTALLER_URL = "https://raw.githubusercontent.com/Welthulk/SparlectraWorkshops.jl/main/tools/install_workshops.jl"
const WEBUI_WORKSHOPS_ONE_LINE_SH = WEBUI_UPDATE_ONE_LINE_SH * " -s -- --workshops"
const WEBUI_WORKSHOPS_ONE_LINE_WINDOWS = WEBUI_UPDATE_ONE_LINE_WINDOWS * " --workshops"
# a setup whose last sign of life is older than this is gone (the child
# writes one every five seconds); the first one needs a started Julia
const _WEBUI_WORKSHOPS_STALE_SECONDS = 60.0
const _WEBUI_WORKSHOPS_STARTING_SECONDS = 180.0
# how long Jupyter may take to answer on its port
const _WEBUI_WORKSHOPS_JUPYTER_SECONDS = 180.0

# The Jupyter of this Web UI process, one at a time.
mutable struct _WebUIJupyter
  lock::ReentrantLock
  process::Union{Nothing,Base.Process}
  state::Symbol  # :stopped, :starting, :running, :failed
  folder::String
  port::Int
  token::String
end
const _WEBUI_JUPYTER = _WebUIJupyter(ReentrantLock(), nothing, :stopped, "", 0, "")

"""
    webui_workshops_dir() -> String

The workshop folder: `~/sparlectra-workshops`, the default of the workshop
installer, or the folder `SPARLECTRA_WORKSHOPS_DIR` names.
"""
function webui_workshops_dir()::String
  dir = strip(get(ENV, "SPARLECTRA_WORKSHOPS_DIR", ""))
  return isempty(dir) ? joinpath(homedir(), "sparlectra-workshops") : abspath(expanduser(String(dir)))
end

_webui_workshops_state_path(output_root::AbstractString, name::AbstractString)::String = joinpath(dirname(abspath(output_root)), "workshops", name)

# The installer and its options: the released one from GitHub, or the one of
# the checkout `SPARLECTRA_WORKSHOPS_PATH` names, then with the library of
# this session, so a workshop can be tried before it is released.
function _webui_workshops_source()
  checkout = strip(get(ENV, "SPARLECTRA_WORKSHOPS_PATH", ""))
  isempty(checkout) && return (installer = WEBUI_WORKSHOPS_INSTALLER_URL, options = String[])
  checkout = abspath(expanduser(String(checkout)))
  return (installer = joinpath(checkout, "tools", "install_workshops.jl"), options = ["--path", normpath(pkgdir(Sparlectra)), "--workshops-path", checkout])
end

# A child Julia without the project, load path and system image of this one.
# Tests put a function of the same shape into `_WEBUI_WORKSHOPS_CHILD`.
function _webui_workshops_julia(arguments::Cmd; project::AbstractString = "", extra...)::Cmd
  exe = joinpath(Sys.BINDIR, Base.julia_exename())
  script = joinpath(SPARLECTRA_APP_ROOT, "tools", "workshop_jupyter.jl")
  cmd = isempty(project) ? `$exe --startup-file=no $script $arguments` : `$exe --startup-file=no --project=$project $script $arguments`
  return addenv(cmd, "JULIA_LOAD_PATH" => nothing, "JULIA_PROJECT" => nothing, (String(k) => v for (k, v) in extra)...)
end
const _WEBUI_WORKSHOPS_CHILD = Ref{Any}(_webui_workshops_julia)

"""
    webui_workshop_notebooks(dir) -> Vector{NamedTuple}

The workshop notebooks in `dir` as `(file, title)`, the tour first. The title
is the first heading of the notebook.
"""
function webui_workshop_notebooks(dir::AbstractString)
  list = NamedTuple{(:file, :title),Tuple{String,String}}[]
  isdir(dir) || return list
  for file in readdir(dir)
    startswith(file, "workshop_") && endswith(file, ".ipynb") || continue
    heading = match(r"\"# ([^\"\\]+)", read(joinpath(dir, file), String))
    push!(list, (file = file, title = heading === nothing ? file : String(strip(heading.captures[1]))))
  end
  return sort!(list; by = n -> (n.file != "workshop_tour.ipynb", !startswith(n.file, "workshop_tour"), n.file))
end

# A TOML file another process may be writing or moving into place: a second
# try after a moment, then `nothing`. On Windows the open itself fails then.
function _webui_workshops_read_toml(path::AbstractString)::Union{Nothing,Dict{String,Any}}
  for attempt in 1:3
    isfile(path) || return nothing
    try
      return TOML.parsefile(path)
    catch err
      _webui_unexpected_failure(err, (TOML.ParserError, _WEBUI_READ_FAILURES...), "reading $(basename(path)) of the workshops")
      attempt == 3 || sleep(0.05)
    end
  end
  return nothing
end

# "Sparlectra 2.2.0, SparlectraWorkshops 2.2.0" from the manifest of the folder
function _webui_workshops_versions(dir::AbstractString)::String
  # Pkg rewrites the file while the setup runs
  manifest = _webui_workshops_read_toml(joinpath(dir, "Manifest.toml"))
  manifest === nothing && return ""
  deps = get(manifest, "deps", Dict{String,Any}())
  parts = [string(name, " ", get(first(deps[name]), "version", "")) for name in ("Sparlectra", "SparlectraWorkshops") if haskey(deps, name)]
  return join(parts, ", ")
end

# A child that outlives a Ctrl+C in the terminal of the Web UI and opens no
# console window on Windows.
_webui_workshops_own_process(cmd::Cmd)::Cmd = Cmd(cmd; detach = true, windows_hide = true)

_webui_workshops_progress(output_root::AbstractString)::Union{Nothing,Dict{String,Any}} = _webui_workshops_read_toml(_webui_workshops_state_path(output_root, "setup.toml"))

function _webui_workshops_setup_active(progress)::Bool
  progress === nothing && return false
  state = get(progress, "state", "")
  state in ("starting", "running") || return false
  return time() - get(progress, "updated_at", 0.0) < (state == "starting" ? _WEBUI_WORKSHOPS_STARTING_SECONDS : _WEBUI_WORKSHOPS_STALE_SECONDS)
end

"""
    start_webui_workshops_setup!(; output_root, operation_log, dir) -> NamedTuple

Set the workshop folder up, or update it, in a detached process:
`(started, message)`. It outlives a stopped Web UI, since an installation of
Jupyter that is cut off cannot be continued. Log and progress are
`workshops/setup.log` and `workshops/setup.toml` beside the output root.
"""
function start_webui_workshops_setup!(; output_root::AbstractString, operation_log::AbstractString, dir::AbstractString = webui_workshops_dir())
  _webui_workshops_setup_active(_webui_workshops_progress(output_root)) && return (started = false, message = "The setup is running already.")
  _webui_jupyter_state() in (:starting, :running) && return (started = false, message = "Stop Jupyter first: the update replaces the packages its notebooks have loaded.")
  progress = _webui_workshops_state_path(output_root, "setup.toml")
  log = _webui_workshops_state_path(output_root, "setup.log")
  source = _webui_workshops_source()
  cmd = _WEBUI_WORKSHOPS_CHILD[](`setup $progress $(source.installer) $dir $(source.options)`)
  try
    mkpath(dirname(progress))
    open(io -> TOML.print(io, Dict{String,Any}("state" => "starting", "step" => 0, "steps" => 3, "phase" => "starting", "message" => "", "elapsed_seconds" => 0.0, "updated_at" => time())), progress, "w")
    open(log, "w") do io
      run(pipeline(_webui_workshops_own_process(cmd); stdin = devnull, stdout = io, stderr = io); wait = false)
    end
  catch err
    _webui_unexpected_failure(err, _WEBUI_FILE_FAILURES, "starting the workshop setup")
    rm(progress; force = true)
    record_webui_operation!(operation_log, "workshops_setup_failed"; route = "/webui/workshops/setup", method = "POST", user_action = true, status = "failed", message = sprint(showerror, err))
    return (started = false, message = "The setup could not be started: $(sprint(showerror, err))")
  end
  record_webui_operation!(operation_log, "workshops_setup_started"; route = "/webui/workshops/setup", method = "POST", user_action = true, status = "started", folder = dir, installer = source.installer)
  return (started = true, message = "")
end

_webui_jupyter_state()::Symbol = lock(() -> _WEBUI_JUPYTER.state, _WEBUI_JUPYTER.lock)

# The address of a notebook in the running Jupyter. The token opens the
# session; only this machine can reach the port. The page gives the token to
# everyone who can open the Web UI, so on a machine with several users each of
# them can run code as the one who started it (see the Workshops page docs).
_webui_jupyter_url(file::AbstractString)::String = lock(() -> "http://127.0.0.1:$(_WEBUI_JUPYTER.port)/notebooks/$(_webui_urlencode(file))?token=$(_WEBUI_JUPYTER.token)", _WEBUI_JUPYTER.lock)

function _webui_port_answers(port::Integer)::Bool
  try
    close(connect(Sockets.localhost, port))
    return true
  catch err
    # nobody listens yet
    err isa Base.IOError || rethrow()
    return false
  end
end

"""
    start_webui_jupyter!(; output_root, operation_log, dir)

Start Jupyter for the workshop folder on a free port of this machine, with a
fresh access token. Returns at once; the state goes from `:starting` to
`:running` when the port answers, or to `:failed`. The child reads its
standard input and stops Jupyter when it closes.
"""
function start_webui_jupyter!(; output_root::AbstractString, operation_log::AbstractString, dir::AbstractString = webui_workshops_dir())
  j = _WEBUI_JUPYTER
  lock(j.lock) do
    j.state in (:starting, :running) && return nothing
    probe = listen(Sockets.localhost, 0)
    port = Int(getsockname(probe)[2])
    close(probe)
    token = bytes2hex(rand(Random.RandomDevice(), UInt8, 24))
    cmd = _WEBUI_WORKSHOPS_CHILD[](`serve $dir $port`; project = dir, JUPYTER_TOKEN = token)
    log = _webui_workshops_state_path(output_root, "jupyter.log")
    mkpath(dirname(log))
    process = open(log, "w") do io
      open(pipeline(_webui_workshops_own_process(cmd); stdout = io, stderr = io), "w")
    end
    j.process, j.state, j.folder, j.port, j.token = process, :starting, String(dir), port, token
    record_webui_operation!(operation_log, "jupyter_started"; route = "/webui/workshops/open", method = "POST", user_action = true, status = "started", folder = dir, port = port)
    @async _webui_watch_jupyter(process, port, operation_log)
  end
  return nothing
end

function _webui_watch_jupyter(process::Base.Process, port::Int, operation_log::AbstractString)
  j = _WEBUI_JUPYTER
  set_state(state) = lock(() -> j.process === process && (j.state = state), j.lock)
  answered = timedwait(() -> !process_running(process) || _webui_port_answers(port), _WEBUI_WORKSHOPS_JUPYTER_SECONDS; pollint = 0.25) === :ok && process_running(process)
  if answered
    set_state(:running)
  else
    close(process.in)
  end
  wait(process)
  stopped = answered || _webui_jupyter_state() === :stopped
  set_state(stopped ? :stopped : :failed)
  record_webui_operation!(operation_log, "jupyter_stopped"; route = "/webui/workshops", method = "STOP", user_action = false, status = stopped ? "stopped" : "failed", exit_code = process.exitcode)
  return nothing
end

"""
    stop_webui_jupyter!()

Ask the child to stop Jupyter (its standard input closes). Called by the
button of the page and at the end of the Web UI.
"""
function stop_webui_jupyter!()
  j = _WEBUI_JUPYTER
  lock(j.lock) do
    j.process === nothing && return nothing
    close(j.process.in)
    j.state = :stopped
    j.process = nothing
  end
  return nothing
end

_webui_workshops_remote()::Bool = (c = _WEBUI_REQUEST_CONNECTION[]; c !== nothing && c.mode !== :local)

_webui_workshops_form(action::AbstractString, label::AbstractString; notebook::AbstractString = "", new_tab::Bool = false)::String = string(
  "<form method=\"post\" action=\"/webui/workshops/", action, "\"", new_tab ? " target=\"_blank\"" : "", ">",
  "<input type=\"hidden\" name=\"token\" value=\"", _webui_escape(_webui_update_token()), "\">",
  isempty(notebook) ? "" : "<input type=\"hidden\" name=\"notebook\" value=\"$(_webui_escape(notebook))\">",
  "<button type=\"submit\">", label, "</button></form>",
)

function _webui_workshops_log_html(path::AbstractString)::String
  tail = _webui_sysimage_log_tail(path)
  return isempty(tail) ? "" : "<pre class=\"sysimage-log-tail\">$(_webui_escape(join(tail, "\n")))</pre>"
end

"""
    render_webui_workshops(; output_root, message, dir) -> String

The Workshops page. It refreshes itself while a setup runs.
"""
function render_webui_workshops(; output_root::AbstractString, message::AbstractString = "", dir::AbstractString = webui_workshops_dir())::String
  intro = "<p>The workshops are Jupyter notebooks that lead through Sparlectra step by step. You run and change the code yourself.</p>"
  if _webui_workshops_remote()
    return _webui_layout("Workshops", string(
      "<section class=\"panel\"><h2>Workshops</h2>", intro,
      "<p>This Web UI runs on another machine, the notebooks run on yours. Set them up there; Julia is installed when it is missing.</p>",
      "<p>Linux and macOS:</p><pre class=\"sysimage-command\">", _webui_escape(WEBUI_WORKSHOPS_ONE_LINE_SH), "</pre>",
      "<p>Windows (PowerShell):</p><pre class=\"sysimage-command\">", _webui_escape(WEBUI_WORKSHOPS_ONE_LINE_WINDOWS), "</pre></section>",
    ); show_back = true)
  end
  progress = _webui_workshops_progress(output_root)
  active = _webui_workshops_setup_active(progress)
  setup_log = _webui_workshops_state_path(output_root, "setup.log")
  notebooks = webui_workshop_notebooks(dir)
  jupyter = _webui_jupyter_state()
  parts = String[]
  isempty(message) || push!(parts, "<div class=\"alert alert-info\" role=\"status\">$(_webui_escape(message))</div>")
  if active
    step, steps = get(progress, "step", 0), get(progress, "steps", 3)
    elapsed = floor(Int, get(progress, "elapsed_seconds", 0.0))
    push!(parts, string(
      "<section class=\"panel sysimage-progress\"><h2>Setup running</h2>",
      "<p class=\"sysimage-phase\"><strong>[", step, "/", steps, "]</strong> ", _webui_escape(get(progress, "phase", "")), " <span class=\"sysimage-clock\">", lpad(elapsed ÷ 60, 2, '0'), ":", lpad(elapsed % 60, 2, '0'), "</span></p>",
      "<progress max=\"", steps, "\" value=\"", step, "\"></progress>", _webui_workshops_log_html(setup_log),
      "<p class=\"field-help\">The setup runs in its own process and goes on when you leave this page.</p></section>",
    ))
    return _webui_layout("Workshops", join(parts); show_back = true, refresh_url = "/webui/workshops?autorefresh=1")
  end
  state = progress === nothing ? "" : get(progress, "state", "")
  if state in ("failed", "starting", "running")
    reason = state == "failed" ? get(progress, "message", "") : "it ended without a result"
    push!(parts, string("<div class=\"alert alert-error\" role=\"alert\"><span>The last setup failed: ", _webui_escape(reason), "</span></div>", _webui_workshops_log_html(setup_log)))
  end
  if isempty(notebooks)
    push!(parts, string(
      "<section class=\"panel\"><h2>Workshops</h2>", intro,
      "<p>They are not set up yet. The setup creates the folder <code>", _webui_escape(dir), "</code>, installs Sparlectra and the notebooks into it, and Jupyter ", Sys.islinux() ? "when none is found" : "into Julia's own Conda", ". That takes about 1 GB and a few minutes.</p>",
      _webui_workshops_form("setup", "Set up the workshops"), "</section>",
    ))
    return _webui_layout("Workshops", join(parts); show_back = true)
  end
  rows = join(string("<tr><td>", _webui_escape(n.title), "</td><td><code>", _webui_escape(n.file), "</code></td><td>", _webui_workshops_form("open", "Open"; notebook = n.file, new_tab = true), "</td></tr>") for n in notebooks)
  push!(parts, string("<section class=\"panel\"><h2>Workshops</h2>", intro, "<table class=\"details workshop-list\"><thead><tr><th>workshop</th><th>notebook</th><th></th></tr></thead><tbody>", rows, "</tbody></table>",
    "<p class=\"field-help\">A notebook opens in a new tab. The first one starts Jupyter, which takes a few seconds. Jupyter ends with the Web UI; save your notebooks before.</p></section>"))
  jupyter_html = if jupyter === :running || jupyter === :starting
    string("<p>Jupyter ", jupyter === :running ? "runs" : "is starting", " on this machine, port ", _WEBUI_JUPYTER.port, ".</p>", _webui_workshops_form("stop", "Stop Jupyter"))
  elseif jupyter === :failed
    string("<div class=\"alert alert-error\" role=\"alert\"><span>Jupyter did not start.</span></div>", _webui_workshops_log_html(_webui_workshops_state_path(output_root, "jupyter.log")), "<p>If Jupyter is missing, update the workshops below; that installs it.</p>")
  else
    "<p>Jupyter is not running.</p>"
  end
  push!(parts, "<section class=\"panel\"><h2>Jupyter</h2>$(jupyter_html)</section>")
  versions = _webui_workshops_versions(dir)
  push!(parts, string(
    "<section class=\"panel\"><h2>Workshop folder</h2><p><code>", _webui_escape(dir), "</code>", isempty(versions) ? "" : " ($(_webui_escape(versions)))", "</p>",
    _webui_workshops_form("setup", "Update the workshops"),
    "<p class=\"field-help\">", isempty(_webui_workshops_source().options) ? "Installs the newest release." : "Takes the workshops from the checkout in <code>SPARLECTRA_WORKSHOPS_PATH</code>.", " A notebook you changed is kept beside the new one as <code>.bak</code>.</p></section>",
  ))
  return _webui_layout("Workshops", join(parts); show_back = true)
end

# The new tab while Jupyter starts: it asks again until the notebook is there.
function _render_webui_workshop_waiting(notebook::AbstractString)::String
  target = "/webui/workshops/open?notebook=$(_webui_urlencode(notebook))"
  return _webui_layout("Workshops", string(
    "<section class=\"panel\"><h2>Jupyter is starting</h2><p>", _webui_escape(notebook), " opens here in a few seconds.</p>",
    "<p><a href=\"", _webui_escape(target), "\">Try again</a></p></section>",
    "<script>setTimeout(function () { window.location.replace('", target, "'); }, 1000);</script>",
  ))
end

# Stop Web UI while Jupyter runs: asks once and sends the window geometry of
# the first click along.
function _render_webui_stop_with_jupyter(form::AbstractDict)::String
  hidden = join("<input type=\"hidden\" name=\"$(name)\" value=\"$(_webui_escape(String(get(form, name, ""))))\">" for name in ("window_width", "window_height", "window_x", "window_y", "window_hidden"))
  return _webui_layout("Stop Web UI", string(
    "<section class=\"panel\"><h2>Jupyter is running</h2><p>It ends with the Web UI. Save your notebooks first.</p>",
    "<form method=\"post\" action=\"/webui/shutdown\">", hidden, "<input type=\"hidden\" name=\"jupyter_ends\" value=\"yes\"><button type=\"submit\">Stop the Web UI and Jupyter</button></form>",
    "<p><a href=\"/webui/workshops\">Back to the workshops</a></p></section>",
  ))
end

handle_webui_workshops(; output_root::AbstractString, message::AbstractString = "")::SparlectraWebUIResponse = _webui_html(render_webui_workshops(; output_root, message))

"""
    handle_webui_workshops_action(action, form; output_root, operation_log) -> SparlectraWebUIResponse

The buttons of the Workshops page: `setup`, `open` and `stop`. Refused on a
remote server and without the form token.
"""
function handle_webui_workshops_action(action::AbstractString, form::AbstractDict; output_root::AbstractString, operation_log::AbstractString)::SparlectraWebUIResponse
  refuse(status, text) = _webui_html(render_webui_error(status, text); status)
  _webui_workshops_remote() && return refuse(403, "The workshops run on your own machine, not on this server.")
  String(get(form, "token", "")) == _webui_update_token() || return refuse(403, "The form is out of date. Open the Workshops page again.")
  back(text = "") = _webui_redirect(isempty(text) ? "/webui/workshops" : "/webui/workshops?message=$(_webui_urlencode(text))")
  if action == "setup"
    return back(start_webui_workshops_setup!(; output_root, operation_log).message)
  elseif action == "stop"
    stop_webui_jupyter!()
    return back()
  end
  notebook = String(get(form, "notebook", ""))
  any(n.file == notebook for n in webui_workshop_notebooks(webui_workshops_dir())) || return refuse(404, "There is no such workshop in the folder.")
  _webui_workshops_setup_active(_webui_workshops_progress(output_root)) && return back("The setup is still running.")
  start_webui_jupyter!(; output_root, operation_log)
  return handle_webui_workshops_open(notebook)
end

# Where the waiting tab asks; it changes nothing.
function handle_webui_workshops_open(notebook::AbstractString)::SparlectraWebUIResponse
  _webui_workshops_remote() && return _webui_redirect("/webui/workshops")
  any(n.file == notebook for n in webui_workshop_notebooks(webui_workshops_dir())) || return _webui_html(render_webui_error(404, "There is no such workshop in the folder."); status = 404)
  state = _webui_jupyter_state()
  state === :running && return _webui_redirect(_webui_jupyter_url(notebook))
  state === :starting && return _webui_html(_render_webui_workshop_waiting(notebook))
  return _webui_redirect("/webui/workshops")
end
