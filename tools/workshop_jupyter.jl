# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: tools/workshop_jupyter.jl
# purpose: the child process behind the Workshops page of the Web UI. It
#          fills the workshop folder with the installer of
#          SparlectraWorkshops.jl and adds Jupyter when none is found
#          (setup), or runs Jupyter for that folder until its standard
#          input closes (serve): the Web UI holds the other end, so Jupyter
#          ends with it, however the Web UI ends.
# usage:   julia tools/workshop_jupyter.jl setup <progress file> <installer> <folder> [installer options]
#          julia --project=<folder> tools/workshop_jupyter.jl serve <folder> <port>
#          <installer> is a path or an https address; the access token of
#          Jupyter comes in the environment variable JUPYTER_TOKEN.

module WorkshopJupyter

using Downloads, TOML

# exit code of `serve` when there is no Jupyter to run
const NO_JUPYTER = 3
# seconds Jupyter gets to end its kernels before it is killed
const STOP_SECONDS = 10.0

mutable struct Progress
  path::String
  state::String
  step::Int
  phase::String
  message::String
  started::Float64
end

# Written beside the file and moved over it, so the page reads no half entry.
function write_progress(p::Progress)
  entry = Dict{String,Any}("state" => p.state, "step" => p.step, "steps" => 3, "phase" => p.phase, "message" => p.message, "elapsed_seconds" => round(time() - p.started; digits = 1), "updated_at" => time())
  tmp = p.path * ".tmp"
  try
    open(io -> TOML.print(io, entry), tmp, "w")
    mv(tmp, p.path; force = true)
  catch err
    # Windows refuses the move while the page reads the file; the next
    # entry follows in a few seconds
    err isa Union{Base.IOError,SystemError,ArgumentError} || rethrow()
  end
  return nothing
end

function step!(p::Progress, step::Int, phase::String)
  p.step = step
  p.phase = phase
  println("\n[", step, "/3] ", phase)
  return write_progress(p)
end

# `jupyter notebook` as IJulia of the active project finds it: the Jupyter
# in PATH, else the one of Julia's own Conda.
function jupyter_command()
  ijulia = Base.require(Main, :IJulia)
  return Base.invokelatest(Base.invokelatest(getfield, ijulia, :find_jupyter_subcommand), "notebook")::Cmd
end

function runs(cmd::Cmd)::Bool
  Sys.which(first(cmd.exec)) === nothing && return false
  return success(pipeline(Cmd(`$cmd --version`; windows_hide = true); stdin = devnull, stdout = devnull, stderr = devnull))
end

function add_jupyter()
  cmd = jupyter_command()
  runs(cmd) && return println("Jupyter found: ", first(cmd.exec))
  conda = Base.require(Base.PkgId(Base.UUID("8f4d0f93-b110-5947-807f-2305c1781a2d"), "Conda"))
  # a Jupyter elsewhere stays the one IJulia takes, whatever Conda holds
  samefolder(a, b) = lowercase(normpath(a)) == lowercase(normpath(b))
  samefolder(dirname(first(cmd.exec)), Base.invokelatest(getfield, conda, :SCRIPTDIR)) ||
    error("$(first(cmd.exec)) has no notebook command; install it there (pip install notebook) or take that Jupyter out of PATH")
  println("No Jupyter found; adding it to Julia's own Conda")
  Base.invokelatest(Base.invokelatest(getfield, conda, :add), "notebook")
  runs(jupyter_command()) || error("$(first(cmd.exec)) does not run after the installation")
  return println("Jupyter installed: ", first(cmd.exec))
end

# One line on a failure. The text Julia makes for a failed command holds its
# whole environment, which belongs neither on the page nor into the log.
function failure_text(err)::String
  if err isa ProcessFailedException
    return join(("$(Cmd(p.cmd.exec)) ended with exit code $(p.exitcode)" for p in err.procs), "; ")
  elseif err isa Base.IOError
    return Base.struverror(err.code)
  elseif err isa Union{CompositeException,TaskFailedException,LoadError}
    inner = err isa CompositeException ? first(err.exceptions) : err isa LoadError ? err.error : err.task.exception
    return failure_text(inner)
  end
  return String(first(split(sprint(showerror, err), '\n')))
end

function setup(progress_file::String, installer::String, folder::String, options::Vector{String})
  p = Progress(progress_file, "running", 0, "starting", "", time())
  write_progress(p)
  # a sign of life for the page while a step runs
  timer = Timer(_ -> write_progress(p), 5; interval = 5)
  try
    step!(p, 1, "loading the installer")
    file = startswith(installer, "https://") ? Downloads.download(installer, joinpath(mktempdir(), "install_workshops.jl"); timeout = 60) : installer
    script = Module(:WorkshopInstaller)
    Base.include(script, file)
    step!(p, 2, "installing the packages and copying the notebooks")
    Base.invokelatest(Base.invokelatest(getfield, script, :main), ["--dir", folder, "--no-start", options...])
    step!(p, 3, "looking for Jupyter")
    add_jupyter()
    p.state = "done"
  catch err
    p.state = "failed"
    p.message = failure_text(err)
    println("\nThe setup failed: ", p.message)
    # where it happened, without the text of the error
    foreach(frame -> println("  ", frame), first(stacktrace(catch_backtrace()), 12))
  finally
    close(timer)
    write_progress(p)
  end
  return p.state == "done" ? 0 : 1
end

function stop(process::Base.Process)
  process_running(process) || return nothing
  if Sys.iswindows()
    # no signal ends a process tree there
    run(ignorestatus(`taskkill /PID $(getpid(process)) /T /F`))
  else
    # SIGTERM lets the server end its kernels
    kill(process, Base.SIGTERM)
    timedwait(() -> !process_running(process), STOP_SECONDS) === :ok || kill(process, Base.SIGKILL)
  end
  return nothing
end

function serve(folder::String, port::Int)
  cmd = jupyter_command()
  if !runs(cmd)
    println("Jupyter is not installed for this folder.")
    return NO_JUPYTER
  end
  # a group of its own on Linux and macOS, so a Ctrl+C in the terminal of the
  # Web UI does not reach it; on Windows a detached console program would open
  # a window
  jupyter = Cmd(`$cmd --no-browser --ip=127.0.0.1 --port=$port --port-retries=0`; dir = folder, detach = !Sys.iswindows(), windows_hide = true)
  server = try
    run(pipeline(jupyter; stdin = devnull, stdout = stdout, stderr = stderr); wait = false)
  catch err
    err isa Base.IOError || rethrow()
    println("Jupyter could not be started: ", failure_text(err))
    return NO_JUPYTER
  end
  @async begin
    while !eof(stdin)
      readavailable(stdin)
    end
    stop(server)
  end
  wait(server)
  return server.exitcode
end

function main(args::Vector{String})::Int
  if length(args) >= 4 && args[1] == "setup"
    return setup(args[2], args[3], args[4], args[5:end])
  elseif length(args) == 3 && args[1] == "serve"
    return serve(args[2], parse(Int, args[3]))
  end
  println("usage: workshop_jupyter.jl setup <progress file> <installer> <folder> [installer options] | serve <folder> <port>")
  return 2
end

end # module

if abspath(PROGRAM_FILE) == @__FILE__
  exit(WorkshopJupyter.main(ARGS))
end
