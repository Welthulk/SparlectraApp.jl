# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: test/test_webui_workshops.jl
# purpose: the Workshops page: setup, list, opening a notebook, stopping
#          Jupyter, and the refusals. The child processes are small stand-ins,
#          so nothing is downloaded and no Jupyter is needed; the real
#          tools/workshop_jupyter.jl runs once with an installer that fails.
using Test
using Sockets
using TOML

function run_webui_workshops_tests()
  @testset "Workshops page" begin (function ()
    root = joinpath(mktempdir(), "runs")
    folder = joinpath(dirname(root), "my workshops")
    log = SparlectraApp.webui_operation_log_path(root)
    runtime(connection = SparlectraApp._WebUIConnection()) = SparlectraApp._SparlectraWebUIRuntime(nothing, root, Sparlectra.DEFAULT_SPARLECTRA_CONFIG_PATH, log, nothing, SparlectraApp.start_powerflow_run, false, false, time(), 0, nothing, IOBuffer(), ReentrantLock(), connection)
    rt = runtime()
    get_page(url; runtime = rt) = SparlectraApp.route_sparlectra_webui("GET", url; output_root = root, runtime)
    token = SparlectraApp._webui_update_token()
    post(action; notebook = "", token = token, runtime = rt) = SparlectraApp.route_sparlectra_webui("POST", "/webui/workshops/$(action)", Dict{String,Any}("token" => token, "notebook" => notebook); output_root = root, runtime)
    text(response) = String(copy(response.body))
    location(response) = only(last(h) for h in response.headers if first(h) == "Location")
    state() = SparlectraApp._webui_jupyter_state()
    progress_file = joinpath(dirname(root), "workshops", "setup.toml")
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    calls = []
    # stand-ins: the setup writes two notebooks and its result, Jupyter is a
    # port that is open until the standard input closes
    setup_code = """
      progress, folder = ARGS[2], ARGS[4]
      mkpath(folder)
      write(joinpath(folder, "workshop_apslf.ipynb"), "{\\"cells\\": [{\\"source\\": [\\"# A <b> title\\\\n\\", \\"text\\"]}]}")
      write(joinpath(folder, "workshop_tour.ipynb"), "{\\"cells\\": [{\\"source\\": [\\"# The tour\\\\n\\"]}]}")
      write(joinpath(folder, "notes.ipynb"), "{}")
      println("copied")
      write(progress, "state = \\"done\\"\\nupdated_at = \$(time())\\n")
    """
    serve_code = """
      using Sockets
      length(ENV["JUPYTER_TOKEN"]) == 48 || exit(9)
      server = listen(ip"127.0.0.1", parse(Int, ARGS[3]))
      while !eof(stdin); readavailable(stdin); end
      close(server)
    """
    function child(arguments; project = "", extra...)
      push!(calls, (arguments = collect(arguments), project = project))
      code = first(arguments) == "setup" ? setup_code : serve_code
      return addenv(`$julia --startup-file=no -e $code $arguments`, (String(k) => v for (k, v) in extra)...)
    end
    saved = SparlectraApp._WEBUI_WORKSHOPS_CHILD[]
    SparlectraApp._WEBUI_WORKSHOPS_CHILD[] = child
    withenv("SPARLECTRA_WORKSHOPS_DIR" => folder, "SPARLECTRA_WORKSHOPS_PATH" => nothing) do
      try
        # not set up: the page offers the setup and says what it loads
        page = text(get_page("/webui/workshops"))
        @test occursin("Set up the workshops", page) && occursin(folder, page) && !occursin("workshop-list", page)
        @test occursin("href=\"/webui/workshops\">Workshops</a>", text(get_page("/powerflow/history")))
        # a button of another site has no token
        @test post("setup"; token = "").status == 403 && isempty(calls)
        @test location(post("setup")) == "/webui/workshops"
        @test calls[1].arguments[[1, 3, 4]] == ["setup", SparlectraApp.WEBUI_WORKSHOPS_INSTALLER_URL, folder]
        @test timedwait(() -> isfile(progress_file) && get(something(SparlectraApp._webui_workshops_progress(root), Dict()), "state", "") == "done", 60) === :ok
        page = text(get_page("/webui/workshops"))
        @test first(findfirst("The tour", page)) < first(findfirst("A &lt;b&gt; title", page))
        @test count("action=\"/webui/workshops/open\" target=\"_blank\"", page) == 2 && !occursin("notes.ipynb", page)
        @test occursin("Jupyter is not running", page)

        # open: the tab waits, then goes to the notebook; the second one
        # opens at once in the same Jupyter
        @test post("open"; notebook = "../secret.ipynb").status == 404 && post("open"; notebook = "notes.ipynb").status == 404
        @test length(calls) == 1 && state() === :stopped
        waiting = post("open"; notebook = "workshop_tour.ipynb")
        @test waiting.status == 200 && occursin("Jupyter is starting", text(waiting)) && occursin("/webui/workshops/open?notebook=workshop_tour.ipynb", text(waiting))
        @test calls[2].project == folder && calls[2].arguments[1:2] == ["serve", folder]
        @test timedwait(() -> state() === :running, 60) === :ok
        port = calls[2].arguments[3]
        target = location(get_page("/webui/workshops/open?notebook=workshop_tour.ipynb"))
        @test occursin(Regex("^http://127\\.0\\.0\\.1:$(port)/notebooks/workshop_tour\\.ipynb\\?token=[0-9a-f]{48}\$"), target)
        @test occursin("/notebooks/workshop_apslf.ipynb?token=", location(post("open"; notebook = "workshop_apslf.ipynb"))) && length(calls) == 2
        page = text(get_page("/webui/workshops"))
        @test occursin("Stop Jupyter", page) && occursin("port $(port)", page)
        # Stop Web UI asks first while Jupyter runs and keeps the window size
        question = SparlectraApp.route_sparlectra_webui("POST", "/webui/shutdown", Dict{String,Any}("window_width" => "1234"); output_root = root, runtime = rt)
        @test occursin("name=\"jupyter_ends\" value=\"yes\"", text(question)) && occursin("value=\"1234\"", text(question)) && state() === :running
        # no update under a running notebook
        @test occursin("Stop%20Jupyter%20first", location(post("setup"))) && length(calls) == 2
        process = SparlectraApp._WEBUI_JUPYTER.process
        @test post("stop").status == 303 && state() === :stopped
        @test timedwait(() -> !process_running(process), 60) === :ok
        @test SparlectraApp._webui_stop_confirm_attribute(SparlectraApp._WebUIConnection()) == ""
        # a GET starts nothing
        @test location(get_page("/webui/workshops/open?notebook=workshop_tour.ipynb")) == "/webui/workshops" && length(calls) == 2

        # Jupyter that ends before it answers is reported with its log
        SparlectraApp._WEBUI_WORKSHOPS_CHILD[] = (arguments; project = "", extra...) -> `$julia --startup-file=no -e "println(\"no kernel here\"); exit(3)"`
        post("open"; notebook = "workshop_tour.ipynb")
        @test timedwait(() -> state() === :failed, 60) === :ok
        page = text(get_page("/webui/workshops"))
        @test occursin("Jupyter did not start", page) && occursin("no kernel here", page)
        operations = read(log, String)
        @test all(occursin(operations), ("workshops_setup_started", "jupyter_started", "\"jupyter_stopped\""))

        # a setup without a sign of life for a minute is not running any more
        entry(state, age) = write(progress_file, "state = \"$(state)\"\nstep = 2\nsteps = 3\nphase = \"packages\"\nmessage = \"no network\"\nelapsed_seconds = 75.0\nupdated_at = $(time() - age)\n")
        entry("running", 5)
        page = text(get_page("/webui/workshops"))
        @test occursin("Setup running", page) && occursin("01:15", page) && occursin("data-refresh-url=\"/webui/workshops?autorefresh=1\"", page)
        @test occursin("running%20already", location(post("setup")))
        entry("running", 90)
        @test occursin("ended without a result", text(get_page("/webui/workshops")))
        entry("failed", 5)
        @test occursin("The last setup failed: no network", text(get_page("/webui/workshops")))

        # on a server the page names the command for the machine of the user
        remote = runtime(SparlectraApp._WebUIConnection(mode = :ssh, hostname = "server"))
        page = text(get_page("/webui/workshops"; runtime = remote))
        @test occursin("| sh -s -- --workshops", page) && !occursin("/webui/workshops/setup", page)
        @test post("open"; notebook = "workshop_tour.ipynb", runtime = remote).status == 403
      finally
        SparlectraApp.stop_webui_jupyter!()
        SparlectraApp._WEBUI_WORKSHOPS_CHILD[] = saved
      end
    end
    # a checkout named in the environment is taken instead of the release
    withenv("SPARLECTRA_WORKSHOPS_PATH" => folder) do
      source = SparlectraApp._webui_workshops_source()
      @test source.installer == joinpath(folder, "tools", "install_workshops.jl") && source.options[3:4] == ["--workshops-path", folder]
    end
    # the real child process: a failing installer ends as a failed setup
    installer = joinpath(dirname(root), "installer.jl")
    write(installer, "main(args) = args == [\"--dir\", \"target\", \"--no-start\", \"--rev\", \"x\"] ? error(\"no network\") : 0\n")
    process = run(pipeline(ignorestatus(SparlectraApp._webui_workshops_julia(`setup $progress_file $installer target --rev x`)); stdout = devnull, stderr = devnull))
    result = TOML.parsefile(progress_file)
    @test process.exitcode == 1 && result["state"] == "failed" && result["message"] == "no network" && result["step"] == 2
    # a failed command is named without its environment, on the page and in the log
    write(installer, "main(args) = run(addenv(`\$(joinpath(Sys.BINDIR, Base.julia_exename())) --startup-file=no -e \"exit(4)\"`, \"SOME_KEY\" => \"hidden value\"))\n")
    output = IOBuffer()
    process = run(pipeline(ignorestatus(SparlectraApp._webui_workshops_julia(`setup $progress_file $installer target`)); stdout = output, stderr = output))
    message, written = TOML.parsefile(progress_file)["message"], String(take!(output))
    @test process.exitcode == 1 && endswith(message, "ended with exit code 4") && occursin(message, written)
    @test !occursin("SOME_KEY", message * written) && !occursin("hidden value", message * written)
    return nothing
  end)() end
  return true
end
