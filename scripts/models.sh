#!/usr/bin/env bash
#
# Manages DepthCam's Core ML models from the command line, in the same folder the app uses:
#   ~/Library/Application Support/DepthCam/Models/<owner>__<repo>/<revision>/<package>
#
#   scripts/models.sh list                      packages available on Hugging Face
#   scripts/models.sh download PACKAGE...       download packages (names as `list` prints them)
#   scripts/models.sh installed                 installed packages
#   scripts/models.sh remove PACKAGE...         delete installed packages (and their compiled copies)
#   scripts/models.sh export MODEL [SIZE...]    export a package yourself from Apple's PyTorch weights (needs uv);
#                                               MODEL is depthpro2-s|b|l|h, SIZE is HxW (default 480x854);
#                                               `export fov` exports the field-of-view package
#
# Options (before the command):
#   --repo OWNER/NAME     Hugging Face repository (default apple/DepthPro2-coreml)
#   --revision REV        branch, tag or commit (default main)
#   --window N            temporal window for export (default 4)
#
# A token from $HF_TOKEN or ~/.cache/huggingface/token is sent when present.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
models="$HOME/Library/Application Support/DepthCam/Models"
hf_repo="apple/DepthPro2-coreml"
revision="main"
window=4
upstream_url="https://github.com/apple-aiml-research/ml-depth-pro-2"

usage() { sed -n '2,22p' "${BASH_SOURCE[0]}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo) hf_repo="$2"; shift 2 ;;
        --revision) revision="$2"; shift 2 ;;
        --window) window="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) break ;;
    esac
