# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: src/api/cgmes_state_profiles.jl
# purpose: the CGMES state profiles of a power flow or state estimation of a
#          CGMES case (SSH and SV of the solved or estimated state, relative
#          to the delivered models) as one ZIP artifact of the run, written
#          by the run itself (option cgmes_state_profiles) or afterwards from
#          the run history

"""File name of the CGMES state profile artifact of a run."""
const CGMES_STATE_PROFILES_NAME = "cgmes_state_profiles.zip"

"""
    _write_cgmes_state_profiles_artifact(cgmes_result, net, output_dir, logfile; config, name, source) -> Dict{String,Any}

Write the state on `net` as CGMES state profiles of the delivery imported in
`cgmes_result` (`writeCGMESStateProfiles`: SSH and SV, TP when the import
derived its own topological nodes) and pack them into
`cgmes_state_profiles.zip` in `output_dir`. `name` is the file stem of the
profiles, `source` names the state in run.log ("power flow", "state
estimation"). Values are written with `output.export_significant_digits` of
`config`.

Returns the metadata keys `cgmes_state_profiles_status` (`completed` or
`failed`), `_file`, `_profiles`, `_source`, `_notices` and `_error`. A
failure is recorded there and in run.log and never thrown: the result of
the run stays its primary purpose.
"""
function _write_cgmes_state_profiles_artifact(@nospecialize(cgmes_result), net::Net, output_dir::AbstractString, logfile::AbstractString; config::SparlectraConfig, name::AbstractString, source::AbstractString)::Dict{String,Any}
  md = Dict{String,Any}()
  tmp = mktempdir()
  try
    notices = String[]
    files = with_export_significant_digits(config.output.export_significant_digits) do
      writeCGMESStateProfiles(cgmes_result; net = net, path = tmp, name = name, notices = notices)
    end
    written = [(label, f) for (label, f) in (("SSH", files.ssh), ("TP", files.tp), ("SV", files.sv)) if f !== nothing]
    zip_path = joinpath(output_dir, CGMES_STATE_PROFILES_NAME)
    open(zip_path, "w") do io
      ZipWriter(io) do w
        for (_, f) in written
          zip_newfile(w, basename(f); compress = true)
          write(w, read(f))
        end
      end
    end
    profiles = join(first.(written), ", ")
    md["cgmes_state_profiles_status"] = "completed"
    md["cgmes_state_profiles_file"] = CGMES_STATE_PROFILES_NAME
    md["cgmes_state_profiles_profiles"] = profiles
    md["cgmes_state_profiles_source"] = String(source)
    md["cgmes_state_profiles_notices"] = join(notices, "; ")
    open(logfile, "a") do io
      println(io, "CGMES state profiles: ", CGMES_STATE_PROFILES_NAME, " (", profiles, ") from the ", source, " state")
      for n in notices
        println(io, "  notice: ", n)
      end
    end
  catch err
    # expected: the ArgumentError of the writer (a CGMES 3.0 delivery, whose
    # state profiles it does not write) and IO errors of the run folder. Like
    # the CGMES export of the run, any failure is carried into the metadata
    # and run.log with its text instead of failing a solved run.
    md["cgmes_state_profiles_status"] = "failed"
    md["cgmes_state_profiles_error"] = sprint(showerror, err)
    open(logfile, "a") do io
      println(io, "CGMES state profiles failed: ", md["cgmes_state_profiles_error"])
    end
  finally
    rm(tmp; recursive = true, force = true)
  end
  return md
end

# metadata of a run that asked for the state profiles but has no state to write
function _cgmes_state_profiles_skipped(logfile::AbstractString, reason::AbstractString, text::AbstractString)::Dict{String,Any}
  open(logfile, "a") do io
    println(io, "CGMES state profiles skipped: ", text)
  end
  return Dict{String,Any}("cgmes_state_profiles_status" => "skipped", "cgmes_state_profiles_skip_reason" => String(reason))
end

"""
    _repeat_run_for_cgmes_state_profiles(request, target_dir; case_directory = nothing) -> Dict{String,Any}

Write the CGMES state profiles of a finished run from the history. Earlier
runs keep no state: `request` is the service request of the run rebuilt
from its recorded settings, and the power flow or state estimation runs
again with `cgmes_state_profiles = true` in a temporary output root (no
CGMES, MATPOWER or detailed CSV export). On success the ZIP moves into
`target_dir`, the folder of the original run, replacing an earlier one.
The repeat is not a run of the history: its registry entry and its folder
are removed.

Returns `status` (`completed`, `skipped`, `failed`), `message`, and on
success `iterations`, `final_mismatch`, `profiles` and `notices`.
`inspect` gets the result Dict of a successful repeat while its folder
still exists (the caller compares the repeated state with the original).
"""
function _repeat_run_for_cgmes_state_profiles(request::AbstractDict, target_dir::AbstractString; case_directory::Union{Nothing,AbstractString} = nothing, inspect = out -> nothing)::Dict{String,Any}
  root = mktempdir()
  try
    req = Dict{String,Any}(String(k) => v for (k, v) in request)
    req["output_root"] = root
    req["cgmes_state_profiles"] = true
    req["export_cgmes"] = false
    req["matpower_export_requested"] = false
    req["detailed_result_csv"] = false
    delete!(req, "run_id")
    out = start_powerflow_run(req; case_directory = case_directory)
    rid = get(out, "run_id", nothing)
    rid === nothing || lock(_POWERFLOW_SERVICE_LOCK) do
      delete!(_POWERFLOW_SERVICE_RUNS, String(rid))
    end
    get(out, "success", false) == true || return Dict{String,Any}("status" => "failed", "message" => string("the repeated run failed: ", something(get(out, "message", nothing), get(out, "reason", "unknown reason"))))
    md = get(out, "metadata", Dict{String,Any}())
    md isa AbstractDict || (md = Dict{String,Any}())
    status = string(get(md, "cgmes_state_profiles_status", "failed"))
    status == "skipped" && return Dict{String,Any}("status" => "skipped", "message" => string("skipped: ", get(md, "cgmes_state_profiles_skip_reason", "")))
    zip = joinpath(String(get(out, "output_dir", "")), CGMES_STATE_PROFILES_NAME)
    (status == "completed" && isfile(zip)) || return Dict{String,Any}("status" => "failed", "message" => string("failed: ", get(md, "cgmes_state_profiles_error", "no profiles written")))
    inspect(out)
    mv(zip, joinpath(target_dir, CGMES_STATE_PROFILES_NAME); force = true)
    return Dict{String,Any}("status" => "completed", "message" => "", "iterations" => _run_result_iterations(out), "final_mismatch" => get(out, "final_mismatch", nothing),
                            "profiles" => string(get(md, "cgmes_state_profiles_profiles", "")), "notices" => string(get(md, "cgmes_state_profiles_notices", "")))
  finally
    rm(root; recursive = true, force = true)
  end
end

# the iteration count of a run result Dict: the solver's, for a state
# estimation the one of the estimator (metadata se_iterations)
function _run_result_iterations(result::AbstractDict)
  it = get(result, "iterations", nothing)
  it === nothing || return it
  md = get(result, "metadata", nothing)
  return md isa AbstractDict ? get(md, "se_iterations", nothing) : nothing
end

# the file stem of the profiles: the case name without its extension
_cgmes_state_profile_stem(case_path::AbstractString)::String = first(splitext(basename(rstrip(case_path, ['/', '\\']))))
