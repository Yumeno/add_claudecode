#!/usr/bin/env bash
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WRAPPER="$ROOT/claude-wrapper.sh"
passed=0 failed=0
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/claude_wrapper_test_XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/work"
cp "$ROOT/tests/fake-claude.sh" "$TMP_ROOT/bin/claude"
chmod +x "$TMP_ROOT/bin/claude"
export PATH="$TMP_ROOT/bin:$PATH"
export FAKE_ARGS="$TMP_ROOT/args" FAKE_STDIN="$TMP_ROOT/stdin" FAKE_CWD="$TMP_ROOT/cwd"
export FAKE_ENV="$TMP_ROOT/env" FAKE_SETTINGS="$TMP_ROOT/settings"
unset CLAUDE_ALLOW_DANGEROUS CLAUDE_WRAPPER_JSON_TOOL CLAUDE_WRAPPER_CONFIG CLAUDE_WRAPPER_MODEL

check_failure() {
  local name=$1 expected=$2; shift 2
  local out code=0
  out=$("$@" 2>&1) || code=$?
  if [[ $code -ne 0 && "$out" == *"$expected"* ]]; then
    printf 'PASS %s\n' "$name"; passed=$((passed+1))
  else
    printf 'FAIL %s -- code=%s output=%s\n' "$name" "$code" "$out"; failed=$((failed+1))
  fi
}

check_success() {
  local name=$1; shift
  local out
  if out=$("$@" 2>&1); then
    printf 'PASS %s\n' "$name"; passed=$((passed+1))
  else
    printf 'FAIL %s -- output=%s\n' "$name" "$out"; failed=$((failed+1))
  fi
}

check_failure 'missing prompt emits sentinel' '[CLAUDE_WRAPPER_ERROR]' bash "$WRAPPER"
check_failure 'unsafe model emits sentinel' '[CLAUDE_WRAPPER_ERROR]' bash "$WRAPPER" --prompt x --model $'bad\nname'
check_failure 'missing context file' 'Context file not found' bash "$WRAPPER" --prompt x --context-file /definitely/missing
check_failure 'invalid timeout' 'positive integer' bash "$WRAPPER" --prompt x --timeout nope
check_failure 'invalid budget' 'greater than zero' bash "$WRAPPER" --prompt x --max-budget-usd 0
CLAUDE_WRAPPER_MODEL=env-model check_success 'CLI model overrides environment model' bash "$WRAPPER" --show-model --model cli-model
mkdir -p "$TMP_ROOT/.agents/skills/probe/scripts"
cp "$WRAPPER" "$TMP_ROOT/.agents/skills/probe/scripts/claude-wrapper.sh"
check_success 'bundled skill wrapper writes shared config' bash "$TMP_ROOT/.agents/skills/probe/scripts/claude-wrapper.sh" --set-model shared-model
[[ -f "$TMP_ROOT/scripts/claude-wrapper.conf" ]] || { printf 'FAIL shared config missing\n'; failed=$((failed+1)); }
out=$(bash "$TMP_ROOT/.agents/skills/probe/scripts/claude-wrapper.sh" --show-model 2>&1) &&
  [[ "$out" == *"model=shared-model (source: config)"* ]] ||
  { printf 'FAIL shared config read -- %s\n' "$out"; failed=$((failed+1)); }
mkdir -p "$TMP_ROOT/home/.agents/skills/probe/scripts"
cp "$WRAPPER" "$TMP_ROOT/home/.agents/skills/probe/scripts/claude-wrapper.sh"
HOME="$TMP_ROOT/home" check_success 'user skill wrapper writes bundle config' bash "$TMP_ROOT/home/.agents/skills/probe/scripts/claude-wrapper.sh" --set-model user-shared-model
[[ -f "$TMP_ROOT/home/.agents/add_claudecode/claude-wrapper.conf" ]] || { printf 'FAIL bundle config missing\n'; failed=$((failed+1)); }
out=$(HOME="$TMP_ROOT/home" bash "$TMP_ROOT/home/.agents/skills/probe/scripts/claude-wrapper.sh" --show-model 2>&1) &&
  [[ "$out" == *"model=user-shared-model (source: config)"* ]] ||
  { printf 'FAIL bundle config read -- %s\n' "$out"; failed=$((failed+1)); }
