#!/usr/bin/env bash
# 1) Fixture-tree tests of tools/sync-skill-scripts.sh
# 2) Real-tree check (sync tool --check against this repo). This FAILS until tools/sync-skill-scripts.sh
#    has been run (the canonical scripts are the source of truth; bundles are copies).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$(cd "$HERE/../.." && pwd -P)"
SYNC="$REPO/tools/sync-skill-scripts.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/add_claudecode_bundles.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
passed=0; failed=0
check() { local case_name="$1"; shift; if "$@"; then printf 'PASS: %s\n' "$case_name"; passed=$((passed+1)); else printf 'FAIL: %s\n' "$case_name"; failed=$((failed+1)); fi; }

skills=(ask-claude ask-claude-with-context set-claude-model list-claude-models claude-implement)
canon=(claude-wrapper.sh claude-wrapper.ps1 claude-implement.sh claude-implement.ps1 claude-verify.sh claude-verify.ps1 claude-implement-safety.txt)

make_fixture() {
    FX="$TMP/fx$1"; rm -rf "$FX"
    mkdir -p "$FX/tools" "$FX/scripts"
    cp "$SYNC" "$FX/tools/"
    local f s
    for f in "${canon[@]}"; do printf 'canonical %s\r\nline2 \xe3\x81\x82\n\x00\x01' "$f" >"$FX/scripts/$f"; done
    for s in "${skills[@]}"; do mkdir -p "$FX/.agents/skills/$s"; : >"$FX/.agents/skills/$s/SKILL.md"; done
    mkdir -p "$FX/.agents/skills/ask-claude-with-context/scripts"
    printf 'local sh' >"$FX/.agents/skills/ask-claude-with-context/scripts/collect-context.sh"
    printf 'local ps1' >"$FX/.agents/skills/ask-claude-with-context/scripts/collect-context.ps1"
}
fxsync() { bash "$FX/tools/sync-skill-scripts.sh" "$@"; }
bundle() { printf '%s/.agents/skills/%s/scripts' "$FX" "$1"; }

t_check_fails_when_missing() {
    make_fixture 1
    local out; out="$(fxsync --check 2>&1)"; local code=$?
    [[ $code -eq 1 ]] && grep -Fq 'missing: .agents/skills/ask-claude/scripts/claude-wrapper.sh' <<<"$out" && grep -Fq 'missing: .agents/skills/claude-implement/scripts/claude-implement-safety.txt' <<<"$out"
}
t_check_no_change() {
    make_fixture 2
    fxsync --check >/dev/null 2>&1
    [[ ! -e "$(bundle ask-claude)" && ! -e "$(bundle claude-implement)" ]]
}
t_copy_and_check() {
    make_fixture 3
    fxsync >/dev/null || return 1
    local s f
    for s in ask-claude ask-claude-with-context set-claude-model list-claude-models; do
        for f in claude-wrapper.sh claude-wrapper.ps1; do cmp -s "$FX/scripts/$f" "$(bundle $s)/$f" || return 1; done
    done
    for f in "${canon[@]}"; do cmp -s "$FX/scripts/$f" "$(bundle claude-implement)/$f" || return 1; done
    fxsync --check >/dev/null 2>&1
}
t_bundle_map_exact() {
    make_fixture 4; fxsync >/dev/null || return 1
    [[ "$(ls "$(bundle ask-claude)" | wc -l)" -eq 2 && "$(ls "$(bundle set-claude-model)" | wc -l)" -eq 2 && "$(ls "$(bundle list-claude-models)" | wc -l)" -eq 2 ]] || return 1
    [[ "$(ls "$(bundle ask-claude-with-context)" | wc -l)" -eq 4 && "$(ls "$(bundle claude-implement)" | wc -l)" -eq 7 ]] || return 1
    [[ ! -e "$(bundle ask-claude)/claude-implement.sh" && ! -e "$(bundle claude-implement)/collect-context.sh" ]]
}
t_collect_context_untouched() {
    make_fixture 5; fxsync >/dev/null || return 1
    [[ "$(cat "$(bundle ask-claude-with-context)/collect-context.sh")" == "local sh" && "$(cat "$(bundle ask-claude-with-context)/collect-context.ps1")" == "local ps1" ]]
}
t_detects_difference() {
    make_fixture 6; fxsync >/dev/null || return 1
    printf 'tampered' >"$(bundle set-claude-model)/claude-wrapper.sh"
    local out; out="$(fxsync --check 2>&1)"; local code=$?
    [[ $code -eq 1 ]] && grep -Fq 'differs: .agents/skills/set-claude-model/scripts/claude-wrapper.sh' <<<"$out" || return 1
    [[ "$(cat "$(bundle set-claude-model)/claude-wrapper.sh")" == "tampered" ]] || return 1   # check changes nothing
    fxsync >/dev/null && fxsync --check >/dev/null 2>&1                                       # copy mode repairs
}
t_detects_extra() {
    make_fixture 7; fxsync >/dev/null || return 1
    : >"$(bundle ask-claude)/stray.txt"
    local out; out="$(fxsync --check 2>&1)"; local code=$?
    [[ $code -eq 1 ]] && grep -Fq 'unexpected: .agents/skills/ask-claude/scripts/stray.txt' <<<"$out" || return 1
    [[ -f "$(bundle ask-claude)/stray.txt" ]]   # copy mode must not delete, but reports it
    out="$(fxsync 2>&1)"; code=$?
    [[ $code -eq 1 && -f "$(bundle ask-claude)/stray.txt" ]] && grep -Fq 'unexpected:' <<<"$out"
}
t_missing_canonical() {
    make_fixture 8; rm "$FX/scripts/claude-implement-safety.txt"
    local out code
    out="$(fxsync --check 2>&1)"; code=$?
    [[ $code -eq 1 ]] && grep -Fq 'missing canonical source: scripts/claude-implement-safety.txt' <<<"$out" || return 1
    out="$(fxsync 2>&1)"; code=$?
    [[ $code -eq 1 ]] || return 1
    [[ ! -e "$(bundle ask-claude)" ]]   # nothing copied when a source is missing
}
t_bad_usage() {
    make_fixture 9
    fxsync --bogus >/dev/null 2>&1; [[ $? -eq 2 ]]
}

# ---- real tree ----
t_real_skill_md() {
    local s; for s in "${skills[@]}"; do [[ -f "$REPO/.agents/skills/$s/SKILL.md" ]] || return 1; done
}
t_real_local_helpers() {
    [[ -f "$REPO/.agents/skills/ask-claude-with-context/scripts/collect-context.sh" && -f "$REPO/.agents/skills/ask-claude-with-context/scripts/collect-context.ps1" ]]
}
t_real_in_sync() {
    local out; out="$(bash "$SYNC" --check 2>&1)" || { printf '%s\n' "$out" | sed 's/^/    /'; return 1; }
}

check fixture_check_fails_when_bundles_missing t_check_fails_when_missing
check fixture_check_changes_nothing t_check_no_change
check fixture_copy_is_byte_identical_and_check_passes t_copy_and_check
check fixture_bundle_map_is_exact t_bundle_map_exact
check fixture_collect_context_untouched t_collect_context_untouched
check fixture_check_detects_difference_and_copy_repairs t_detects_difference
check fixture_extra_file_reported_and_not_deleted t_detects_extra
check fixture_missing_canonical_source_is_error t_missing_canonical
check fixture_bad_usage_exits_2 t_bad_usage
check real_skill_md_present t_real_skill_md
check real_collect_context_present t_real_local_helpers
check real_bundles_in_sync_with_scripts t_real_in_sync
printf 'Passed: %d; Failed: %d\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
