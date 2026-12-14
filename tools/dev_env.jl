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

# file: tools/dev_env.jl
# purpose: develop SparlectraApp against a Sparlectra checkout instead of the
#          registered packages. The library and the format adapters
#          (lib/SparlectraAdapters) of the checkout named by SPARLECTRA_PATH
#          are developed by path; default is the folder `Sparlectra` next to
#          this checkout (../Sparlectra).
#          Without an argument the paths go into the Manifest.toml of this
#          checkout (not tracked); Project.toml stays as committed, it names
#          no path. Afterwards `julia --project=. test/runtests.jl` and
#          `./start_webui.sh` use the checkout.
#          With `--target <folder>` the script writes a separate environment
#          into that folder instead: every dependency of SparlectraApp, plus
#          SparlectraApp itself from this checkout, with the three paths as
#          [sources] of that folder. The test gates of Sparlectra build such
#          an environment in a temporary folder, so this checkout is not
#          touched by a gate run.
# usage:   SPARLECTRA_PATH=<checkout> julia tools/dev_env.jl [--target <folder>]
#          Note: Pkg.resolve() or Pkg.update() in this checkout writes the
#          paths into Project.toml as [sources]; run this script again
#          instead, and never commit such a [sources] section.

import Pkg
import TOML

const APP_ROOT = normpath(joinpath(@__DIR__, ".."))

# the Sparlectra checkout: SPARLECTRA_PATH, or the sibling folder Sparlectra
function sparlectra_checkout()::String
  default = joinpath(dirname(rstrip(APP_ROOT, ['/', '\\'])), "Sparlectra")
  core = abspath(expanduser(get(ENV, "SPARLECTRA_PATH", default)))
  project = joinpath(core, "Project.toml")
  if !(isfile(project) && get(TOML.parsefile(project), "name", "") == "Sparlectra")
    error("no Sparlectra checkout at $(core) (SPARLECTRA_PATH, default ../Sparlectra next to this checkout). Clone it with\n  git clone https://github.com/Welthulk/Sparlectra.jl $(core)\nor set SPARLECTRA_PATH to an existing checkout.")
  end
  adapters = joinpath(core, "lib", "SparlectraAdapters")
  isfile(joinpath(adapters, "Project.toml")) || error("the checkout $(core) has no lib/SparlectraAdapters")
  return core
end

# a separate environment in `target`: the dependencies of SparlectraApp as
# direct dependencies (so a test file can load any of them, as with
# --project=<this checkout>) and the three packages by path
function write_target_env(target::AbstractString, core::AbstractString)
  app = TOML.parsefile(joinpath(APP_ROOT, "Project.toml"))
  deps = Dict{String,Any}(app["deps"])
  deps["SparlectraApp"] = app["uuid"]
  sources = Dict{String,Any}(
    "SparlectraApp" => Dict("path" => APP_ROOT),
    "Sparlectra" => Dict("path" => core),
    "SparlectraAdapters" => Dict("path" => joinpath(core, "lib", "SparlectraAdapters")),
  )
  mkpath(target)
  rm(joinpath(target, "Manifest.toml"); force = true)
  open(joinpath(target, "Project.toml"), "w") do io
    TOML.print(io, Dict{String,Any}("deps" => deps, "sources" => sources); sorted = true)
  end
  Pkg.activate(target) do
    Pkg.resolve()
    Pkg.instantiate()
  end
  println("dev_env: environment ", target, " with SparlectraApp from ", APP_ROOT, " and Sparlectra from ", core)
  return nothing
end

# the Manifest.toml of this checkout: develop the two packages, then put the
# committed Project.toml back (develop adds [sources] with the absolute paths)
# and record the hash of that project in the manifest, so Pkg does not report
# the manifest as out of date with the project
function develop_into_checkout(core::AbstractString)
  project_file = joinpath(APP_ROOT, "Project.toml")
  committed = read(project_file)
  try
    Pkg.activate(APP_ROOT) do
      Pkg.develop([Pkg.PackageSpec(path = core), Pkg.PackageSpec(path = joinpath(core, "lib", "SparlectraAdapters"))])
      Pkg.instantiate()
    end
  finally
    write(project_file, committed)
  end
  if isdefined(Pkg.Types, :workspace_resolve_hash)
    env = Pkg.Types.EnvCache(project_file)
    env.manifest.other["project_hash"] = Pkg.Types.workspace_resolve_hash(env)
    Pkg.Types.write_manifest(env)
  else
    println("dev_env: this Pkg has no workspace_resolve_hash; Pkg.instantiate() will call the manifest out of date, which is harmless here")
  end
  println("dev_env: Manifest.toml of ", APP_ROOT, " takes Sparlectra and SparlectraAdapters from ", core)
  return nothing
end

function main(args::Vector{String})
  core = sparlectra_checkout()
  i = findfirst(==("--target"), args)
  if i === nothing
    isempty(args) || error("unknown arguments: $(join(args, " ")); usage: julia tools/dev_env.jl [--target <folder>]")
    develop_into_checkout(core)
  else
    i < length(args) || error("--target needs a folder")
    write_target_env(abspath(args[i+1]), core)
  end
  return 0
end

if abspath(PROGRAM_FILE) == @__FILE__
  exit(main(ARGS))
end
