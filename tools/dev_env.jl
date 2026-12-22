# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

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
#          SparlectraApp itself from this checkout, with the paths as
#          [sources] of that folder. SparlectraBatch and SparlectraDiagram,
#          when SparlectraApp depends on them, come from lib/ of the same
#          checkout as well. The test gates of Sparlectra build such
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

# the packages of the checkout this application depends on, by name and path:
# the library, the adapters, and the packages under lib/ that Project.toml
# names (SparlectraBatch and SparlectraDiagram since 2.0.1); a named package
# missing from lib/ is an error, the resolver would look it up in a registry
function checkout_packages(core::AbstractString)::Vector{Pair{String,String}}
  deps = TOML.parsefile(joinpath(APP_ROOT, "Project.toml"))["deps"]
  packages = ["Sparlectra" => core, "SparlectraAdapters" => joinpath(core, "lib", "SparlectraAdapters")]
  for name in ("SparlectraBatch", "SparlectraDiagram")
    haskey(deps, name) || continue
    path = joinpath(core, "lib", name)
    isfile(joinpath(path, "Project.toml")) || error("SparlectraApp depends on $(name), the checkout $(core) has no lib/$(name)")
    push!(packages, name => path)
  end
  return packages
end

# a separate environment in `target`: the dependencies of SparlectraApp as
# direct dependencies (so a test file can load any of them, as with
# --project=<this checkout>) and the three packages by path
function write_target_env(target::AbstractString, core::AbstractString)
  app = TOML.parsefile(joinpath(APP_ROOT, "Project.toml"))
  deps = Dict{String,Any}(app["deps"])
  deps["SparlectraApp"] = app["uuid"]
  sources = Dict{String,Any}("SparlectraApp" => Dict("path" => APP_ROOT))
  for (name, path) in checkout_packages(core)
    sources[name] = Dict("path" => path)
  end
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
      Pkg.develop([Pkg.PackageSpec(path = path) for (_, path) in checkout_packages(core)])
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
  println("dev_env: Manifest.toml of ", APP_ROOT, " takes ", join(first.(checkout_packages(core)), ", "), " from ", core)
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
