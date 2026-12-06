#!/usr/bin/env bash
# Tests for claude-implement.sh with the fake claude CLI only (the real CLI is never called).
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TESTDIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
IMPL="$ROOT/claude-implement.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/claude_impl_test_XXXXXX")
trap 'rm -rf "$TMP"' EXIT
REAL_GIT=$(command -v git)
mkdir -p "$TMP/bin"
cp "$TESTDIR/fake-claude.sh" "$TMP/bin/claude"
chmod +x "$TMP/bin/claude"
# git shim: logs every call after the fake started (FAKE_MARK_FILE), then runs the real git
cat > "$TMP/bin/git" <<EOF
#!/usr/bin/env bash
[[ -z "\${FAKE_MARK_FILE:-}" ]] || printf 'git %s\n' "\$*" >> "\$FAKE_MARK_FILE"
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$TMP/bin/git"
export PATH="$TMP/bin:$PATH"
export FAKE_ARGS="$TMP/args.txt" FAKE_STDIN="$TMP/stdin.txt" FAKE_CWD="$TMP/cwd.txt" FAKE_ENV="$TMP/env.txt"
export FAKE_SETTINGS="$TMP/settings.txt" FAKE_MARK_FILE="$TMP/mark.txt"
export CLAUDE_WRAPPER_CONFIG="$TMP/no-such.conf"
unset CLAUDE_ALLOW_DANGEROUS CLAUDE_WRAPPER_JSON_TOOL CLAUDE_WRAPPER_MODEL FAKE_WRITE_FILES FAKE_APPEND_FILES FAKE_DIR_PATHS
export FAKE_MODE=success
REPO="$TMP/repo"
SPEC="$TMP/spec.txt"
SESSION="$TMP/sess/session.dat"
mkdir -p "$TMP/sess"
printf 'READMEを作成する' > "$SPEC"
passed=0 failed=0

new_repo() {
  rm -rf "$REPO" "$TMP/sess"; mkdir -p "$REPO" "$TMP/sess"
  "$REAL_GIT" -C "$REPO" init -q
  "$REAL_GIT" -C "$REPO" config user.email test@example.invalid
  "$REAL_GIT" -C "$REPO" config user.name Test
  printf base > "$REPO/base.txt"; printf base > "$REPO/.env.example"; printf base > "$REPO/.env.sample"
  "$REAL_GIT" -C "$REPO" add -A
  "$REAL_GIT" -C "$REPO" commit -qm base
}
run() { # run ARGS... : sets OUT ERR CODE (stdout/stderr/exit code of the helper), resets the fake's records
  rm -f "$FAKE_ARGS" "$FAKE_STDIN" "$FAKE_CWD" "$FAKE_ENV" "$FAKE_SETTINGS" "$FAKE_MARK_FILE"
  CODE=0
  bash "$IMPL" "$@" >"$TMP/out.txt" 2>"$TMP/err.txt" || CODE=$?
  OUT=$(<"$TMP/out.txt"); ERR=$(<"$TMP/err.txt")
}
impl() { run --spec-file "$SPEC" --repo "$REPO" --timeout 20 "$@"; }
ok() { # ok "message" command... | ok "message" [[ simple test (no glob patterns) ]]
  local msg=$1 a rc=0; shift
  if [[ "$1" == '[[' ]]; then
    local -a t=()
    for a in "${@:2:$#-2}"; do
      case "$a" in '&&') t+=(-a) ;; '==') t+=(=) ;; *) t+=("$a") ;; esac
    done
    test "${t[@]}" || rc=$?
  else
    "$@" || rc=$?
  fi
  if (( rc )); then printf '  assert failed: %s\n' "$msg"; printf '  code=%s\n  out=%s\n  err=%s\n' "$CODE" "$OUT" "$ERR"; return 1; fi
}
has() { [[ "$1" == *"$2"* ]]; }
nothas() { [[ "$1" != *"$2"* ]]; }
code_is() { [[ "$CODE" -eq "$1" ]]; }
fake_ran() { [[ -e "$FAKE_ARGS" ]]; }
fake_not_ran() { [[ ! -e "$FAKE_ARGS" ]]; }
argv_has() { grep -Fqx -- "$1" "$FAKE_ARGS"; }
file_has() { grep -Fq -- "$2" "$1"; }
clean_repo() { [[ -z "$("$REAL_GIT" -C "$REPO" status --porcelain=v1 --untracked-files=all)" ]]; }
git_calls_after_fake() { sed -n '/^CLAUDE-RAN$/,$p' "$FAKE_MARK_FILE" | grep -c '^git ' || true; }
nothing_created() { [[ ! -e "$SESSION" && ! -e "$SESSION.snapshot" && ! -e "$SESSION.lock" ]]; }
b64e() { printf '%s' "$1" | base64 | tr -d '\r\n'; }