FAKE_MODE=success check_success 'success path' bash "$WRAPPER" --prompt 'request text' --context 'context text' --workdir "$TMP_ROOT/work" --model 'claude-test'
[[ $(cat "$FAKE_STDIN") == $'## Context\n\ncontext text\n\n---\n\n## Request\n\nrequest text' ]] || { printf 'FAIL stdin contract\n'; failed=$((failed+1)); }
grep -Fx -- '--tools' "$FAKE_ARGS" >/dev/null && grep -Fx -- 'claude-test' "$FAKE_ARGS" >/dev/null || { printf 'FAIL argv contract\n'; failed=$((failed+1)); }
[[ $(cat "$FAKE_CWD") == "$TMP_ROOT/work" ]] || { printf 'FAIL cwd contract\n'; failed=$((failed+1)); }
printf '\211PNG\r\n\032\n' >"$TMP_ROOT/first image.bin"
printf '%%PDF-1.4\n' >"$TMP_ROOT/second-document.dat"
FAKE_MODE=success check_success 'ordered media staging' bash "$WRAPPER" --prompt inspect \
  --attachment "$TMP_ROOT/first image.bin" --attachment "$TMP_ROOT/second-document.dat"
grep -Eq '1\..*mime=image/png.*support=probe-verified' "$FAKE_STDIN" &&
  grep -Eq '2\..*mime=application/pdf.*support=experimental' "$FAKE_STDIN" ||
  { printf 'FAIL media prompt contract\n'; failed=$((failed+1)); }
media_dir=$(awk 'previous == "--add-dir" { print; exit } { previous=$0 }' "$FAKE_ARGS")
grep -Fx Read "$FAKE_ARGS" >/dev/null && [[ -n "$media_dir" && ! -e "$media_dir" ]] ||
  { printf 'FAIL media argv or cleanup contract\n'; failed=$((failed+1)); }
printf '\357\273\277%s\r\n%s\r\n' "$TMP_ROOT/first image.bin" "$TMP_ROOT/second-document.dat" >"$TMP_ROOT/attachments-crlf.txt"
FAKE_MODE=success check_success 'BOM CRLF attachment list' bash "$WRAPPER" --prompt inspect \
  --attachment-list "$TMP_ROOT/attachments-crlf.txt"
grep -Eq '1\..*mime=image/png' "$FAKE_STDIN" && grep -Eq '2\..*mime=application/pdf' "$FAKE_STDIN" ||
  { printf 'FAIL attachment-list contract\n'; failed=$((failed+1)); }
mkdir -p "$TMP_ROOT/media-tmp"
printf 'RIFFxxxxWAVE' >"$TMP_ROOT/audio.wav"
TMPDIR="$TMP_ROOT/media-tmp" check_failure 'unsupported media cleanup' 'Unsupported or unrecognized media format' \
  bash "$WRAPPER" --prompt inspect --attachment "$TMP_ROOT/audio.wav"
[[ -z "$(find "$TMP_ROOT/media-tmp" -mindepth 1 -print -quit)" ]] ||
  { printf 'FAIL invalid media cleanup\n'; failed=$((failed+1)); }
check_failure 'media rejects explicit workdir' 'cannot be combined' \
  bash "$WRAPPER" --prompt inspect --workdir "$TMP_ROOT/work" --attachment "$TMP_ROOT/first image.bin"
FAKE_MODE=fail check_failure 'child failure without result exits 3 with stderr' 'fake failure' bash "$WRAPPER" --prompt x
FAKE_MODE=fail bash "$WRAPPER" --prompt x >/dev/null 2>&1; [[ $? -eq 3 ]] || { printf 'FAIL child failure exit code\n'; failed=$((failed+1)); }
FAKE_MODE=empty check_failure 'empty output' 'empty output' bash "$WRAPPER" --prompt x
FAKE_MODE=sleep check_failure 'timeout' 'timed out' bash "$WRAPPER" --prompt x --timeout 1

