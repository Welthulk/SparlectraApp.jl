# SparlectraApp.jl

[![main](https://img.shields.io/badge/dynamic/toml?url=https%3A%2F%2Fraw.githubusercontent.com%2FWelthulk%2FSparlectraApp.jl%2Fmain%2FProject.toml&query=%24.version&label=main&color=orange)](https://github.com/Welthulk/SparlectraApp.jl/blob/main/Project.toml)
[![Release](https://img.shields.io/github/v/release/Welthulk/SparlectraApp.jl?label=release)](https://github.com/Welthulk/SparlectraApp.jl/releases)
[![CI](https://github.com/Welthulk/SparlectraApp.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/Welthulk/SparlectraApp.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-stable-blue.svg)](https://welthulk.github.io/Sparlectra.jl/)
[![Julia](https://img.shields.io/badge/Julia-1.12-9558B2?logo=julia&logoColor=white)](https://julialang.org)
[![License](https://img.shields.io/github/license/Welthulk/SparlectraApp.jl)](LICENSE)
[![Sponsor](https://img.shields.io/github/sponsors/Welthulk?label=sponsor&logo=githubsponsors)](https://github.com/sponsors/Welthulk)

The application layer of [Sparlectra.jl](https://github.com/Welthulk/Sparlectra.jl):

- the local **Web UI**: case management, runs, results and run history in the browser,
  N-1 with [remedial actions](https://welthulk.github.io/Sparlectra.jl/contingency/)
  and the [workshops](https://welthulk.github.io/Sparlectra.jl/workshops/) in Jupyter,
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

The **Line diagram** buttons draw the net of the case with the results of the
run. The drawing is the package
[SparlectraDiagram](https://github.com/Welthulk/Sparlectra.jl/tree/main/lib/SparlectraDiagram),
a dependency of the application from 2.0.1 on (2.0.0 draws it only when the
package is in the environment and `SPARLECTRA_LINE_DIAGRAM=SparlectraDiagram`
is set).
Bus voltages of `sp_case14` and `sp_case118`, and the branch loading of
`sp_case118`:

| sp_case14, voltage | sp_case118, voltage | sp_case118, loading |
|---|---|---|
| [![Line diagram of sp_case14 with bus voltages](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case14_voltage.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case14_voltage.png) | [![Line diagram of sp_case118 with bus voltages](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case118_voltage.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case118_voltage.png) | [![Line diagram of sp_case118 with branch loading](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case118_loading.png)](https://raw.githubusercontent.com/Welthulk/Sparlectra.jl/main/lib/SparlectraDiagram/docs/images/line_diagram_sp_case118_loading.png) |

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

GNU Affero General Public License v3.0 or later, see [LICENSE](LICENSE).
Versions up to 2.0.0 were released under the Apache License 2.0. Other
licence terms are available on request.

## Sponsoring

The development is supported through
[GitHub Sponsors](https://github.com/sponsors/Welthulk).