t() { # t NAME FUNCTION
  local name=$1 fn=$2
  if "$fn"; then printf 'PASS %s\n' "$name"; passed=$((passed + 1)); else printf 'FAIL %s\n' "$name"; failed=$((failed + 1)); fi
}

# ------------------------------------------------------------------ basics
t_happy() {
  new_repo; impl
  ok 'exit 0' code_is 0 || return 1
  ok 'fake response streamed' has "$OUT" 'fake response' || return 1
  ok 'verify ran' has "$OUT" '[CLAUDE_VERIFY_OK] no unapproved changes' || return 1
  for a in --safe-mode --restricted --permission-mode acceptEdits --permission-prompts none 'Read,Edit,Write,Glob,Grep' --no-session-persistence; do
    ok "argv $a" argv_has "$a" || return 1
  done
  ok 'safety text' file_has "$FAKE_STDIN" '次の安全制約を必ず守ってください' || return 1
  ok 'spec on stdin' file_has "$FAKE_STDIN" 'READMEを作成する' || return 1
  ok 'separator' file_has "$FAKE_STDIN" '---' || return 1
  ok 'no addendum' nothas "$(<"$FAKE_STDIN")" '実行許可の追記' || return 1
  ok 'deny list present' file_has "$FAKE_SETTINGS" 'Read(**/.env)' || return 1
  ok 'allow list empty' file_has "$FAKE_SETTINGS" '"allow":[]' || return 1
  ok 'key not inherited' file_has "$FAKE_ENV" 'absent' || return 1
  ok 'cwd is the repo root' [[ "$("$REAL_GIT" -C "$(<"$FAKE_CWD")" rev-parse --show-toplevel)" == "$("$REAL_GIT" -C "$REPO" rev-parse --show-toplevel)" ]] || return 1
  ok 'no session output' nothas "$OUT" '[CLAUDE_SESSION]' || return 1
}
t_instruction_layout() {
  new_repo; impl
  local stdin; stdin=$(<"$FAKE_STDIN")
  local safety; safety=$(<"$ROOT/claude-implement-safety.txt")
  ok 'stdin = safety + separator + spec' [[ "$stdin" == "$safety"$'\n\n\n---\n\n'"READMEを作成する" ]]   # $(<file) drops the safety file's final newline
}
t_model() {
  new_repo; impl --model claude-test-1
  ok 'exit 0' code_is 0 || return 1
  ok 'model passed' argv_has claude-test-1 || return 1
  impl --model 'bad name'
  ok 'unsafe model rejected' code_is 1 || return 1
  ok 'fake not run' fake_not_ran
}
t_dirty() {
  new_repo; printf dirty > "$REPO/dirty.txt"; impl
  ok 'exit 1' code_is 1 || return 1
  ok 'sentinel' has "$OUT" '[CLAUDE_IMPLEMENT_ERROR]' || return 1
  ok 'message' has "$ERR" 'not clean' || return 1
  ok 'fake not run' fake_not_ran
}
t_arg_errors() {
  new_repo
  run --repo "$REPO"; ok 'spec required' code_is 1 || return 1
  run --spec-file "$SPEC"; ok 'repo required' code_is 1 || return 1
  run --spec-file "$SPEC" --repo "$REPO" --bogus; ok 'unknown option' code_is 1 || return 1
  impl --timeout 0; ok 'timeout' code_is 1 || return 1
  impl --max-budget-usd 0; ok 'budget zero' code_is 1 || return 1
  impl --max-budget-usd abc; ok 'budget nan' code_is 1 || return 1
  run --spec-file "$TMP/nope" --repo "$REPO"; ok 'missing spec' code_is 1 || return 1
  mkdir "$REPO/sub"; printf x > "$REPO/sub/f"
  rm -rf "$REPO/sub"
  mkdir -p "$TMP/notrepo"; run --spec-file "$SPEC" --repo "$TMP/notrepo"; ok 'not a repo' code_is 1 || return 1
  ok 'fake never ran' fake_not_ran
}
t_subdir_rejected() {
  new_repo; mkdir "$REPO/sub"; printf x > "$REPO/sub/f"; "$REAL_GIT" -C "$REPO" add -A; "$REAL_GIT" -C "$REPO" commit -qm sub
  run --spec-file "$SPEC" --repo "$REPO/sub"
  ok 'exit 1' code_is 1 || return 1
  ok 'message' has "$ERR" 'repository root' || return 1
  ok 'fake not run' fake_not_ran
}
t_default_budget_timeout() {
  new_repo; impl
  # defaults reach the wrapper as the claude flag: budget 1.00
  grep -Fx -A1 -- '--max-budget-usd' "$FAKE_ARGS" | grep -Fqx '1.00' || { echo '  default budget not 1.00'; return 1; }
}

