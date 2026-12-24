# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz

# file: src/api/switch_memory.jl
# purpose: what the Web UI keeps in memory between two runs of one case, so
#          that a switch operated on the line diagram is computed without
#          reading the files again and without solving the AC islands it
#          does not touch.

struct _SwitchMemory
  case_path::String
  documents::DocumentCache
  islands::IslandMemory
end

# One case at a time, the one computed or drawn last: a large delivery takes
# a lot of memory. Only the Web UI server switches it on; a script that runs
# many cases would hold a case it never asks for again.
const _SWITCH_MEMORY_ON = Ref(false)
const _SWITCH_MEMORY = Ref{Union{Nothing,_SwitchMemory}}(nothing)
const _SWITCH_MEMORY_LOCK = ReentrantLock()

# the memory for a run or the diagram of this case; nothing when it is off or
# the case has no line diagram (then nobody operates switches). A run of
# another case drops what was kept.
function _switch_memory(case_path::AbstractString)::Union{Nothing,_SwitchMemory}
  _SWITCH_MEMORY_ON[] || return nothing
  path = abspath(String(case_path))
  wanted = _webui_case_has_layout(path)
  return lock(_SWITCH_MEMORY_LOCK) do
    kept = _SWITCH_MEMORY[]
    kept !== nothing && kept.case_path == path && wanted && return kept
    _SWITCH_MEMORY[] = wanted ? _SwitchMemory(path, DocumentCache(), IslandMemory()) : nothing
  end
end

_with_kept_documents(f, ::Nothing) = f()
_with_kept_documents(f, memory::_SwitchMemory) = with_document_cache(f, memory.documents)
_with_kept_islands(f, ::Nothing) = f()
_with_kept_islands(f, memory::_SwitchMemory) = with_island_memory(f, memory.islands)

# the line of run.log on islands taken over from the previous run
_write_kept_islands(::IO, ::Nothing) = nothing
function _write_kept_islands(io::IO, memory::_SwitchMemory)
  memory.islands.reused > 0 && println(io, "AC islands: ", memory.islands.reused, " unchanged since the previous run and taken over, ", memory.islands.solved, " solved")
  return nothing
end
