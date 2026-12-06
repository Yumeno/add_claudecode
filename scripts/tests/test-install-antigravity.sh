#!/usr/bin/env bash
# Installer test (antigravity). test-install-gemini.sh / test-install-antigravity.sh are the same with other constants.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
TARGET=antigravity
DEFAULT_REL=.gemini/antigravity-cli
INSTALL="$HERE/../install-for-$TARGET.sh"
REPO="$(cd "$HERE/../.." && pwd -P)"
SOURCE="$REPO/.agents/skills"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/add_claudecode_install.XXXXXX")"
DEST="$ROOT/install root"
trap 'chmod -R u+w "$ROOT" 2>/dev/null || true; rm -rf "$ROOT"' EXIT
names=(ask-claude ask-claude-with-context set-claude-model list-claude-models claude-implement)
passed=0; failed=0; skipped=0
check() { local case_name="$1" code; shift; if "$@"; then printf 'PASS: %s\n' "$case_name"; passed=$((passed+1)); else code=$?; if [[ $code -eq 2 ]]; then printf 'SKIP: %s\n' "$case_name"; skipped=$((skipped+1)); else printf 'FAIL: %s\n' "$case_name"; failed=$((failed+1)); fi; fi; }
run() { bash "$INSTALL" "$DEST" >/dev/null; }

t_install() { run && for n in "${names[@]}"; do [[ -f "$DEST/skills/$n/SKILL.md" ]] || return 1; done; }
t_same_as_source() { for n in "${names[@]}"; do diff -r "$SOURCE/$n" "$DEST/skills/$n" >/dev/null || return 1; done; }
t_only_managed() { local d; for d in "$DEST/skills"/*; do local b; b="$(basename "$d")"; local ok=0 n; for n in "${names[@]}"; do [[ "$b" == "$n" ]] && ok=1; done; [[ $ok -eq 1 ]] || return 1; done; }
t_not_in_root() { [[ ! -e "$DEST/scripts" ]]; }
t_preserve() { mkdir -p "$DEST/skills/unrelated" "$DEST/skills/ask-claude"; : >"$DEST/skills/unrelated/keep.txt"; : >"$DEST/skills/ask-claude/stale.txt"; run && [[ -f "$DEST/skills/unrelated/keep.txt" && ! -e "$DEST/skills/ask-claude/stale.txt" ]]; }
t_idempotent() { run && run && mkdir -p "$DEST/skills/ask-claude.new" && : >"$DEST/skills/ask-claude.new/leftover.txt" && run && [[ ! -e "$DEST/skills/ask-claude.new" ]]; }
t_stale_old() { run && mv "$DEST/skills/ask-claude" "$DEST/skills/ask-claude.old" && run && [[ -f "$DEST/skills/ask-claude/SKILL.md" && ! -e "$DEST/skills/ask-claude.old" && ! -e "$DEST/skills/ask-claude.new" ]]; }
t_default_root() {
    local home="$ROOT/home"; mkdir -p "$home"
    HOME="$home" bash "$INSTALL" >/dev/null || return 1
    [[ -f "$home/$DEFAULT_REL/skills/ask-claude/SKILL.md" ]]
}
t_missing_source() {
    # Fixture repo lacking one managed skill: must fail before touching the destination.
    local fx="$ROOT/fx" dest="$ROOT/fxdest" out code
    mkdir -p "$fx/scripts" "$fx/.agents/skills" "$dest/skills/ask-claude"
    cp "$INSTALL" "$fx/scripts/"
    for n in ask-claude ask-claude-with-context set-claude-model list-claude-models; do mkdir -p "$fx/.agents/skills/$n"; : >"$fx/.agents/skills/$n/SKILL.md"; done
    : >"$dest/skills/ask-claude/previous.txt"
    out="$(bash "$fx/scripts/install-for-$TARGET.sh" "$dest" 2>&1)"; code=$?
    [[ $code -ne 0 && -f "$dest/skills/ask-claude/previous.txt" && ! -e "$dest/skills/ask-claude-with-context" ]] && grep -Fq 'Missing source skill: claude-implement' <<<"$out" || return 1
    # Missing SKILL.md in an otherwise present directory.
    mkdir -p "$fx/.agents/skills/claude-implement"
    out="$(bash "$fx/scripts/install-for-$TARGET.sh" "$dest" 2>&1)"; code=$?
    [[ $code -ne 0 ]] && grep -Fq 'Missing source skill: claude-implement' <<<"$out"
}
t_message() { local out; out="$(bash "$INSTALL" "$DEST")" && grep -Fq 'Skillをインストールしました' <<<"$out"; }
t_readonly() {
    mkdir -p "$DEST/readonly/skills/ask-claude"; : >"$DEST/readonly/skills/ask-claude/previous.txt"
    chmod 555 "$DEST/readonly/skills"
    if mkdir "$DEST/readonly/skills/.permission-probe" 2>/dev/null; then rmdir "$DEST/readonly/skills/.permission-probe"; chmod 755 "$DEST/readonly/skills"; return 2; fi
    local out code; out="$(bash "$INSTALL" "$DEST/readonly" 2>&1)"; code=$?
    chmod 755 "$DEST/readonly/skills"
    [[ $code -ne 0 && -f "$DEST/readonly/skills/ask-claude/previous.txt" ]] && grep -Eq 'Failed to (stage|retire|promote).*skill:' <<<"$out"
}
t_preserves_old_when_staging_fails() {
    run && mv "$DEST/skills/ask-claude" "$DEST/skills/ask-claude.old" && : >"$DEST/skills/ask-claude.old/recovery-sentinel.txt" || return 1
    chmod 555 "$DEST/skills"
    if mkdir "$DEST/skills/.permission-probe" 2>/dev/null; then rmdir "$DEST/skills/.permission-probe"; chmod 755 "$DEST/skills"; mv "$DEST/skills/ask-claude.old" "$DEST/skills/ask-claude"; return 2; fi
    local out code survived=0; out="$(bash "$INSTALL" "$DEST" 2>&1)"; code=$?
    chmod 755 "$DEST/skills"
    [[ -d "$DEST/skills/ask-claude.old" ]] && survived=1
    [[ -d "$DEST/skills/ask-claude.old" ]] && mv "$DEST/skills/ask-claude.old" "$DEST/skills/ask-claude"
    [[ $code -ne 0 && $survived -eq 1 ]] && grep -Fq 'Failed to stage new skill:' <<<"$out"
}
t_clean() { run; ! find "$DEST" \( -name '*.new' -o -name '*.old' -o -name '.add-claudecode-stage*' \) | grep -q .; }

check installs_managed_skills t_install
check installed_matches_source t_same_as_source
check only_managed_skills_present t_only_managed
check nothing_outside_skills_dir t_not_in_root
check preserves_unrelated_and_replaces_stale t_preserve
check idempotent_and_absorbs_new t_idempotent
check absorbs_stale_old_crash_recovery t_stale_old
check default_destination_root t_default_root
check missing_source_fails_before_touching t_missing_source
check japanese_message t_message
check preserves_old_recovery_copy_when_staging_fails t_preserves_old_when_staging_fails
check readonly_preserves_prior_content t_readonly
check cleans_artifacts t_clean
printf 'Passed: %d; Failed: %d; Skipped: %d\n' "$passed" "$failed" "$skipped"
[[ $failed -eq 0 ]]