done
[[ $# -gt 0 ]] || { usage; exit 2; }
command="$1"; shift

auth=()
token="${HF_TOKEN:-${HUGGING_FACE_HUB_TOKEN:-}}"
if [[ -z "$token" && -f "${HF_HOME:-$HOME/.cache/huggingface}/token" ]]; then
    token="$(tr -d '[:space:]' < "${HF_HOME:-$HOME/.cache/huggingface}/token")"
fi
[[ -n "$token" ]] && auth=(-H "Authorization: Bearer $token")

install_folder="$models/${hf_repo//\//__}/${revision//\//_}"

# Prints "<package path>\t<size>\t<file path>\t<file size>" for every file of every package in the repository.
list_files() {
    local url="https://huggingface.co/api/models/$hf_repo/tree/$revision?recursive=true"
    local json
    json="$(curl -fsSL ${auth[@]+"${auth[@]}"} "$url")" || { echo "models: cannot list $hf_repo at $revision" >&2; exit 1; }
    /usr/bin/python3 -I -c '
import json, sys
packages = {}
for entry in json.load(sys.stdin):
    if entry.get("type") != "file":
        continue
    path = entry["path"]
    size = (entry.get("lfs") or {}).get("size") or entry.get("size") or 0
    parts = path.split("/")
    roots = [i for i, p in enumerate(parts[:-1]) if p.endswith((".mlpackage", ".mlmodelc"))]
    if roots:
        root = "/".join(parts[: roots[0] + 1])
    elif path.endswith((".mlpackage.zip", ".mlmodelc.zip")):
        root = path
    else:
        continue
    packages.setdefault(root, []).append((path, size))
for root, files in sorted(packages.items()):
    total = sum(size for _, size in files)
    for path, size in files:
        print(f"{root}\t{total}\t{path}\t{size}")
' <<< "$json"
}

human() { awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u); i = 1; while (b >= 1000 && i < 5) { b /= 1000; i++ } printf "%.1f %s", b, u[i] }'; }

case "$command" in
    list)
        echo "Packages in $hf_repo at $revision:"
        list_files | awk -F'\t' '!seen[$1]++ { print $1 "\t" $2 }' | while IFS=$'\t' read -r root total; do
            name="${root##*/}"; installed=""
            [[ -e "$install_folder/${name%.zip}" ]] && installed="  [installed]"
            printf '  %-40s %10s%s\n' "$name" "$(human "$total")" "$installed"
        done
        ;;

    download)
        [[ $# -gt 0 ]] || { echo "models: name the packages to download (see: scripts/models.sh list)" >&2; exit 2; }
        files="$(list_files)"
        for wanted in "$@"; do
            matches="$(awk -F'\t' -v w="$wanted" '{ n = $1; sub(/.*\//, "", n) } n == w || n == w ".mlpackage" || n == w ".zip"' <<< "$files")"
            [[ -n "$matches" ]] || { echo "models: no package $wanted in $hf_repo at $revision" >&2; exit 1; }
            root="$(head -1 <<< "$matches" | cut -f1)"
            name="${root##*/}"
            parent="${root%"$name"}"
            staging="$models/.staging/$$-$name"
            rm -rf "$staging"; mkdir -p "$staging"
            echo "Downloading $name ($(human "$(head -1 <<< "$matches" | cut -f2)"))"
            while IFS=$'\t' read -r _ _ path _; do
                relative="${path#"$parent"}"
                mkdir -p "$staging/$(dirname "$relative")"
                encoded="$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$path")"
                echo "  $relative"
                curl -fL --retry 3 --progress-bar ${auth[@]+"${auth[@]}"} \
                    -o "$staging/$relative" "https://huggingface.co/$hf_repo/resolve/$revision/$encoded"
            done <<< "$matches"
            source="$staging/$name"
            if [[ "$name" == *.zip ]]; then
                ditto -x -k "$source" "$staging/unzipped"
                source="$(find "$staging/unzipped" -maxdepth 3 \( -name '*.mlpackage' -o -name '*.mlmodelc' \) -print -quit)"
                [[ -n "$source" ]] || { echo "models: $name has no package inside" >&2; exit 1; }
                name="${name%.zip}"
            fi
            mkdir -p "$install_folder"
            rm -rf "${install_folder:?}/$name"
            mv "$source" "$install_folder/$name"
            rm -rf "$staging"
            echo "Installed $install_folder/$name"
        done
        ;;

    installed)
        [[ -d "$models" ]] || { echo "No models installed."; exit 0; }
        find "$models" -not -path '*/.staging/*' \( -name '*.mlpackage' -o -name '*.mlmodelc' \) -prune -print | sort |
            while read -r package; do
                printf '  %-40s %10s  %s\n' "${package##*/}" "$(du -sh "$package" | cut -f1)" "${package#"$models/"}"
            done
        ;;

    remove)
        [[ $# -gt 0 ]] || { echo "models: name the packages to remove" >&2; exit 2; }
        for wanted in "$@"; do
            found=0
            while IFS= read -r package; do
                [[ -n "$package" ]] || continue
                echo "Removing ${package#"$models/"}"
                rm -rf "$package"; found=1
            done < <(find "$models" \( -name "$wanted" -o -name "$wanted.mlpackage" \) -prune -print 2>/dev/null)
            [[ $found == 1 ]] || echo "models: $wanted is not installed" >&2
        done
        echo "Compiled copies are in ~/Library/Caches/DepthCam/Compiled; the app clears stale ones itself."
        ;;

    export)
        [[ $# -gt 0 ]] || { echo "models: export depthpro2-s|depthpro2-b|depthpro2-l|depthpro2-h|fov [HxW...]" >&2; exit 2; }
        command -v uv >/dev/null || { echo "models: export needs uv: https://docs.astral.sh/uv/" >&2; exit 1; }
        upstream="$repo_root/.upstream/ml-depth-pro-2"
        if [[ ! -d "$upstream/.git" ]]; then
            git clone --depth 1 "$upstream_url" "$upstream"
        fi
        output="$models/Exported"
        mkdir -p "$output"
        model="$1"; shift
        cd "$upstream"
        if [[ "$model" == fov ]]; then
            uv run --extra coreml python -m demo.export fov -o "$output"
        else
            sizes=()
            for size in "${@:-480x854}"; do sizes+=(-s "$size"); done
            uv run --extra coreml python -m demo.export stream -m "$model" -w "$window" "${sizes[@]}" -o "$output"
        fi
        echo "Exported to $output; the app lists it after Rescan (or a restart)."
        ;;

    *) usage; exit 2 ;;
esac