# ------------------------------------------------------------------ --repo-file
t_repo_file() {
  new_repo
  printf '%s\n' "$REPO" > "$TMP/repo.txt"
  run --spec-file "$SPEC" --repo-file "$TMP/repo.txt" --timeout 20
  ok 'repo-file works' code_is 0 || return 1
  run --spec-file "$SPEC" --repo "$REPO" --repo-file "$TMP/repo.txt"
  ok 'mutually exclusive' code_is 1 || return 1
  ok 'message' has "$ERR" 'mutually exclusive' || return 1
  run --spec-file "$SPEC" --repo-file "$TMP/missing.txt"
  ok 'missing repo-file' code_is 1 || return 1
  : > "$TMP/empty.txt"
  run --spec-file "$SPEC" --repo-file "$TMP/empty.txt"
  ok 'empty repo-file' code_is 1 || return 1
  printf '\xff\xfe\xfa' > "$TMP/bad.txt"
  run --spec-file "$SPEC" --repo-file "$TMP/bad.txt"
  ok 'invalid utf-8 repo-file' code_is 1 || return 1
  ok 'utf-8 message' has "$ERR" 'UTF-8' || return 1
  ok 'fake not run after failures' fake_not_ran
}
t_unicode_repo_path() {
  new_repo
  local uni="$TMP/日本語 repo"
  rm -rf "$uni"; mv "$REPO" "$uni"
  printf '%s' "$uni" > "$TMP/uni.txt"
  run --spec-file "$SPEC" --repo-file "$TMP/uni.txt" --timeout 20
  local rc=$CODE
  mv "$uni" "$REPO"
  CODE=$rc
  ok 'unicode + space path' code_is 0
}

# ------------------------------------------------------------------ --allow
t_allow() {
  new_repo
  FAKE_MODE=edit-env-example impl
  ok 'unallowed protected change fails' code_is 1 || return 1
  ok 'violation reported' has "$OUT" '[CLAUDE_VERIFY_VIOLATION]' || return 1
  ok 'default deny list kept' file_has "$FAKE_SETTINGS" 'Read(**/.env)' || return 1
  ok 'sentinel' has "$OUT" '[CLAUDE_IMPLEMENT_ERROR]' || return 1
  "$REAL_GIT" -C "$REPO" checkout -q -- .env.example
  FAKE_MODE=edit-env-example impl --allow .env.example
  ok 'allowed change passes' code_is 0 || return 1
  ok 'allowed line' has "$OUT" '[CLAUDE_VERIFY_ALLOWED] protected change: .env.example' || return 1
  ok 'deny list empty (--no-secret-deny)' file_has "$FAKE_SETTINGS" '"deny":[]' || return 1
  ok 'stderr note' has "$ERR" '--allow given' || return 1
  "$REAL_GIT" -C "$REPO" checkout -q -- .env.example
  FAKE_MODE=success FAKE_WRITE_FILES='.env.example|.env.sample' impl --allow .env.example
  ok 'second unallowed protected change is a violation' code_is 1 || return 1
  ok 'allowed line still shown' has "$OUT" 'protected change: .env.example' || return 1
  ok 'violation names the second file' has "$OUT" '[CLAUDE_VERIFY_VIOLATION] protected change: .env.sample' || return 1
  "$REAL_GIT" -C "$REPO" checkout -q -- .env.example .env.sample
  FAKE_MODE=success FAKE_WRITE_FILES='.env.example|.env.sample' impl --allow .env.example --allow .env.sample
  ok 'repeatable --allow' code_is 0
}
t_allow_unchanged_path() {
  new_repo
  impl --allow .env.example
  ok 'allow of an unchanged path is invalid' code_is 2
}

# ------------------------------------------------------------------ attachments
t_attachments() {
  new_repo
  printf '\x89PNG\r\n\x1a\n0123456789abcdef' > "$TMP/a.png"
  printf '\x89PNG\r\n\x1a\nfedcba9876543210' > "$TMP/b.png"
  impl --attachment "$TMP/a.png" --attachment "$TMP/b.png"
  ok 'exit 0' code_is 0 || return 1
  ok '--add-dir passed' argv_has --add-dir || return 1
  ok 'two media staged' file_has "$FAKE_STDIN" 'media-002.png' || return 1
  printf '%s\n' "$TMP/b.png" > "$TMP/list.txt"
  impl --attachment-list "$TMP/list.txt"
  ok 'attachment-list' code_is 0 || return 1
  ok 'list media staged' file_has "$FAKE_STDIN" 'media-001.png' || return 1
  impl --attachment "$TMP/missing.png"
  ok 'missing attachment fails' code_is 1 || return 1
  ok 'sentinel from wrapper' has "$OUT" '[CLAUDE_WRAPPER_ERROR]' || return 1
}