printf 'テスト_質問' > "$TMP_ROOT/prompt.txt"
FAKE_MODE=success check_success 'PromptFile reads UTF-8 and forwards' bash "$WRAPPER" --prompt-file "$TMP_ROOT/prompt.txt" --workdir "$TMP_ROOT/work"
grep -Fq 'テスト_質問' "$FAKE_STDIN" || { printf 'FAIL PromptFile stdin contract\n'; failed=$((failed+1)); }
check_failure 'Prompt and PromptFile are mutually exclusive' 'mutually exclusive' bash "$WRAPPER" --prompt x --prompt-file "$TMP_ROOT/prompt.txt"
check_failure 'Missing PromptFile is rejected' 'Prompt file not found' bash "$WRAPPER" --prompt-file "$TMP_ROOT/missing.txt"


# ===================== permission hardening (stream-json, settings, opt-in, read-repo) =====================
run() {  # run CMD...: sets CODE, OUT (stdout), ERRO (stderr); resets the fake CLI records first
  rm -f "$FAKE_ARGS" "$FAKE_STDIN" "$FAKE_CWD" "$FAKE_ENV" "$FAKE_SETTINGS"
  CODE=0
  "$@" >"$TMP_ROOT/o.txt" 2>"$TMP_ROOT/e.txt" || CODE=$?
  OUT=$(cat "$TMP_ROOT/o.txt"); ERRO=$(cat "$TMP_ROOT/e.txt")
}
ck() {  # ck NAME 'expression' (evaluated with CODE/OUT/ERRO in scope)
  local name=$1
  if eval "$2"; then printf 'PASS %s\n' "$name"; passed=$((passed+1))
  else printf 'FAIL %s -- code=%s out=[%s] err=[%s]\n' "$name" "$CODE" "$OUT" "$ERRO"; failed=$((failed+1)); fi
}
arg_after() { awk -v f="$1" 'prev == f { print; exit } { prev=$0 }' "$FAKE_ARGS"; }
has_arg() { grep -Fxq -- "$1" "$FAKE_ARGS"; }
settings_text() { tr -d '\r\n' <"$FAKE_SETTINGS"; }
DENY_DEFAULT='"Read(**/.env)","Read(**/.env.*)","Read(**/*.pem)","Read(**/*.key)","Read(**/*.p12)","Read(**/*.pfx)"'
export FAKE_MODE=success
W="$TMP_ROOT/work"

# --- argv per mode ---
run bash "$WRAPPER" --prompt hello --workdir "$W"
ck 'default mode argv flags' '[[ $CODE -eq 0 ]] && has_arg -p && [[ $(arg_after --output-format) == stream-json ]] && has_arg --verbose && has_arg --safe-mode && has_arg --restricted && [[ $(arg_after --permission-prompts) == none ]] && has_arg --no-session-persistence && [[ $(arg_after --max-budget-usd) == 0.25 ]] && [[ -n $(arg_after --settings) ]] && ! has_arg --permission-mode && ! has_arg --add-dir'
ck 'default mode has empty tools' '[[ -z $(arg_after --tools) ]] && grep -Fxq -- --tools "$FAKE_ARGS"'
ck 'default settings: empty allow and secret deny' '[[ $(settings_text) == "{\"permissions\":{\"allow\":[],\"deny\":[$DENY_DEFAULT]}}" ]]'
ck 'settings file lives outside the workdir and is removed' 's=$(arg_after --settings); [[ -n $s && $s != "$W"/* && ! -e $s ]]'
ck 'stderr start line (default)' '[[ $ERRO == *"CLAUDE: mode=default workdir=$W tools= allow_commands=0 allow_all=0 secret_deny=1"* ]]'
ck 'stderr session/cost lines' '[[ $ERRO == *"CLAUDE: session_id=fake-session"* && $ERRO == *"CLAUDE: cost_usd=0.001 turns=1 terminal_reason=completed"* ]]'
ck 'success body on stdout' '[[ $OUT == "fake response" ]]'

