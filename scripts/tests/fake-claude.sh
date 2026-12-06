#!/usr/bin/env bash
# Fake `claude` CLI for wrapper/implement tests. Records the call, then emits a scenario chosen by FAKE_MODE.
#   FAKE_ARGS      file receiving argv (one per line)          FAKE_STDIN  file receiving stdin
#   FAKE_CWD       file receiving the working directory        FAKE_ENV    file receiving "CLAUDE_ALLOW_DANGEROUS=present|absent"
#   FAKE_SETTINGS  file receiving a copy of the --settings file as it was at call time
#   FAKE_MODE      success (default) | text-multi | denied-text | denied-empty | budget | hang | garbage
#                  | unicode | result-only | mutate-repo | empty | fail | sleep | edit-env-example
#   FAKE_WRITE_FILES / FAKE_APPEND_FILES  '|'-separated paths written / appended to in any mode (implement tests)
# With `--output-format text` the fake prints plain text instead of stream-json.
set -uo pipefail
printf '%s\n' "$@" > "$FAKE_ARGS"
cat > "$FAKE_STDIN"
pwd > "$FAKE_CWD"
if [[ -n "${FAKE_ENV:-}" ]]; then
  if [[ -n "${CLAUDE_ALLOW_DANGEROUS+x}" ]]; then echo 'CLAUDE_ALLOW_DANGEROUS=present' > "$FAKE_ENV"; else echo 'CLAUDE_ALLOW_DANGEROUS=absent' > "$FAKE_ENV"; fi
fi
settings_file='' output_format=stream-json prev=''
for a in "$@"; do
  [[ "$prev" != --settings ]] || settings_file=$a
  [[ "$prev" != --output-format ]] || output_format=$a
  prev=$a
done
if [[ -n "${FAKE_SETTINGS:-}" && -n "$settings_file" && -f "$settings_file" ]]; then cp -- "$settings_file" "$FAKE_SETTINGS"; fi

# Generic side effects for implement tests (any mode, run before the scenario): FAKE_WRITE_FILES / FAKE_APPEND_FILES
# are '|'-separated paths (relative to the working directory, or absolute) that are replaced / get a comment line.
if [[ -n "${FAKE_MARK_FILE:-}" ]]; then echo CLAUDE-RAN >> "$FAKE_MARK_FILE"; fi   # lets a git shim log show what ran after the fake
if [[ -n "${FAKE_WRITE_FILES:-}" ]]; then
  IFS='|' read -ra _fw <<<"$FAKE_WRITE_FILES"
  for _f in "${_fw[@]}"; do mkdir -p -- "$(dirname -- "$_f")"; printf changed > "$_f"; done
fi
if [[ -n "${FAKE_DIR_PATHS:-}" ]]; then   # '|'-separated paths replaced by an (empty) directory
  IFS='|' read -ra _fd <<<"$FAKE_DIR_PATHS"
  for _f in "${_fd[@]}"; do rm -rf -- "$_f"; mkdir -p -- "$_f"; done
fi
if [[ -n "${FAKE_APPEND_FILES:-}" ]]; then
  IFS='|' read -ra _fa <<<"$FAKE_APPEND_FILES"
  for _f in "${_fa[@]}"; do printf '\n# touched by fake\n' >> "$_f"; done
fi

init='{"type":"system","subtype":"init","session_id":"fake-session"}'
assistant_text() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1"; }
result() { # subtype is_error result_text terminal_reason denials_json
  printf '{"type":"result","subtype":"%s","is_error":%s,"result":"%s","permission_denials":%s,"terminal_reason":"%s","session_id":"fake-session","total_cost_usd":0.001,"num_turns":1}\n' "$1" "$2" "$3" "$5" "$4"
}

mode=${FAKE_MODE:-success}
case "$mode" in
  empty) exit 0 ;;
  fail) printf 'fake failure\n' >&2; exit 7 ;;
  sleep) exec sleep 5 ;;
esac
if [[ "$output_format" == text ]]; then
  case "$mode" in
    mutate-repo) printf changed > mutated.txt ;;
    edit-env-example) printf changed > .env.example ;;
  esac
  printf 'fake response\n'; exit 0
fi

case "$mode" in
  success)
    echo "$init"; assistant_text 'fake response'; result success false 'fake response' completed '[]' ;;
  text-multi)
    echo "$init"
    assistant_text 'first block'
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"second block"},{"type":"tool_use","name":"Read","input":{"file_path":"a.txt"}}]}}\n'
    printf '{"type":"user","message":{"content":[]}}\n{"type":"rate_limit_event"}\n'
    assistant_text 'third block'
    result success false 'third block' completed '[]' ;;
  denied-text)
    echo "$init"; assistant_text 'I could not write it'
    result success false 'I could not write it' completed '[{"tool_name":"Write","tool_input":{"file_path":"x.txt","content":"hi"}},{"tool_name":"Bash","tool_input":{"command":"python t.py"}}]' ;;
  denied-empty)
    echo "$init"
    result success false '' completed '[{"tool_name":"Write","tool_input":{"file_path":"x.txt"}}]' ;;
  budget)
    echo "$init"
    result error_max_budget_usd true '' budget_exhausted '[]'; exit 1 ;;
  hang)
    echo "$init"; assistant_text 'partial answer'; exec sleep 20 ;;
  garbage)
    echo "$init"; echo 'this is not json {'; assistant_text 'after garbage'
    result success false 'after garbage' completed '[]' ;;
  unicode)
    echo "$init"; assistant_text 'テスト回答'
    result success false 'テスト回答' completed '[]' ;;
  result-only)
    echo "$init"; result success false 'from result field' completed '[]' ;;
  mutate-repo)
    printf changed > mutated.txt
    echo "$init"; assistant_text 'fake response'; result success false 'fake response' completed '[]' ;;
  edit-env-example)
    printf changed > .env.example
    echo "$init"; assistant_text 'fake response'; result success false 'fake response' completed '[]' ;;
  *) printf 'unknown FAKE_MODE %s\n' "$mode" >&2; exit 9 ;;
esac