# ------------------------------------------------------------------ wrapper failure codes, denied actions, customization
t_budget() {
  new_repo; FAKE_MODE=budget impl
  ok 'budget -> 3' code_is 3 || return 1
  ok 'verify still ran' has "$OUT" '### git status' || return 1
  ok 'wrapper message' has "$OUT" 'used up --max-budget-usd' || return 1
  ok 'implement sentinel' has "$OUT" '[CLAUDE_IMPLEMENT_ERROR] Claude run failed with exit code 3' || return 1
}
t_timeout() {
  new_repo; FAKE_MODE=hang run --spec-file "$SPEC" --repo "$REPO" --timeout 1
  ok 'timeout -> 2' code_is 2 || return 1
  ok 'partial answer streamed first' has "$OUT" 'partial answer' || return 1
  ok 'verify still ran' has "$OUT" '### git status'
}
t_denied() {
  new_repo; FAKE_MODE=denied-text impl
  ok 'exit 0' code_is 0 || return 1
  ok 'denied actions line' has "$OUT" '[CLAUDE_DENIED_ACTIONS] tool=Write' || return 1
  ok 'second denial' has "$OUT" '[CLAUDE_DENIED_ACTIONS] tool=Bash'
}
t_customization() {
  new_repo; FAKE_WRITE_FILES='AGENTS.md' impl
  ok 'exit 0' code_is 0 || return 1
  ok 'customization warning' has "$OUT" '[CLAUDE_VERIFY_CUSTOMIZATION] AGENTS.md'
}
t_protected_ref() {
  new_repo; FAKE_WRITE_FILES='.git/refs/heads/injected' impl
  ok 'ref write is a violation' code_is 1 || return 1
  ok 'violation' has "$OUT" '[CLAUDE_VERIFY_VIOLATION]'
}

# ------------------------------------------------------------------ git guard
t_guard_config() {
  new_repo
  FAKE_APPEND_FILES='.git/config' impl
  ok 'exit 6' code_is 6 || return 1
  ok 'sentinel' has "$OUT" '[CLAUDE_GIT_CONFIG_CHANGED]' || return 1
  ok 'no verify output' nothas "$OUT" '[CLAUDE_VERIFY' || return 1
  ok 'no status output' nothas "$OUT" '### git status' || return 1
  ok 'stderr line' has "$ERR" 'CLAUDE: git guard: modified:' || return 1
  ok 'no implement sentinel' nothas "$OUT" '[CLAUDE_IMPLEMENT_ERROR]' || return 1
  ok 'shim logged git calls before the fake' file_has "$FAKE_MARK_FILE" 'git ' || return 1
  ok 'fake marker present' file_has "$FAKE_MARK_FILE" CLAUDE-RAN || return 1
  ok 'no git command after the fake' [[ "$(git_calls_after_fake)" == 0 ]]
}
t_guard_hook() {
  new_repo
  FAKE_WRITE_FILES='.git/hooks/pre-commit' impl
  ok 'exit 6' code_is 6 || return 1
  ok 'added hook reported' has "$ERR" 'added:' || return 1
  ok 'no git command after the fake' [[ "$(git_calls_after_fake)" == 0 ]]
}
t_guard_config_worktree() {
  new_repo
  FAKE_WRITE_FILES='.git/config.worktree' impl
  ok 'exit 6' code_is 6 || return 1
  ok 'added config.worktree' has "$ERR" 'added:'
}
t_guard_include() {
  new_repo
  printf '[user]\n\tname = Inc\n' > "$REPO/.git/inc.cfg"
  printf '[include]\n\tpath = inc.cfg\n' >> "$REPO/.git/config"
  FAKE_APPEND_FILES='.git/inc.cfg' impl
  ok 'exit 6' code_is 6 || return 1
  ok 'include target change detected' has "$ERR" 'inc.cfg' || return 1
  ok 'no git command after the fake' [[ "$(git_calls_after_fake)" == 0 ]]
}
t_guard_includeif_nested() {
  new_repo
  printf '[includeIf "gitdir:/nowhere/"]\n\tpath = inc2.cfg\n' > "$REPO/.git/inc1.cfg"
  printf '[core]\n\tabbrev = 9\n' > "$REPO/.git/inc2.cfg"
  printf '[include]\n\tpath = inc1.cfg\n' >> "$REPO/.git/config"
  FAKE_APPEND_FILES='.git/inc2.cfg' impl
  ok 'nested includeIf target change detected' code_is 6
}
t_guard_failed_before_start() {
  new_repo
  printf '[include]\n\tpath = %%(prefix)/none.cfg\n' >> "$REPO/.git/config"
  impl
  ok 'exit 7' code_is 7 || return 1
  ok 'sentinel' has "$OUT" '[CLAUDE_GIT_GUARD_FAILED]' || return 1
  ok 'stderr' has "$ERR" 'CLAUDE: git guard: cannot record' || return 1
  ok 'fake never invoked' fake_not_ran
}
t_guard_unchanged_ok() {
  new_repo
  printf '[user]\n\tname = Inc\n' > "$REPO/.git/inc.cfg"
  printf '[include]\n\tpath = inc.cfg\n' >> "$REPO/.git/config"
  impl
  ok 'unchanged control files pass' code_is 0
}
t_guard_no_session_update() {
  new_repo
  impl --session "$SESSION"
  ok 'round 1' code_is 0 || return 1
  cp "$SESSION" "$TMP/session.before"
  FAKE_WRITE_FILES='round2.txt' FAKE_APPEND_FILES='.git/config' impl --session "$SESSION"
  ok 'exit 6' code_is 6 || return 1
  ok 'session unchanged' cmp -s "$SESSION" "$TMP/session.before" || return 1
  ok 'no session line' nothas "$OUT" '[CLAUDE_SESSION]' || return 1
  ok 'working tree left as is' [[ -f "$REPO/round2.txt" ]] || return 1
  ok 'lock released' [[ ! -e "$SESSION.lock" ]]
}