run bash "$WRAPPER" --prompt hello --workdir "$W" --no-secret-deny
ck '--no-secret-deny empties deny' '[[ $(settings_text) == "{\"permissions\":{\"allow\":[],\"deny\":[]}}" && $ERRO == *"secret_deny=0"* ]]'

run bash "$WRAPPER" --prompt hello --agent-mode accept-edits --workdir "$W"
ck 'accept-edits argv' '[[ $CODE -eq 0 && $(arg_after --tools) == "Read,Edit,Write,Glob,Grep" && $(arg_after --permission-mode) == acceptEdits ]] && [[ $(settings_text) == "{\"permissions\":{\"allow\":[],\"deny\":[$DENY_DEFAULT]}}" ]]'
ck 'stderr start line (accept-edits)' '[[ $ERRO == *"CLAUDE: mode=accept-edits workdir=$W tools=Read,Edit,Write,Glob,Grep allow_commands=0"* ]]'

printf 'x' >"$TMP_ROOT/img.png.tmp"; printf '\211PNG\r\n\032\n' >"$TMP_ROOT/img.png"
run bash "$WRAPPER" --prompt hello --agent-mode accept-edits --workdir "$W" --attachment "$TMP_ROOT/img.png"
ck 'accept-edits allows attachments (add-dir)' '[[ $CODE -eq 0 && -n $(arg_after --add-dir) && $(arg_after --tools) == "Read,Edit,Write,Glob,Grep" ]]'
run bash "$WRAPPER" --prompt hello --workdir "$W" --attachment "$TMP_ROOT/img.png"
ck 'default mode still rejects attachment with workdir' '[[ $CODE -eq 1 && $OUT == *"cannot be combined"* ]]'

# --- agent mode validation ---
run bash "$WRAPPER" --prompt x --agent-mode bogus
ck 'bad agent-mode rejected' '[[ $CODE -eq 1 && $OUT == *"--agent-mode must be"* ]]'
run bash "$WRAPPER" --prompt x --agent-mode accept-edits
ck 'accept-edits requires workdir' '[[ $CODE -eq 1 && $OUT == *"requires --workdir"* && ! -e $FAKE_ARGS ]]'

# --- opt-in: happy path ---
export CLAUDE_ALLOW_DANGEROUS=1
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command 'python t.py'
ck 'allow-command adds Bash and exact allow entry' '[[ $CODE -eq 0 && $(arg_after --tools) == "Read,Edit,Write,Glob,Grep,Bash" && $(settings_text) == "{\"permissions\":{\"allow\":[\"Bash(python t.py)\"],\"deny\":[$DENY_DEFAULT]}}" && $ERRO == *"allow_commands=1 allow_all=0"* ]]'
ck 'CLAUDE_ALLOW_DANGEROUS is removed from the child env' '[[ $(cat "$FAKE_ENV") == "CLAUDE_ALLOW_DANGEROUS=absent" ]]'
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command 'echo "hi" \ x テスト'
ck 'allow-command is JSON-escaped (quote, backslash, non-ASCII)' '[[ $(settings_text) == *"\"Bash(echo \\\"hi\\\" \\\\ x テスト)\""* ]]'
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-all-commands
ck 'allow-all-commands allows Bash' '[[ $CODE -eq 0 && $(settings_text) == "{\"permissions\":{\"allow\":[\"Bash\"],\"deny\":[$DENY_DEFAULT]}}" && $(arg_after --tools) == *,Bash && $ERRO == *"allow_all=1"* ]]'
printf '\357\273\277echo one\r\n\r\n   \t\r\npython two.py\r\n' >"$TMP_ROOT/allow.txt"
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command-file "$TMP_ROOT/allow.txt"
ck 'allow-command-file: BOM, CRLF, blank lines' '[[ $CODE -eq 0 && $(settings_text) == "{\"permissions\":{\"allow\":[\"Bash(echo one)\",\"Bash(python two.py)\"],\"deny\":[$DENY_DEFAULT]}}" ]]'
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command a --allow-command-file "$TMP_ROOT/allow.txt" --no-secret-deny
ck 'allow-command + file combine; no-secret-deny' '[[ $CODE -eq 0 && $(settings_text) == "{\"permissions\":{\"allow\":[\"Bash(a)\",\"Bash(echo one)\",\"Bash(python two.py)\"],\"deny\":[]}}" ]]'
run env CLAUDE_ALLOW_DANGEROUS=1 bash "$WRAPPER" --prompt x --workdir "$W"
ck 'key is stripped from child env even without opt-in' '[[ $CODE -eq 0 && $(cat "$FAKE_ENV") == "CLAUDE_ALLOW_DANGEROUS=absent" ]]'

