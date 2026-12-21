#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz
#
# file: start_webui.sh
# purpose: start the Sparlectra Web UI from this checkout (Linux/macOS).
#          Requires an installed Julia; if none is found, this script points
#          at tools/install_webui.sh, which installs Julia and fetches the latest
#          tagged SparlectraApp release before starting the Web UI.
#          The sysimage decision (check, offer to build, relaunch through the
#          image) lives in start_webui.jl so that Linux, macOS and Windows go
#          through the same code; this script only launches Julia.

set -e
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

if ! command -v julia >/dev/null 2>&1; then
  echo "Julia is not installed (no 'julia' on PATH)."
  echo "Run   $DIR/tools/install_webui.sh   instead:"
  echo "it installs Julia (via juliaup), fetches the latest tagged SparlectraApp release, and starts the Web UI."
  exit 1
fi

# A fresh checkout has no Manifest.toml yet: start_webui.jl resolves and
# compiles the environment on its own and says so.

# Multi-core by default: the threaded surfaces (island solves, short-circuit
# sweeps, N-1 batches) need Julia THREADS, which are fixed at process start.
# "auto" uses all cores of this machine; an explicit user setting wins.
if [ -z "${JULIA_NUM_THREADS:-}" ]; then
  export JULIA_NUM_THREADS=auto
fi

# No startup file. The Web UI is a server process, not a REPL, and a personal
# startup.jl usually loads Revise: measured on the Sparlectra sysimage, loading
# Revise INVALIDATES 1530 precompiled method instances of that image, which are
# then inferred again on first use. That is the "still slow with the image"
# report, and it was paid twice, because the launcher and the
# relaunched child both read the file. Set SPARLECTRA_STARTUP_FILE=yes to get
# the old behavior back.
: "${SPARLECTRA_STARTUP_FILE:=no}"
export SPARLECTRA_STARTUP_FILE

# start_webui.jl checks for a usable sysimage, offers to build one when it is
# missing or outdated, and relaunches itself through the image. Arguments are
# passed on: --rebuild-sysimage forces a fresh build, --no-sysimage skips it,
# --remote starts the remote mode (no browser here, see the Web UI docs).
exec julia --startup-file="$SPARLECTRA_STARTUP_FILE" --project="$DIR" "$DIR/start_webui.jl" "$@"