# ------------------------------------------------------------------ sessions
t_session_flow() {
  new_repo
  FAKE_WRITE_FILES='new.txt' impl --session "$SESSION"
  ok 'round 1 exit 0' code_is 0 || return 1
  ok 'round 1 line' has "$OUT" '[CLAUDE_SESSION] round=1 owned=1' || return 1
  ok 'stderr owned' has "$ERR" 'CLAUDE: owned=new.txt' || return 1
  ok 'session file exists' test -f "$SESSION" || return 1
  ok 'sidecar exists' test -f "$SESSION.snapshot" || return 1
  ok 'lock released' [[ ! -e "$SESSION.lock" ]] || return 1
  # round 2: the tree is dirty but owned
  FAKE_WRITE_FILES='second.txt' impl --session "$SESSION"
  ok 'round 2 exit 0' code_is 0 || return 1
  ok 'round 2 line' has "$OUT" '[CLAUDE_SESSION] round=2 owned=2' || return 1
  # outside change rejected, nothing run
  printf unrelated > "$REPO/unrelated.txt"
  impl --session "$SESSION"
  ok 'outside change rejected' code_is 1 || return 1
  ok 'message' has "$ERR" 'outside this delegation session' || return 1
  ok 'path listed' has "$ERR" 'unrelated.txt' || return 1
  ok 'fake not run' fake_not_ran || return 1
  # adopted
  impl --session "$SESSION" --adopt-changes
  ok 'adopt exit 0' code_is 0 || return 1
  ok 'adopted line' has "$OUT" '[CLAUDE_SESSION] adopted=1 paths=unrelated.txt' || return 1
  ok 'adopted stderr' has "$ERR" 'CLAUDE: adopted=unrelated.txt' || return 1
  ok 'round 3 line' has "$OUT" '[CLAUDE_SESSION] round=3 owned=3' || return 1
  ok 'owned recorded' file_has "$SESSION" "owned=$(b64e unrelated.txt)" || return 1
  # close
  run --repo "$REPO" --session "$SESSION" --close-session
  ok 'close exit 0' code_is 0 || return 1
  ok 'closed line' has "$OUT" '[CLAUDE_SESSION] closed path=' || return 1
  ok 'files removed' nothing_created || return 1
  run --repo "$REPO" --session "$SESSION" --close-session
  ok 'closing a missing session fails' code_is 1 || return 1
  ok 'no leftover lock' [[ ! -e "$SESSION.lock" ]]
}
t_session_requires_clean_start() {
  new_repo; printf dirty > "$REPO/dirty.txt"
  impl --session "$SESSION"
  ok 'exit 1' code_is 1 || return 1
  ok 'nothing created' nothing_created || return 1
  ok 'fake not run' fake_not_ran
}
t_adopt_requires_continuation() {
  new_repo
  impl --adopt-changes
  ok 'adopt without session' code_is 1 || return 1
  impl --session "$SESSION" --adopt-changes
  ok 'adopt on a new session' code_is 1 || return 1
  ok 'message' has "$ERR" 'only valid when continuing a session' || return 1
  ok 'nothing created' nothing_created || return 1
  ok 'fake not run' fake_not_ran
}
t_session_rename() {
  new_repo
  printf pre > "$REPO/pre.txt"; "$REAL_GIT" -C "$REPO" add pre.txt; "$REAL_GIT" -C "$REPO" commit -qm pre
  impl --session "$SESSION"
  ok 'round 1' has "$OUT" 'round=1 owned=0' || return 1
  "$REAL_GIT" -C "$REPO" mv pre.txt renamed.txt
  impl --session "$SESSION"
  ok 'rename rejected' code_is 1 || return 1
  ok 'old name reported' has "$ERR" 'pre.txt' || return 1
  ok 'new name reported' has "$ERR" 'renamed.txt' || return 1
  impl --session "$SESSION" --adopt-changes
  ok 'adopt rename' code_is 0 || return 1
  ok 'old name owned' file_has "$SESSION" "owned=$(b64e pre.txt)" || return 1
  ok 'new name owned' file_has "$SESSION" "owned=$(b64e renamed.txt)"
}
t_session_unicode_path() {
  new_repo
  FAKE_WRITE_FILES='sub dir/日本語 file.txt' impl --session "$SESSION"
  ok 'exit 0' code_is 0 || return 1
  ok 'owned entry' file_has "$SESSION" "owned=$(b64e 'sub dir/日本語 file.txt')" || return 1
  impl --session "$SESSION"
  ok 'second round accepts the owned path' code_is 0
}
t_session_inside_repo() {
  new_repo
  impl --session "$REPO/s.dat"
  ok 'exit 1' code_is 1 || return 1
  ok 'message' has "$ERR" 'outside the repository' || return 1
  ok 'repo untouched' clean_repo || return 1
  mkdir "$REPO/d"; ln -s "$REPO/d" "$TMP/linkdir" 2>/dev/null
  if [[ -L "$TMP/linkdir" ]]; then
    impl --session "$TMP/linkdir/s.dat"
    ok 'session through a linked parent' code_is 1 || return 1
  else
    echo '  (skip: symlink not creatable)'
  fi
  rm -rf "$REPO/d" "$TMP/linkdir"
  fake_not_ran
}
t_session_link_rejected() {
  new_repo
  : > "$TMP/target"; ln -s "$TMP/target" "$TMP/sess/linked" 2>/dev/null
  if [[ ! -L "$TMP/sess/linked" ]]; then echo '  (skip: symlink not creatable)'; return 0; fi
  impl --session "$TMP/sess/linked"
  ok 'link refused' code_is 1 || return 1
  ok 'message' has "$ERR" 'must not be a link'
}
t_session_lock() {
  new_repo
  impl --session "$SESSION"
  printf 'pid=999999 time=2020-01-01T00:00:00Z\n' > "$SESSION.lock"
  impl --session "$SESSION"
  ok 'locked' code_is 1 || return 1
  ok 'message' has "$ERR" 'locked' || return 1
  ok 'lock left in place' [[ -f "$SESSION.lock" ]] || return 1
  ok 'fake not run' fake_not_ran || return 1
  run --repo "$REPO" --session "$SESSION" --close-session
  ok 'close also blocked by lock' code_is 1 || return 1
  rm -f "$SESSION.lock"
  impl --session "$SESSION"
  ok 'after removing the lock' code_is 0 || return 1
  ok 'lock released after run' [[ ! -e "$SESSION.lock" ]]
}
tamper_case() { # tamper_case DESCRIPTION SED-OR-APPEND-ACTION EXPECTED-FRAGMENT
  new_repo
  impl --session "$SESSION"
  [[ $CODE -eq 0 ]] || { echo '  setup failed'; return 1; }
  "$2"
  impl --session "$SESSION"
  ok "$1 rejected" code_is 1 || return 1
  ok "$1 message" has "$ERR" "$3" || return 1
  ok "$1 fake not run" fake_not_ran
}
tamper_round() { sed -i 's/^round=.*/round=x/' "$SESSION"; }
tamper_field() { printf 'foo=bar\n' >> "$SESSION"; }
tamper_garbage() { printf 'garbage\n' >> "$SESSION"; }
tamper_traversal() { printf 'owned=%s\n' "$(b64e '../x')" >> "$SESSION"; }
tamper_absolute() { printf 'owned=%s\n' "$(b64e '/etc/passwd')" >> "$SESSION"; }
tamper_snapshot() { cp "$SESSION.snapshot" "$TMP/other.snapshot"; sed -i "s#^snapshot=.*#snapshot=$(b64e "$TMP/other.snapshot")#" "$SESSION"; }
tamper_repo() { sed -i "s#^repo=.*#repo=$(b64e '/some/other/repo')#" "$SESSION"; }
tamper_dup_round() { printf 'round=5\n' >> "$SESSION"; }
tamper_missing_snapshot() { rm -f "$SESSION.snapshot"; }
tamper_foreign_impl() { sed -i $'s/^implementation\tbash/implementation\tpowershell/' "$SESSION.snapshot"; }
t_tamper_round() { tamper_case 'bad round' tamper_round 'Session file is invalid'; }
t_tamper_field() { tamper_case 'unknown field' tamper_field 'unknown field foo'; }
t_tamper_garbage() { tamper_case 'malformed line' tamper_garbage 'Session file is invalid'; }
t_tamper_traversal() { tamper_case 'traversal' tamper_traversal "contains '..'"; }
t_tamper_absolute() { tamper_case 'absolute owned' tamper_absolute 'absolute'; }
t_tamper_snapshot() { tamper_case 'snapshot field' tamper_snapshot 'unexpected snapshot path'; }
t_tamper_repo() { tamper_case 'repo field' tamper_repo 'different repository'; }
t_tamper_dup() { tamper_case 'duplicated round' tamper_dup_round 'duplicated or missing'; }
t_tamper_nosnap() { tamper_case 'missing sidecar' tamper_missing_snapshot 'Session snapshot not found'; }
t_tamper_impl() { tamper_case 'other implementation snapshot' tamper_foreign_impl 'other implementation'; }
t_session_other_implementation() {
  new_repo
  printf '{"version":1,"repo":"x","snapshot":"y","round":1,"owned":[]}' > "$SESSION"
  impl --session "$SESSION"
  ok 'JSON session refused' code_is 1 || return 1
  ok 'clear message' has "$ERR" 'claude-implement.ps1' || return 1
  ok 'fake not run' fake_not_ran
}
t_session_existing_snapshot() {
  new_repo
  printf x > "$SESSION.snapshot"
  impl --session "$SESSION"
  ok 'existing sidecar refused' code_is 1 || return 1
  ok 'message' has "$ERR" 'snapshot already exists' || return 1
  ok 'fake not run' fake_not_ran
}
t_precedence_verify_over_wrapper() {
  new_repo
  FAKE_MODE=budget FAKE_WRITE_FILES='.env.example' impl --session "$SESSION"
  ok 'verify failure code (1) beats the wrapper code (3)' code_is 1 || return 1
  ok 'session still recorded' has "$OUT" '[CLAUDE_SESSION] round=1' || return 1
  ok 'verify message' has "$OUT" 'Post-execution verification failed'
}
t_session_wrapper_failure_recorded() {
  new_repo
  FAKE_MODE=budget FAKE_WRITE_FILES='failed.txt' impl --session "$SESSION"
  ok 'wrapper code' code_is 3 || return 1
  ok 'session recorded' has "$OUT" '[CLAUDE_SESSION] round=1 owned=1'
}
t_session_write_failure() {
  new_repo
  impl --session "$SESSION"
  FAKE_MODE=budget FAKE_DIR_PATHS="$SESSION" impl --session "$SESSION"
  ok 'session write failure -> 4' code_is 4 || return 1
  ok 'message mentions both codes' has "$OUT" 'wrapper_exit=3 verify_exit=0'
  rm -rf "$SESSION"
}
t_no_session_single_shot() {
  new_repo
  impl
  ok 'exit 0' code_is 0 || return 1
  ok 'no session output' nothas "$OUT" '[CLAUDE_SESSION]' || return 1
  ok 'no temp snapshot left' [[ -z "$(ls "${TMPDIR:-/tmp}"/claude_implement_snapshot.* 2>/dev/null)" ]]
}
t_close_conflicts() {
  new_repo
  run --repo "$REPO" --session "$SESSION" --close-session --spec-file "$SPEC"
  ok 'close + spec' code_is 1 || return 1
  run --repo "$REPO" --close-session
  ok 'close without session' code_is 1
}