# --- opt-in: validate-only creates nothing ---
mkdir -p "$TMP_ROOT/vtmp"
run env TMPDIR="$TMP_ROOT/vtmp" bash "$WRAPPER" --validate-exec-opt-in-only --allow-command 'echo hi'
ck 'validate-only accepts valid input, creates nothing, no claude call' '[[ $CODE -eq 0 && -z $OUT && ! -e $FAKE_ARGS && -z $(find "$TMP_ROOT/vtmp" -mindepth 1 -print -quit) ]]'
run env TMPDIR="$TMP_ROOT/vtmp" bash "$WRAPPER" --validate-exec-opt-in-only --allow-command-file "$TMP_ROOT/allow.txt" --agent-mode default
ck 'validate-only ignores mode' '[[ $CODE -eq 0 && -z $(find "$TMP_ROOT/vtmp" -mindepth 1 -print -quit) ]]'
run bash "$WRAPPER" --validate-exec-opt-in-only
ck 'validate-only requires an opt-in option' '[[ $CODE -eq 1 && $OUT == *"[CLAUDE_WRAPPER_ERROR]"* ]]'
run bash "$WRAPPER" --validate-exec-opt-in-only --allow-command 'a*'
ck 'validate-only rejects bad command' '[[ $CODE -eq 1 && $OUT == *"wildcards"* ]]'

