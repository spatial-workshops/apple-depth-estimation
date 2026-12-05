#!/usr/bin/env bash
#
# Builds DepthCam and starts it.
#
#   scripts/run.sh                 build (release) and run in this terminal, with its log here; ctrl-C quits
#   scripts/run.sh --open          build and open the app with Launch Services, like a double click
#   scripts/run.sh --debug         debug build
#   scripts/run.sh --no-build      run the existing build/DepthCam.app
#
# The first start asks for camera access: for the terminal when run in it, for DepthCam with --open.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_arguments=()
mode=foreground
build=1
for argument in "$@"; do
    case "$argument" in
        --open) mode=open ;;
        --debug) build_arguments+=(--debug) ;;
        --no-build) build=0 ;;
        -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "run: unknown option $argument" >&2; exit 2 ;;
    esac
done

if [[ $build == 1 ]]; then
    "$repo/scripts/build.sh" "${build_arguments[@]+"${build_arguments[@]}"}"
fi

app="$repo/build/DepthCam.app"
if [[ ! -d "$app" ]]; then
    echo "run: $app is missing; run scripts/build.sh first" >&2
    exit 1
fi

if [[ $mode == open ]]; then
    open "$app"
else
    exec "$app/Contents/MacOS/DepthCam"
fi
