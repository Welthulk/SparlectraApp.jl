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

# file: test/test_repository_hygiene.jl
# purpose: checks of the package tree that came from the repository hygiene
#          group of Sparlectra when the application moved into its own
#          repository: every file the Web UI serves is tracked, the Web UI
#          reaches the solver only through the service layer, every source
#          file is on exactly one reference page of the Sparlectra
#          documentation (or on the exclusion list below), and every
#          docstring sits on its definition (the parser check of the
#          Sparlectra suite, test/test_docstrings.jl, applied to src/).
using Sparlectra
using SparlectraApp
using Test

const _APP_HYGIENE_ROOT = normpath(pkgdir(SparlectraApp))

# Source files that deliberately appear on no reference page: the Web UI
# server and the build tools have no pages of their own; their exported entry
# points render on reference_api.md (Application entry points section).
const _APP_REFERENCE_PAGE_EXCLUDED_SRC = Set([
  "src/precompile.jl",
  "src/SparlectraApp.jl",
  "src/sysimage_builder.jl",
  "src/webui/docs.jl",
  "src/webui/forms.jl",
  "src/webui/handlers.jl",
  "src/webui/help_excerpts.jl",  # generated from docs/src by tools/generate_webui_help_excerpts.jl
  "src/webui/help_math.jl",
  "src/webui/line_diagram.jl",
  "src/webui/operations.jl",
  "src/webui/options.jl",
  "src/webui/remote.jl",
  "src/webui/routes.jl",
  "src/webui/sysimage.jl",
  "src/webui/update.jl",
  "src/webui/views.jl",
  "src/webui/webui.jl",
])

# the files of this package below `dirs`: tracked by git in a checkout, the
# files on disk in an installed copy (no .git there)
function _app_package_files(dirs::Vector{String})::Vector{String}
  if ispath(joinpath(_APP_HYGIENE_ROOT, ".git")) && Sys.which("git") !== nothing
    listed = chomp(read(`git -C $(_APP_HYGIENE_ROOT) ls-files $dirs`, String))
    return isempty(listed) ? String[] : String.(split(listed, "\n"))
  end
  files = String[]
  for d in dirs, (root, _, names) in walkdir(joinpath(_APP_HYGIENE_ROOT, d)), name in names
    push!(files, replace(relpath(joinpath(root, name), _APP_HYGIENE_ROOT), '\\' => '/'))
  end
  return files
end

# Every source file of this package named in the Pages list of an @autodocs
# block with Modules = [SparlectraApp] on a reference page of the Sparlectra
# documentation, mapped to the pages naming it (a page lists each file in its
# Public API and its Internals block, deduplicated per file)
function _app_reference_page_entries(docs_src::AbstractString)::Dict{String,Vector{String}}
  out = Dict{String,Vector{String}}()
  for name in sort!(filter(n -> startswith(n, "reference_") && endswith(n, ".md"), readdir(docs_src)))
    # CRLF-normalized, as in the Sparlectra suite (Windows checkout with autocrlf)
    text = replace(read(joinpath(docs_src, name), String), "\r\n" => "\n")
    for block in eachmatch(r"```@autodocs\n(.*?)```"s, text)
      body = block.captures[1]
      occursin(r"^Modules\s*=\s*\[SparlectraApp\]"m, body) || continue
      for m in eachmatch(r"^\s*\"(src/[^\"]+\.jl)\",$"m, body)
        pages = get!(out, String(m.captures[1]), String[])
        name in pages || push!(pages, name)
      end
    end
  end
  return out
end

function _app_reference_page_coverage_violations(docs_src::AbstractString)::Vector{String}
  entries = _app_reference_page_entries(docs_src)
  tracked = filter(f -> endswith(f, ".jl"), _app_package_files(["src"]))
  violations = String[]
  for rel in tracked
    listed = get(entries, rel, String[])
    excluded = rel in _APP_REFERENCE_PAGE_EXCLUDED_SRC
    if excluded && !isempty(listed)
      push!(violations, "$(rel): excluded from reference pages but listed on $(join(listed, ", "))")
    elseif !excluded && isempty(listed)
      push!(violations, "$(rel): on no reference page and not on the exclusion list")
    elseif length(listed) > 1
      push!(violations, "$(rel): listed on more than one reference page ($(join(listed, ", ")))")
    end
  end
  for rel in sort!(collect(keys(entries)))
    rel in tracked || push!(violations, "$(rel): reference page entry has no source file in SparlectraApp")
  end
  for rel in sort!(collect(_APP_REFERENCE_PAGE_EXCLUDED_SRC))
    rel in tracked || push!(violations, "$(rel): exclusion list entry has no source file")
  end
  return violations
end

function run_repository_hygiene_tests()
  @testset "package hygiene" begin
    # every file the Web UI serves from its static directory is tracked: an
    # asset that exists only on the machine it was created on (an ignore
    # rule catches it without a word) is served here and answers 404 on
    # every other checkout
    @testset "Web UI static files are tracked" begin (function ()
      static_rel = "src/webui/static"
      static_tracked = _app_package_files([static_rel])
      static_missing = String[string(static_rel, "/", name) for name in readdir(joinpath(_APP_HYGIENE_ROOT, static_rel)) if !(string(static_rel, "/", name) in static_tracked)]
      isempty(static_missing) || println("      Web UI static files that are not tracked (check .gitignore): ", join(static_missing, ", "))
      @test isempty(static_missing)
    end)() end
    # layering: the Web UI reaches the solver only through the service
    # layer, so no file under src/webui calls a power-flow entry point
    @testset "Web UI layering" begin (function ()
      webui_src = filter(f -> endswith(f, ".jl"), _app_package_files(["src/webui"]))
      solver_calls = ["run" * "pf!", "run" * "pf_rectangular!", "run_complex_nr_" * "rectangular"]
      layering = String[f for f in webui_src if any(name -> occursin(name, read(joinpath(_APP_HYGIENE_ROOT, f), String)), solver_calls)]
      @test isempty(layering)
    end)() end
    # the reference pages of the application are part of the Sparlectra
    # documentation (docs/src of the Sparlectra package this suite loads)
    @testset "reference page coverage" begin (function ()
      docs_src = joinpath(pkgdir(Sparlectra), "docs", "src")
      coverage = _app_reference_page_coverage_violations(docs_src)
      isempty(coverage) || println("      reference page coverage violated:\n        ", join(coverage, "\n        "))
      @test isempty(coverage)
    end)() end
    # the parser check of the Sparlectra suite, on the sources of this package
    @testset "docstrings sit on their definitions" begin (function ()
      checker = Module(:AppDocstringCheck)
      Core.eval(checker, :(using Test))
      Base.include(checker, joinpath(pkgdir(Sparlectra), "test", "test_docstrings.jl"))
      violations = Base.invokelatest(Base.invokelatest(getfield, checker, :docstring_violations), _APP_HYGIENE_ROOT; dirs = ["src"])
      isempty(violations) || println("      detached or misplaced docstrings:\n        ", join(violations, "\n        "))
      @test isempty(violations)
    end)() end
  end
  return true
end