# --- opt-in: rejections (claude must not start) ---
reject() {  # reject NAME EXPECTED-TEXT args...
  local name=$1 expected=$2; shift 2
  run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" "$@"
  ck "opt-in rejects: $name" '[[ $CODE -eq 1 && $OUT == *"$expected"* && ! -e $FAKE_ARGS ]]'
}
reject 'empty command' 'is empty' --allow-command ''
reject 'leading space' 'leading or trailing whitespace' --allow-command ' x'
reject 'trailing space' 'leading or trailing whitespace' --allow-command 'x '
reject 'leading NBSP' 'leading or trailing whitespace' --allow-command $'\xc2\xa0x'
reject 'trailing ideographic space' 'leading or trailing whitespace' --allow-command $'x\xe3\x80\x80'
reject 'control character (tab)' 'control character' --allow-command $'a\tb'
reject 'C1 control character' 'control character' --allow-command $'a\xc2\x85b'
reject 'zero width space' 'invisible' --allow-command $'a\xe2\x80\x8bb'
reject 'bidi override' 'invisible' --allow-command $'a\xe2\x80\xaeb'
reject 'BOM char inside' 'invisible' --allow-command $'a\xef\xbb\xbfb'
reject 'asterisk' "contains '*'" --allow-command 'echo *'
reject 'open paren' "'(' or ')'" --allow-command 'echo (x'
reject 'close paren' "'(' or ')'" --allow-command 'echo x)'
reject 'regex prefix' "'regex:'" --allow-command 'regex:x'
reject 'REGEX prefix (case-insensitive)' "'regex:'" --allow-command 'ReGeX:x'
reject 'invalid UTF-8' 'not valid UTF-8' --allow-command $'a\xffb'
reject 'over 1000 bytes' '1000 bytes' --allow-command "$(printf 'a%.0s' $(seq 1 1001))"
ok1000=$(printf 'a%.0s' $(seq 1 1000))
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command "$ok1000"
ck 'opt-in accepts exactly 1000 bytes' '[[ $CODE -eq 0 ]]'
ck 'allow-command twice rejected' 'run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command a --allow-command b; [[ $CODE -eq 1 && $OUT == *"only once"* ]]'
seq 1 10 | sed 's/^/cmd /' >"$TMP_ROOT/ten.txt"; seq 1 11 | sed 's/^/cmd /' >"$TMP_ROOT/eleven.txt"
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command-file "$TMP_ROOT/ten.txt"
ck 'opt-in accepts 10 commands' '[[ $CODE -eq 0 ]]'
reject '11 commands' 'At most 10' --allow-command-file "$TMP_ROOT/eleven.txt"
reject 'missing allow file' 'Allow command file not found' --allow-command-file "$TMP_ROOT/none.txt"
printf 'ok\nbad*\n' >"$TMP_ROOT/badline.txt"
reject 'bad line in file reports line number' 'line 2' --allow-command-file "$TMP_ROOT/badline.txt"
printf 'a\0b\n' >"$TMP_ROOT/nul.txt"
reject 'NUL in file' 'NUL byte' --allow-command-file "$TMP_ROOT/nul.txt"
run bash "$WRAPPER" --prompt x --workdir "$W" --allow-command 'echo hi'
ck 'opt-in rejected in default mode' '[[ $CODE -eq 1 && $OUT == *"only with --agent-mode accept-edits"* && ! -e $FAKE_ARGS ]]'
run bash "$WRAPPER" --show-model --allow-command 'echo hi' --agent-mode accept-edits --workdir "$W"
ck 'opt-in with --show-model rejected' '[[ $CODE -eq 1 && $OUT == *"cannot be combined"* ]]'
run bash "$WRAPPER" --set-model m --allow-all-commands --agent-mode accept-edits --workdir "$W"
ck 'opt-in with --set-model rejected' '[[ $CODE -eq 1 && $OUT == *"cannot be combined"* ]]'
for badkey in 0 true ''; do
  run env CLAUDE_ALLOW_DANGEROUS="$badkey" bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-command 'echo hi'
  ck "opt-in rejected with key='$badkey'" '[[ $CODE -eq 1 && $OUT == *"CLAUDE_ALLOW_DANGEROUS=1"* && ! -e $FAKE_ARGS ]]'
done
unset CLAUDE_ALLOW_DANGEROUS
run bash "$WRAPPER" --prompt x --agent-mode accept-edits --workdir "$W" --allow-all-commands
ck 'opt-in rejected without key' '[[ $CODE -eq 1 && $OUT == *"CLAUDE_ALLOW_DANGEROUS=1"* && ! -e $FAKE_ARGS ]]'
run bash "$WRAPPER" --prompt x --workdir "$W"
ck 'key is not consulted without opt-in options' '[[ $CODE -eq 0 ]]'