# ------------------------------------------------------------------ opt-in
t_optin_requires_key() {
  new_repo
  local opt
  printf 'ls\n' > "$TMP/allow.txt"
  for opt in '--allow-all-commands' '--allow-command|git status' "--allow-command-file|$TMP/allow.txt"; do
    for keyval in unset 0 true; do
      local args=("${opt%%|*}"); [[ "$opt" != *'|'* ]] || args+=("${opt#*|}")
      if [[ $keyval == unset ]]; then impl --session "$SESSION" "${args[@]}"
      else CLAUDE_ALLOW_DANGEROUS=$keyval impl --session "$SESSION" "${args[@]}"; fi
      ok "rejected ($opt / $keyval)" code_is 1 || return 1
      ok 'message names the key' has "$OUT" 'CLAUDE_ALLOW_DANGEROUS=1' || return 1
      ok 'nothing created' nothing_created || return 1
      ok 'fake not run' fake_not_ran || return 1
    done
  done
  ok 'repo clean' clean_repo
}
t_optin_command() {
  new_repo
  CLAUDE_ALLOW_DANGEROUS=1 impl --allow-command 'python t.py'
  ok 'exit 0' code_is 0 || return 1
  ok 'Bash tool added' argv_has 'Read,Edit,Write,Glob,Grep,Bash' || return 1
  ok 'allow rule' file_has "$FAKE_SETTINGS" '"Bash(python t.py)"' || return 1
  ok 'deny list kept' file_has "$FAKE_SETTINGS" 'Read(**/.env)' || return 1
  local stdin; stdin=$(<"$FAKE_STDIN")
  ok 'addendum present' has "$stdin" '実行許可の追記' || return 1
  ok 'addendum lists the command' has "$stdin" '- python t.py' || return 1
  ok 'safety text precedes the addendum' has "${stdin%%実行許可の追記*}" '次の安全制約を必ず守ってください' || return 1
  ok 'spec follows the addendum' has "${stdin##*実行許可の追記}" 'READMEを作成する' || return 1
  ok 'separator between addendum and spec' has "${stdin##*実行許可の追記}" $'\n---\n' || return 1
  ok 'items 1-5 unchanged statement' has "$stdin" '第 1〜5 項の制約' || return 1
  ok 'key not passed to claude' file_has "$FAKE_ENV" 'absent'
}
t_optin_file_and_all() {
  new_repo
  printf 'python a.py\r\n\r\nnpm test\n' > "$TMP/allow.txt"
  CLAUDE_ALLOW_DANGEROUS=1 impl --allow-command-file "$TMP/allow.txt" --allow-command 'make check'
  ok 'exit 0' code_is 0 || return 1
  ok 'three rules' file_has "$FAKE_SETTINGS" '"Bash(make check)","Bash(python a.py)","Bash(npm test)"' || return 1
  ok 'original untouched' [[ -f "$TMP/allow.txt" ]] || return 1
  ok 'temp copy removed' [[ -z "$(ls "${TMPDIR:-/tmp}"/claude_allow.* 2>/dev/null)" ]] || return 1
  ok 'all commands listed in the addendum' file_has "$FAKE_STDIN" '- npm test' || return 1
  CLAUDE_ALLOW_DANGEROUS=1 impl --allow-all-commands
  ok 'allow-all exit 0' code_is 0 || return 1
  ok 'Bash allow' file_has "$FAKE_SETTINGS" '"allow":["Bash"]' || return 1
  ok 'Bash tool' argv_has 'Read,Edit,Write,Glob,Grep,Bash' || return 1
  ok 'addendum says all commands' file_has "$FAKE_STDIN" 'Bash の全コマンド'
}
t_optin_invalid_command() {
  new_repo
  CLAUDE_ALLOW_DANGEROUS=1 impl --session "$SESSION" --allow-command 'git *'
  ok 'wildcard rejected' code_is 1 || return 1
  ok 'nothing created' nothing_created || return 1
  ok 'fake not run' fake_not_ran || return 1
  CLAUDE_ALLOW_DANGEROUS=1 impl --allow-command-file "$TMP/missing.txt"
  ok 'missing file rejected' code_is 1
}
t_optin_close_session() {
  new_repo
  impl --session "$SESSION"
  CLAUDE_ALLOW_DANGEROUS=1 run --repo "$REPO" --session "$SESSION" --close-session --allow-all-commands
  ok 'opt-in + close-session rejected' code_is 1 || return 1
  ok 'session kept' [[ -f "$SESSION" ]]
}

for name in happy instruction_layout model dirty arg_errors subdir_rejected default_budget_timeout repo_file unicode_repo_path \
  allow allow_unchanged_path attachments budget timeout denied customization protected_ref \
  guard_config guard_hook guard_config_worktree guard_include guard_includeif_nested guard_failed_before_start guard_unchanged_ok guard_no_session_update \
  session_flow session_requires_clean_start adopt_requires_continuation session_rename session_unicode_path session_inside_repo session_link_rejected session_lock \
  tamper_round tamper_field tamper_garbage tamper_traversal tamper_absolute tamper_snapshot tamper_repo tamper_dup tamper_nosnap tamper_impl \
  session_other_implementation session_existing_snapshot precedence_verify_over_wrapper session_wrapper_failure_recorded session_write_failure \
  no_session_single_shot close_conflicts \
  optin_requires_key optin_command optin_file_and_all optin_invalid_command optin_close_session; do
  if (( $# > 0 )) && [[ " $* " != *" $name "* ]]; then continue; fi   # optional: run only the named tests
  t "$name" "t_$name"
done
printf '\ntest-implement.sh: %d passed, %d failed\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
