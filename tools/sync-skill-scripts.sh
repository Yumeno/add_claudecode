#!/usr/bin/env bash
# Sync canonical scripts/ files into each skill's bundled scripts/ directory.
#   sync-skill-scripts.sh           copy (byte-identical)
#   sync-skill-scripts.sh --check   change nothing; exit 1 if anything is missing/differs/unexpected
set -euo pipefail

check=0
if [[ "${1:-}" == "--check" && $# -eq 1 ]]; then
    check=1
elif [[ $# -gt 0 ]]; then
    printf 'usage: %s [--check]\n' "$0" >&2
    exit 2
fi

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$tool_dir/.." && pwd -P)"
source_dir="$repo_root/scripts"
skills_dir="$repo_root/.agents/skills"

wrapper=(claude-wrapper.sh claude-wrapper.ps1)
implement=(claude-implement.sh claude-implement.ps1 claude-verify.sh claude-verify.ps1 claude-wrapper.sh claude-wrapper.ps1 claude-implement-safety.txt)

bundle_files() {
    case "$1" in
        claude-implement) printf '%s\n' "${implement[@]}" ;;
        *) printf '%s\n' "${wrapper[@]}" ;;
    esac
}
skills=(ask-claude ask-claude-with-context set-claude-model list-claude-models claude-implement)

# A missing canonical source is an error in both modes.
errors=0
for name in "${implement[@]}"; do
    if [[ ! -f "$source_dir/$name" ]]; then
        printf 'missing canonical source: scripts/%s\n' "$name" >&2
        errors=1
    fi
done
[[ "$errors" -eq 0 ]] || exit 1

problems=0
for skill in "${skills[@]}"; do
    target_dir="$skills_dir/$skill/scripts"
    mapfile -t expected < <(bundle_files "$skill")
    if [[ "$check" -eq 0 ]]; then
        [[ -d "$skills_dir/$skill" ]] || { printf 'missing skill directory: .agents/skills/%s\n' "$skill" >&2; problems=1; continue; }
        mkdir -p -- "$target_dir"
        for name in "${expected[@]}"; do
            cp -- "$source_dir/$name" "$target_dir/$name"
        done
    else
        for name in "${expected[@]}"; do
            if [[ ! -f "$target_dir/$name" ]]; then
                printf 'missing: .agents/skills/%s/scripts/%s\n' "$skill" "$name" >&2
                problems=1
            elif ! cmp -s -- "$source_dir/$name" "$target_dir/$name"; then
                printf 'differs: .agents/skills/%s/scripts/%s\n' "$skill" "$name" >&2
                problems=1
            fi
        done
    fi
    # Unexpected extra files (collect-context.* is skill-local and allowed).
    extras=0
    if [[ -d "$target_dir" ]]; then
        for existing in "$target_dir"/* "$target_dir"/.[!.]*; do
            [[ -e "$existing" ]] || continue
            base="$(basename -- "$existing")"
            found=0
            for name in "${expected[@]}"; do [[ "$base" == "$name" ]] && found=1; done
            [[ "$base" == collect-context.* ]] && found=1
            if [[ "$found" -eq 0 ]]; then
                printf 'unexpected: .agents/skills/%s/scripts/%s\n' "$skill" "$base" >&2
                extras=1
            fi
        done
    fi
    [[ "$extras" -eq 0 ]] || problems=1
done

if [[ "$check" -eq 1 ]]; then
    [[ "$problems" -eq 0 ]] || exit 1
    printf 'skill bundled scripts are in sync\n'
else
    [[ "$problems" -eq 0 ]] || exit 1
    printf 'skill bundled scripts synced\n'
fi