# --- stream-json output handling (for every parser tool available) ---
check_stream_with() {
  local tool=$1
  export CLAUDE_WRAPPER_JSON_TOOL=$tool
  FAKE_MODE=text-multi run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] multiple text blocks stream in order" '[[ $CODE -eq 0 && $OUT == $'"'"'first block\nsecond block\nthird block'"'"' ]]'
  ck "[$tool] tool_use summary on stderr" '[[ $ERRO == *"CLAUDE: tool=Read {\"file_path\":\"a.txt\"}"* ]]'
  FAKE_MODE=denied-text run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] denied actions after body, exit 0" '[[ $CODE -eq 0 && $OUT == $'"'"'I could not write it\n[CLAUDE_DENIED_ACTIONS] tool=Write input={"file_path":"x.txt","content":"hi"}\n[CLAUDE_DENIED_ACTIONS] tool=Bash input={"command":"python t.py"}'"'"' ]]'
  FAKE_MODE=denied-empty run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] empty body with denials fails" '[[ $CODE -eq 1 && $OUT == *"[CLAUDE_DENIED_ACTIONS] tool=Write"* && $OUT == *"no response because tool permissions were denied in headless mode."* ]]'
  FAKE_MODE=budget run bash "$WRAPPER" --prompt x --workdir "$W" --max-budget-usd 0.05
  ck "[$tool] budget exhaustion exits 3" '[[ $CODE -eq 3 && $OUT == *"[CLAUDE_WRAPPER_ERROR]"* && $OUT == *"--max-budget-usd 0.05"* && $OUT == *"error_max_budget_usd"* && $OUT == *"budget_exhausted"* ]]'
  FAKE_MODE=hang run bash "$WRAPPER" --prompt x --workdir "$W" --timeout 1
  ck "[$tool] timeout exits 2 after partial text" '[[ $CODE -eq 2 && $OUT == $'"'"'partial answer\n[CLAUDE_WRAPPER_ERROR] Claude Code CLI timed out after 1s'"'"' ]]'
  FAKE_MODE=garbage run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] non-JSON line is a stderr diagnostic" '[[ $CODE -eq 0 && $OUT == "after garbage" && $ERRO == *"non-JSON output: this is not json {"* ]]'
  FAKE_MODE=unicode run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] non-ASCII text is UTF-8" '[[ $CODE -eq 0 && $OUT == "テスト回答" ]]'
  FAKE_MODE=result-only run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] result field used when no text block" '[[ $CODE -eq 0 && $OUT == "from result field" ]]'
  FAKE_MODE=empty run bash "$WRAPPER" --prompt x --workdir "$W"
  ck "[$tool] no output at all fails" '[[ $CODE -eq 1 && $OUT == *"empty output"* ]]'
  unset CLAUDE_WRAPPER_JSON_TOOL
}
tools_tested=0
for t in python3 python node; do
  command -v "$t" >/dev/null 2>&1 || continue
  case "$t" in
    python3|python) "$t" -c 'import json,sys; sys.exit(0 if json.loads("{\"a\":1}")["a"]==1 else 1)' >/dev/null 2>&1 || continue ;;
    node) node -e 'process.exit(0)' >/dev/null 2>&1 || continue ;;
  esac
  check_stream_with "$t"; tools_tested=$((tools_tested+1))
done
ck 'at least one JSON parser tool was exercised' '(( tools_tested > 0 ))'
unset CLAUDE_WRAPPER_JSON_TOOL
run env CLAUDE_WRAPPER_JSON_TOOL=bogus bash "$WRAPPER" --prompt x --workdir "$W"
ck 'invalid CLAUDE_WRAPPER_JSON_TOOL rejected' '[[ $CODE -eq 1 && $OUT == *"CLAUDE_WRAPPER_JSON_TOOL"* ]]'

# --- text fallback ---
run env CLAUDE_WRAPPER_JSON_TOOL=none bash "$WRAPPER" --prompt x --workdir "$W"
ck 'text fallback: warning, text format, output passes' '[[ $CODE -eq 0 && $OUT == "fake response" && $ERRO == *"falling back to text output"* && $(arg_after --output-format) == text ]] && ! has_arg --verbose'
run env CLAUDE_WRAPPER_JSON_TOOL=none FAKE_MODE=empty bash "$WRAPPER" --prompt x --workdir "$W"
ck 'text fallback: empty output fails' '[[ $CODE -eq 1 && $OUT == *"empty output"* ]]'

