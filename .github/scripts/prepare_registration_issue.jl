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

# file: .github/scripts/prepare_registration_issue.jl
# purpose: the title and body of the "JuliaRegistrator register" issue of the
#          workflow "Request Julia Registration"
#          (.github/workflows/request_registration.yml). The version is the
#          one of Project.toml; it must not be tagged yet and must follow the
#          latest registered version. The release notes come from the
#          workflow input (environment variable RELEASE_NOTES).

using TOML
using Downloads

const REPO_ROOT = normpath(joinpath(@__DIR__, "..", ".."))
const REGISTRY_VERSIONS_URL = "https://raw.githubusercontent.com/JuliaRegistries/General/master/S/SparlectraApp/Versions.toml"
const TITLE_FILE = joinpath(REPO_ROOT, "release_issue_title.txt")
const BODY_FILE = joinpath(REPO_ROOT, "release_issue_body.txt")

# the latest registered version, or nothing before the first registration or
# when the lookup fails (a network failure must not block the request)
function latest_registered_version()::Union{VersionNumber,Nothing}
  try
    buf = IOBuffer()
    Downloads.download(REGISTRY_VERSIONS_URL, buf)
    return maximum(VersionNumber.(collect(keys(TOML.parse(String(take!(buf)))))))
  catch err
    # expected failures: 404 before the first registration, a network error
    err isa Downloads.RequestError || err isa TOML.ParserError || rethrow()
    println("::warning::Could not read the registered versions ($(sprint(showerror, err))); skipping the sequential-version check.")
    return nothing
  end
end

# RegistryCI's sequential version guideline: latest + 1 in patch, minor or major
function is_sequential_successor(latest::VersionNumber, next::VersionNumber)::Bool
  return next == VersionNumber(latest.major, latest.minor, latest.patch + 1) || next == VersionNumber(latest.major, latest.minor + 1, 0) || next == VersionNumber(latest.major + 1, 0, 0)
end

function main()
  version = VersionNumber(TOML.parsefile(joinpath(REPO_ROOT, "Project.toml"))["version"])
  tags = Set(readlines(`git -C $REPO_ROOT tag`))
  "v$(version)" in tags && error("v$(version) is tagged already; raise the version in Project.toml first.")
  notes = strip(get(ENV, "RELEASE_NOTES", ""))
  isempty(notes) && error("the release notes are empty (workflow input notes)")
  latest = latest_registered_version()
  if latest !== nothing
    version <= latest && error("Version $(version) is not newer than the latest registered version $(latest).")
    is_sequential_successor(latest, version) || println("::warning::Version $(version) skips ahead of $(latest); AutoMerge will block the registry PR until `[merge approved]` is commented there.")
    # from 1.0 on the major bump is breaking; AutoMerge merges it only when
    # the notes say "breaking" or "changelog"
    if version.major > latest.major && !occursin(r"breaking|changelog"i, notes)
      notes *= "\n\n## Breaking changes\n\nVersion $(version) follows $(latest) with a new major version, so this release is breaking."
    end
  end
  title = "JuliaRegistrator register v$(version)"
  body = """
  @JuliaRegistrator register

  Release notes:

  ## Version $(version)

  $(notes)
  """
  write(TITLE_FILE, title)
  write(BODY_FILE, body)
  println("Prepared the registration issue for v$(version): \"", title, "\"")
  return nothing
end

if abspath(PROGRAM_FILE) == @__FILE__
  Base.invokelatest(main)
end
