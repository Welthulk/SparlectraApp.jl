# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: src/api/run_warmup.jl
# purpose: the warm-up of a Web UI process: one tiny CGMES power flow and
#          state estimation (sp_case14 of the shipped CGMES demo cases) in
#          the background right after the start, so the first run of the
#          user does not pay the compilation of the import, solver and
#          writer paths (about 30 s on a large delivery). A run started
#          meanwhile waits for it.

const _RUN_WARMUP_TASK = Ref{Union{Nothing,Task}}(nothing)

"""
    _start_run_warmup!(config_file; log = (event; fields...) -> nothing) -> Task

Start the warm-up in a background task and remember it, so
`start_powerflow_run` waits for it before the first run. The warm-up
imports `sp_case14` of the shipped CGMES demo cases, runs a power flow and
a state estimation on a generated measurement set, both with the CGMES
state profiles, in a temporary folder that is removed afterwards. Nothing
lands in the run history. `log` receives `run_warmup_completed` (with
`seconds`) or `run_warmup_failed` (with `message`).
"""
function _start_run_warmup!(config_file::AbstractString; log = (event; fields...) -> nothing)::Task
  task = Threads.@spawn _run_warmup(String(config_file), log)
  _RUN_WARMUP_TASK[] = task
  return task
end

function _run_warmup(config_file::String, log)
  t0 = time()
  dir = mktempdir()
  try
    # the delivery as a ZIP, the form deliveries usually arrive in
    delivery = joinpath(pkgdir(SparlectraAdapters), "data", "cgmes_demo", "sp_case14")
    case = joinpath(dir, "sp_case14.zip")
    open(case, "w") do io
      ZipWriter(io) do w
        for f in readdir(delivery)
          zip_newfile(w, f; compress = true)
          write(w, read(joinpath(delivery, f)))
        end
      end
    end
    set = joinpath(dir, "sp_case14.measurements.csv")
    # the sigmas of the Web UI generator form, with noise as usually chosen
    opts = MeasurementGeneratorOptions(; noise = true, gross_k = 0.0, tap_steps = 0.0, include_i = false, sigma_u_pct = 0.5, sigma_i_pct = 1.0, sigma_p_pct = 1.0, sigma_q_pct = 1.0, sigma_ia_deg = 0.5)
    _se_generate_measurement_set(case, set, opts; config_file = config_file)
    failed = String[]
    for (kind, extra) in (("power flow", Dict{String,Any}()), ("state estimation", Dict{String,Any}("se_mode" => true, "measurement_file" => set)))
      request = merge(Dict{String,Any}("casefile" => case, "config_file" => config_file, "output_root" => joinpath(dir, "runs"), "case_format" => "cgmes", "cgmes_state_profiles" => true), extra)
      # the service entry without the wait for this warm-up
      out = with_gc_paused(() -> _start_powerflow_run(request))
      rid = get(out, "run_id", nothing)
      rid === nothing || lock(_POWERFLOW_SERVICE_LOCK) do
        delete!(_POWERFLOW_SERVICE_RUNS, String(rid))
      end
      get(out, "success", false) == true || push!(failed, string(kind, ": ", something(get(out, "message", nothing), "no message")))
    end
    isempty(failed) ? log("run_warmup_completed"; seconds = round(time() - t0; digits = 1)) : log("run_warmup_failed"; message = join(failed, "; "))
  catch err
    # expected: a shipped demo case that is missing or unreadable in this
    # installation (SystemError, IOError) or a configuration file the
    # measurement generator cannot load (ArgumentError); the warm-up only
    # saves time, so the Web UI keeps running and the log names it
    @warn "Warm-up run failed; the first run compiles instead" exception = err
    log("run_warmup_failed"; message = sprint(showerror, err))
  finally
    rm(dir; recursive = true, force = true)
  end
  return nothing
end

# Wait for a running warm-up before a run; `phase` reports the wait to the
# status page of a Web UI job
function _await_run_warmup(phase)
  task = _RUN_WARMUP_TASK[]
  (task === nothing || istaskdone(task)) && return nothing
  phase("warming_up")
  wait(task)
  return nothing
end