# --- config override ---
printf 'model=cfg-model\n' >"$TMP_ROOT/override.conf"
run env CLAUDE_WRAPPER_CONFIG="$TMP_ROOT/override.conf" bash "$WRAPPER" --show-model
ck 'CLAUDE_WRAPPER_CONFIG overrides config path' '[[ $CODE -eq 0 && $OUT == *"model=cfg-model (source: config)"* && $OUT == *"config_file=$TMP_ROOT/override.conf"* ]]'
run env CLAUDE_WRAPPER_CONFIG="$TMP_ROOT/override2.conf" bash "$WRAPPER" --set-model other-model
ck 'CLAUDE_WRAPPER_CONFIG receives --set-model' '[[ $CODE -eq 0 && -f $TMP_ROOT/override2.conf && $(cat "$TMP_ROOT/override2.conf") == *"model=other-model"* ]]'

# --- read-repo ---
REPO="$TMP_ROOT/repo"
mkdir -p "$REPO/sub" && git -C "$REPO" init -q && git -C "$REPO" config user.email t@example.com && git -C "$REPO" config user.name t
printf 'hello\n' >"$REPO/a.txt"; printf 'x\n' >"$REPO/sub/b.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -q -m init
run bash "$WRAPPER" --prompt look --read-repo "$REPO"
ck 'read-repo clean run exits 0 with read-only tools' '[[ $CODE -eq 0 && $OUT == "fake response" && $(arg_after --tools) == "Read,Glob,Grep" && ! $(arg_after --permission-mode) && $ERRO == *"CLAUDE: mode=read-repo"* ]] && [[ $(cat "$FAKE_CWD") -ef "$REPO" ]]'
run bash "$WRAPPER" --prompt look --read-repo "$REPO" --attachment "$TMP_ROOT/img.png"
ck 'read-repo allows attachments' '[[ $CODE -eq 0 && -n $(arg_after --add-dir) && $(arg_after --tools) == "Read,Glob,Grep" ]]'
run env FAKE_MODE=mutate-repo bash "$WRAPPER" --prompt look --read-repo "$REPO"
ck 'read-repo detects a change: body, then CHANGED line, exit 5' '[[ $CODE -eq 5 && $OUT == $'"'"'fake response\n[CLAUDE_REPO_CHANGED]'"'"'* ]]'
rm -f "$REPO/mutated.txt"
run env FAKE_MODE=mutate-repo CLAUDE_WRAPPER_JSON_TOOL=none bash "$WRAPPER" --prompt look --read-repo "$REPO"
ck 'read-repo detects a change (text fallback)' '[[ $CODE -eq 5 && $OUT == *"[CLAUDE_REPO_CHANGED]"* ]]'
rm -f "$REPO/mutated.txt"
printf 'ignored.log\n' >"$REPO/.gitignore"; git -C "$REPO" add .gitignore; git -C "$REPO" commit -q -m ign
run env FAKE_MODE=budget bash "$WRAPPER" --prompt look --read-repo "$REPO"
ck 'read-repo failure with no change keeps its own exit code' '[[ $CODE -eq 3 && $OUT != *"CLAUDE_REPO_CHANGED"* ]]'
run bash "$WRAPPER" --prompt look --read-repo "$REPO/sub"
ck 'read-repo requires the toplevel' '[[ $CODE -eq 1 && $OUT == *"top level"* && ! -e $FAKE_ARGS ]]'
run bash "$WRAPPER" --prompt look --read-repo "$TMP_ROOT/work"
ck 'read-repo rejects a non-repo' '[[ $CODE -eq 1 && $OUT == *"[CLAUDE_WRAPPER_ERROR]"* && ! -e $FAKE_ARGS ]]'
run bash "$WRAPPER" --prompt look --read-repo "$REPO" --workdir "$W"
ck 'read-repo excludes --workdir' '[[ $CODE -eq 1 && $OUT == *"cannot be combined"* ]]'
run bash "$WRAPPER" --prompt look --read-repo "$REPO" --agent-mode accept-edits
ck 'read-repo excludes accept-edits' '[[ $CODE -eq 1 && $OUT == *"cannot be combined"* ]]'

printf 'Passed: %d; Failed: %d\n' "$passed" "$failed"
(( failed == 0 ))
