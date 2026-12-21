# SparlectraApp.jl

The application layer of [Sparlectra.jl](https://github.com/Welthulk/Sparlectra.jl):

- the local **Web UI**: case management, runs, results and run history in the browser,
- the **run API**: `run_sparlectra_api` and `start_powerflow_run`, one call from a case file to a run folder with its artifacts,
- the **PowerFlow service** with its JSON and YAML serialization (`to_dict`, `to_json`, `to_yaml`),
- the **sysimage build** (`buildSysimage`, `tools/build_sysimage.jl`) and the relocatable app build (`tools/build_app.jl`).

The power flow, state estimation and short circuit library is
[Sparlectra](https://github.com/Welthulk/Sparlectra.jl); the import and export
formats (MATPOWER, CGMES, DTF, PowSyBl, PGM) are the package
`SparlectraAdapters` of the same repository. SparlectraApp depends on both.

## Installation

As a package:

```julia
using Pkg
Pkg.add(["Sparlectra", "SparlectraApp"])
```

From a checkout:

```sh
git clone https://github.com/Welthulk/SparlectraApp.jl.git SparlectraApp
cd SparlectraApp
./start_webui.sh
```

On Windows `start_webui.bat` starts it. The first start installs and
compiles and reports the time.

One-line install of the Web UI: installs Julia if missing, downloads the
latest tagged release into `SparlectraApp/` in the current directory and
starts the Web UI.

Linux/macOS:

```sh
curl -fsSL https://raw.githubusercontent.com/Welthulk/SparlectraApp.jl/main/tools/install_webui.sh | sh
```

Windows (PowerShell):

```powershell
iwr -useb https://raw.githubusercontent.com/Welthulk/SparlectraApp.jl/main/tools/install_webui.bat -OutFile install_webui.bat; .\install_webui.bat
```

This downloads and runs a script. If you prefer to read it first:
[install_webui.sh](tools/install_webui.sh), [install_webui.bat](tools/install_webui.bat).
Re-running the installer updates the copy.

## Starting the Web UI

From a checkout or an installed copy: `./start_webui.sh` (Linux/macOS) or
`start_webui.bat` (Windows). The script checks the environment, offers a
sysimage build and opens the browser. `--remote` starts the remote mode (no
browser on this machine, see the Web UI documentation).

The server runs until you stop it: **Stop Web UI** in the page header, or
`Ctrl+C` in the terminal it was started from. Closing the browser window
does not stop it; the address opens the page again.

From the REPL:

```julia
using SparlectraApp
server = start_sparlectra_webui(open_browser = true)
```

`close(server)` stops a Web UI started from the REPL.

## Screenshots

Cases come from the local cache, from an upload (MATPOWER, DTF, CGMES ZIP,
PowSyBl IIDM `.xiidm`) or are fetched by name; IIDM files are read in Julia,
no Python is needed. Case, settings, runs and the result of a run:

[![Sparlectra Web UI: case, settings, run and result](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_overview.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_overview.png)

Every run file opens in the browser: CSV as a sortable table, Markdown rendered.

[![Sparlectra Web UI: CSV table, measurement verdict and Markdown report of a run](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_artifacts.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_artifacts.png)

A QSTS run shows its controllers, switching counts and a time-series chart per element.

[![Sparlectra Web UI: QSTS run with time-series chart](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_qsts.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/docs/src/assets/webui_qsts.png)

## Run API

```julia
using Sparlectra, SparlectraApp

result = run_sparlectra_api(casefile = "case118.m", output_dir = "runs/first")
println(result.status)
println(result.output_dir)
```

## Sysimage

Julia compiles on first use; a sysimage removes that wait. The start script
offers the build, `buildSysimage()` builds it from the REPL and
`julia --project=. tools/build_sysimage.jl` from a checkout.

## Development against a Sparlectra checkout

`tools/dev_env.jl` develops Sparlectra and SparlectraAdapters from a
Sparlectra checkout into the `Manifest.toml` of this checkout (not tracked).
The checkout is named by `SPARLECTRA_PATH`, default `../Sparlectra` next to
this checkout:

```sh
SPARLECTRA_PATH=../Sparlectra julia tools/dev_env.jl
julia --project=. test/runtests.jl
```

`Pkg.resolve()` or `Pkg.update()` in this environment writes the paths into
`Project.toml` as `[sources]`; run `tools/dev_env.jl` again instead and do not
commit such a section.

## Documentation

The documentation of the application is part of the Sparlectra documentation:
<https://welthulk.github.io/Sparlectra.jl/>, in particular the pages
[Web UI](https://welthulk.github.io/Sparlectra.jl/webui/),
[Integration](https://welthulk.github.io/Sparlectra.jl/integration/),
[PowerFlow service](https://welthulk.github.io/Sparlectra.jl/powerflow_service/)
and [Sysimage](https://welthulk.github.io/Sparlectra.jl/sysimage/).

## Development and maintenance

Sparlectra is developed and maintained by Udo Schmitz. Every change is reviewed, tested and released by the maintainer, who understands the code and is responsible for it.

AI coding tools are used as an aid during development. Substantial parts of the code were written with their assistance. No change enters a release without human review.

## License

Apache License 2.0, see [LICENSE](LICENSE).
