#!/usr/bin/env bash
# Delegates an implementation to Claude Code (through claude-wrapper, accept-edits mode) on a clean Git repository,
# then checks the Git invariants with claude-verify. Optional multi-round sessions (--session).
set -uo pipefail
SENTINEL='[CLAUDE_IMPLEMENT_ERROR]'
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
WRAPPER="$SCRIPT_DIR/claude-wrapper.sh"
VERIFY="$SCRIPT_DIR/claude-verify.sh"
SAFETY_FILE="$SCRIPT_DIR/claude-implement-safety.txt"

SPEC='' REPO='' REPO_FILE='' MODEL='' TIMEOUT=600 MAX_BUDGET_USD=1.00
SESSION='' CLOSE_SESSION=0 ADOPT_CHANGES=0
ATTACHMENTS=() ATTACHMENT_LIST=''
ALLOWS=()
ALLOW_COMMAND='' ALLOW_COMMAND_SET=0 ALLOW_COMMAND_FILE='' ALLOW_COMMAND_FILE_SET=0 ALLOW_ALL=0

ALLOW_COPY='' INSTRUCTION='' SNAP='' SNAP_TEMP=0 SNAP_SIDECAR_NEW=0 SESSION_CREATED=0
SESSION_PATH='' SNAP_SIDECAR='' LOCK_PATH='' LOCK_HELD=0 ROOT=''

cleanup() {
  [[ -z "$ALLOW_COPY" ]] || rm -f -- "$ALLOW_COPY"
  [[ -z "$INSTRUCTION" ]] || rm -f -- "$INSTRUCTION"
  if (( SNAP_TEMP )) && [[ -n "$SNAP" ]]; then rm -f -- "$SNAP"; fi
  # a sidecar snapshot written for a brand-new session whose session file never came to exist
  if (( SNAP_SIDECAR_NEW && ! SESSION_CREATED )) && [[ -n "$SNAP_SIDECAR" ]]; then rm -f -- "$SNAP_SIDECAR"; fi
  if (( LOCK_HELD )); then rm -f -- "$LOCK_PATH"; LOCK_HELD=0; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

fail() { printf '%s %s\n' "$SENTINEL" "$2"; printf 'Error: %s\n' "$2" >&2; exit "$1"; }
need() { [[ $# -ge 2 && -n "${2-}" ]] || fail 1 "$1 requires a value."; }
b64e() { printf '%s' "$1" | base64 | tr -d '\r\n'; }
b64d() {
  if printf '' | base64 --decode >/dev/null 2>&1; then printf '%s' "$1" | base64 --decode 2>/dev/null
  else printf '%s' "$1" | base64 -D 2>/dev/null; fi
}
lower() { local s=$1; printf '%s' "${s,,}"; }
# Display-only: join with commas, newlines inside a name become the text "\n" so one log line cannot be split.
display_join() {
  local out='' first=1 p
  for p in "$@"; do
    [[ $first -eq 1 ]] || out+=','
    out+="${p//$'\n'/\\n}"; first=0
  done
  printf '%s' "$out"
}
valid_utf8() {
  # Strict UTF-8 (RFC 3629) check of "$1", byte by byte in the C locale.
  local LC_ALL=C s="$1" i=0 n b need lo hi
  n=${#s}
  while (( i < n )); do
    printf -v b '%d' "'${s:i:1}"; b=$(( b & 0xFF )); i=$(( i + 1 ))
    if (( b < 0x80 )); then continue
    elif (( b >= 0xC2 && b <= 0xDF )); then need=1; lo=0x80; hi=0xBF
    elif (( b == 0xE0 )); then need=2; lo=0xA0; hi=0xBF
    elif (( b == 0xED )); then need=2; lo=0x80; hi=0x9F
    elif (( b >= 0xE1 && b <= 0xEF )); then need=2; lo=0x80; hi=0xBF
    elif (( b == 0xF0 )); then need=3; lo=0x90; hi=0xBF
    elif (( b == 0xF4 )); then need=3; lo=0x80; hi=0x8F
    elif (( b >= 0xF1 && b <= 0xF3 )); then need=3; lo=0x80; hi=0xBF
    else return 1; fi
    while (( need > 0 )); do
      (( i < n )) || return 1
      printf -v b '%d' "'${s:i:1}"; b=$(( b & 0xFF )); i=$(( i + 1 ))
      (( b >= lo && b <= hi )) || return 1
      lo=0x80; hi=0xBF; need=$(( need - 1 ))
    done
  done
  return 0
}

# ---------------------------------------------------------------- arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec-file) need "$1" "${2-}"; SPEC=$2; shift 2 ;;
    --repo) need "$1" "${2-}"; REPO=$2; shift 2 ;;
    --repo-file) need "$1" "${2-}"; REPO_FILE=$2; shift 2 ;;
    --model) need "$1" "${2-}"; MODEL=$2; shift 2 ;;
    --timeout) need "$1" "${2-}"; TIMEOUT=$2; shift 2 ;;
    --max-budget-usd) need "$1" "${2-}"; MAX_BUDGET_USD=$2; shift 2 ;;
    --allow) need "$1" "${2-}"; ALLOWS+=("$2"); shift 2 ;;
    --attachment) need "$1" "${2-}"; ATTACHMENTS+=("$2"); shift 2 ;;
    --attachment-list) need "$1" "${2-}"; ATTACHMENT_LIST=$2; shift 2 ;;
    --session) need "$1" "${2-}"; SESSION=$2; shift 2 ;;
    --close-session) CLOSE_SESSION=1; shift ;;
    --adopt-changes) ADOPT_CHANGES=1; shift ;;
    --allow-command)
      [[ $# -ge 2 ]] || fail 1 '--allow-command requires a value.'
      (( ALLOW_COMMAND_SET == 0 )) || fail 1 '--allow-command can be given only once (use --allow-command-file for several).'
      ALLOW_COMMAND=$2; ALLOW_COMMAND_SET=1; shift 2 ;;
    --allow-command-file)
      need "$1" "${2-}"
      (( ALLOW_COMMAND_FILE_SET == 0 )) || fail 1 '--allow-command-file can be given only once.'
      ALLOW_COMMAND_FILE=$2; ALLOW_COMMAND_FILE_SET=1; shift 2 ;;
    --allow-all-commands) ALLOW_ALL=1; shift ;;
    *) fail 1 "Unknown option: $1" ;;
  esac
done
OPT_IN=0
if (( ALLOW_COMMAND_SET || ALLOW_COMMAND_FILE_SET || ALLOW_ALL )); then OPT_IN=1; fi

if [[ -n "$REPO" && -n "$REPO_FILE" ]]; then fail 1 "--repo and --repo-file are mutually exclusive."; fi
if [[ -z "$REPO" && -z "$REPO_FILE" ]]; then fail 1 "--repo or --repo-file is required."; fi
if [[ -n "$REPO_FILE" ]]; then
  [[ -f "$REPO_FILE" ]] || fail 1 "--repo-file not found: $REPO_FILE"
  REPO=$(<"$REPO_FILE")
  REPO=${REPO#$'\xef\xbb\xbf'}
  while [[ ${REPO} == *[$' \t\r\n'] ]]; do REPO=${REPO:0:-1}; done
  [[ -n "$REPO" ]] || fail 1 "--repo-file contents are empty."
  valid_utf8 "$REPO" || fail 1 "--repo-file is not valid UTF-8."
fi
if (( CLOSE_SESSION )); then
  [[ -n "$SESSION" ]] || fail 1 '--close-session requires --session.'
  [[ -z "$SPEC" ]] || fail 1 '--close-session cannot be combined with --spec-file.'
  (( ! OPT_IN )) || fail 1 '--allow-command, --allow-command-file and --allow-all-commands cannot be combined with --close-session.'
  (( ${#ATTACHMENTS[@]} == 0 )) && [[ -z "$ATTACHMENT_LIST" ]] || fail 1 '--attachment and --attachment-list cannot be combined with --close-session.'
else
  [[ -n "$SPEC" && -f "$SPEC" ]] || fail 1 "Spec file not found: ${SPEC:-(none; --spec-file is required)}"
fi
if (( ADOPT_CHANGES )) && { [[ -z "$SESSION" ]] || (( CLOSE_SESSION )); }; then
  fail 1 '--adopt-changes is only valid when continuing a session.'
fi
[[ -d "$REPO" ]] || fail 1 "Repository not found: $REPO"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || fail 1 'timeout must be a positive integer'
[[ "$MAX_BUDGET_USD" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] &&
  awk -v v="$MAX_BUDGET_USD" 'BEGIN { exit !(v > 0) }' || fail 1 'budget must be a positive number'
[[ -z "$MODEL" || "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] || fail 1 'model name contains unsafe characters'
[[ -f "$WRAPPER" ]] || fail 1 "Wrapper not found: $WRAPPER"
[[ -f "$VERIFY" ]] || fail 1 "Verification helper not found: $VERIFY"
[[ -f "$SAFETY_FILE" ]] || fail 1 "Safety constraints file not found: $SAFETY_FILE"
command -v git >/dev/null 2>&1 || fail 1 "'git' not found in PATH."

# ---------------------------------------------------------------- opt-in pre-validation (creates nothing)
# claude-wrapper owns the validation (key CLAUDE_ALLOW_DANGEROUS=1 and every command). --allow-command-file is read
# exactly once: copied to a private temp file that both the validation and the real run (and the prompt) use.
if [[ $ALLOW_COMMAND_FILE_SET -eq 1 ]]; then
  [[ -f "$ALLOW_COMMAND_FILE" ]] || fail 1 "Allow command file not found: $ALLOW_COMMAND_FILE"
  ALLOW_COPY=$(mktemp "${TMPDIR:-/tmp}/claude_allow.XXXXXX") || fail 1 'Unable to create temporary allow command file.'
  cp -- "$ALLOW_COMMAND_FILE" "$ALLOW_COPY" || fail 1 "Unable to read allow command file: $ALLOW_COMMAND_FILE"
  ALLOW_COMMAND_FILE=$ALLOW_COPY
fi
OPT_ARGS=()
if (( ALLOW_COMMAND_SET )); then OPT_ARGS+=(--allow-command "$ALLOW_COMMAND"); fi
if (( ALLOW_COMMAND_FILE_SET )); then OPT_ARGS+=(--allow-command-file "$ALLOW_COMMAND_FILE"); fi
if (( ALLOW_ALL )); then OPT_ARGS+=(--allow-all-commands); fi
if (( OPT_IN )); then
  validate_code=0
  bash "$WRAPPER" --validate-exec-opt-in-only "${OPT_ARGS[@]}" || validate_code=$?
  [[ $validate_code -eq 0 ]] || exit "$validate_code"
fi

# ---------------------------------------------------------------- repository
ROOT=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null) || fail 1 "Target is not a Git working tree: $REPO"
ROOT=$(cd "$ROOT" 2>/dev/null && pwd -P) || fail 1 "Could not resolve the repository root: $REPO"
REPO_REAL=$(cd "$REPO" && pwd -P)
[[ "$REPO_REAL" -ef "$ROOT" ]] || fail 1 "Repo must be the Git repository root (top level: $ROOT)."

if [[ -n "$SESSION" ]]; then
  SESSION_DIR=$(dirname -- "$SESSION")
  [[ -d "$SESSION_DIR" ]] || fail 1 "Session directory not found: $SESSION_DIR"
  # The parent is resolved to its real path (follows links) so a linked parent cannot put the session inside the repo.
  SESSION_DIR=$(cd "$SESSION_DIR" && pwd -P)
  SESSION_PATH="$SESSION_DIR/$(basename -- "$SESSION")"
  SNAP_SIDECAR="$SESSION_PATH.snapshot"
  LOCK_PATH="$SESSION_PATH.lock"
  root_l=$(lower "$ROOT")
  for p in "$SESSION_PATH" "$SNAP_SIDECAR" "$LOCK_PATH"; do
    p_l=$(lower "$p")
    [[ "$p_l" != "$root_l" && "$p_l" != "$root_l/"* ]] || fail 1 "Session files must be outside the repository: $SESSION"
  done
  # A link at any of these paths could carry session data somewhere else.
  [[ ! -L "$SESSION_PATH" && ! -L "$SNAP_SIDECAR" && ! -L "$LOCK_PATH" ]] || fail 1 'Session file must not be a link.'
fi

acquire_lock() {
  # Exclusive create (noclobber): never races past a concurrent run's lock.
  local ok=0 info=''
  set -o noclobber
  printf 'pid=%s time=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$LOCK_PATH" 2>/dev/null && ok=1
  set +o noclobber
  if (( ok )); then LOCK_HELD=1; return 0; fi
  [[ -f "$LOCK_PATH" ]] && info=$(cat "$LOCK_PATH" 2>/dev/null || true)
  fail 1 "Session is locked by another run (lock: $LOCK_PATH, $info). Remove the lock file manually if that run is no longer active."
}

if (( CLOSE_SESSION )); then
  acquire_lock
  [[ -f "$SESSION_PATH" ]] || fail 1 "Session file not found: $SESSION"
  rm -f -- "$SESSION_PATH" "$SNAP_SIDECAR"
  printf '[CLAUDE_SESSION] closed path=%s\n' "$SESSION_PATH"
  exit 0
fi
if [[ -n "$SESSION_PATH" ]]; then acquire_lock; fi

# ---------------------------------------------------------------- git guard (reads files only, never calls git)
# A change under .git (config, config.worktree, commondir, hooks/*) can make the next git command run arbitrary code
# (core.fsmonitor, core.pager, diff.external, hooks ...). The state of these files is recorded before the wrapper
# starts and compared right after it exits, before any git command runs.
# Record format (one entry per path, identical in claude-implement.ps1):
#   file <sha256>        a regular file
#   symlink <target>     a symbolic link: never followed (a link to a directory is one entry, not descended into)
#   other                FIFO, device, socket: only the kind, never opened
# Any failure to list, open, hash or resolve something makes guard_collect return 1 (message in GUARD_ERR).
GUARD_ERR=''
declare -A GUARD_STACK=() GUARD_DONE=()
guard_sha() {
  local h
  if command -v sha256sum >/dev/null 2>&1; then h="$(sha256sum -- "$1")" || return 1
  else h="$(shasum -a 256 -- "$1")" || return 1; fi
  h="${h#\\}"; h="${h%% *}"
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf 'file %s' "$h"
}
guard_entry() {
  local f="$1" t
  if [[ -L "$f" ]]; then t="$(readlink -- "$f")" || return 1; printf 'symlink %s' "$t"; return 0; fi
  [[ -d "$f" ]] && return 1
  [[ -f "$f" ]] || { printf 'other'; return 0; }
  guard_sha "$f"
}
# --- config include following (include.path / includeIf.<condition>.path), parsed without git ---
# Mirrors git's config.c: case-insensitive names, "..." subsections, quoted values with \n \t \b \\ \" escapes,
# ; and # comments, backslash-newline continuation, CRLF, leading BOM. Whatever it cannot parse or resolve
# (~user/, %(prefix)/, empty path, a directory target, nesting deeper than 10, a cycle) is a failure.
# includeIf conditions are never evaluated: every target is followed.
guard_is_space() { [[ "$1" == ' ' || "$1" == $'\t' || "$1" == $'\n' || "$1" == $'\r' ]]; }
guard_parse_config() {
  local LC_ALL=C
  local t="$1" n i=0 c sec first name val quote space comment isinc=0
  GUARD_INC=()
  n=${#t}
  while (( i < n )); do
    c="${t:i:1}"
    if guard_is_space "$c"; then i=$((i + 1)); continue; fi
    if [[ "$c" == '#' || "$c" == ';' ]]; then
      while (( i < n )) && [[ "${t:i:1}" != $'\n' ]]; do i=$((i + 1)); done
      continue
    fi
    if [[ "$c" == '[' ]]; then
      i=$((i + 1)); sec=''
      while :; do
        (( i < n )) || return 1
        c="${t:i:1}"; i=$((i + 1))
        if [[ "$c" == ']' ]]; then break; fi
        if guard_is_space "$c"; then
          [[ "$c" != $'\n' ]] || return 1
          while :; do
            (( i < n )) || return 1
            c="${t:i:1}"; i=$((i + 1))
            [[ "$c" != $'\n' ]] || return 1
            guard_is_space "$c" || break
          done
          [[ "$c" == '"' ]] || return 1
          while :; do
            (( i < n )) || return 1
            c="${t:i:1}"; i=$((i + 1))
            [[ "$c" != $'\n' ]] || return 1
            [[ "$c" != '"' ]] || break
            if [[ "$c" == '\' ]]; then
              (( i < n )) || return 1
              c="${t:i:1}"; i=$((i + 1))
              [[ "$c" != $'\n' ]] || return 1
            fi
          done
          (( i < n )) && [[ "${t:i:1}" == ']' ]] || return 1
          i=$((i + 1)); break
        fi
        case "$c" in
          [a-zA-Z0-9.-]) sec+="$c" ;;
          *) return 1 ;;
        esac
      done
      sec="${sec,,}"; first="${sec%%.*}"
      if [[ "$first" == include || "$first" == includeif ]]; then isinc=1; else isinc=0; fi
      continue
    fi
    case "$c" in
      [a-zA-Z]) ;;
      *) return 1 ;;
    esac
    name=''
    while (( i < n )); do
      c="${t:i:1}"
      case "$c" in
        [a-zA-Z0-9-]) name+="$c"; i=$((i + 1)) ;;
        *) break ;;
      esac
    done
    name="${name,,}"
    while (( i < n )) && [[ "${t:i:1}" == ' ' || "${t:i:1}" == $'\t' ]]; do i=$((i + 1)); done
    if (( i >= n )) || [[ "${t:i:1}" == $'\n' ]]; then
      # a variable without a value: git refuses a valueless include path, so do we
      if (( isinc )) && [[ "$name" == path ]]; then return 1; fi
      continue
    fi
    [[ "${t:i:1}" == '=' ]] || return 1
    i=$((i + 1))
    val=''; quote=0; space=0; comment=0
    while :; do
      if (( i >= n )); then c=$'\n'; else c="${t:i:1}"; i=$((i + 1)); fi
      if [[ "$c" == $'\n' ]]; then
        (( quote == 0 )) || return 1
        break
      fi
      if (( comment )); then continue; fi
      if (( quote == 0 )) && guard_is_space "$c"; then
        if [[ -n "$val" ]]; then space=$((space + 1)); fi
        continue
      fi
      if (( quote == 0 )) && [[ "$c" == ';' || "$c" == '#' ]]; then comment=1; continue; fi
      while (( space > 0 )); do val+=' '; space=$((space - 1)); done
      if [[ "$c" == '\' ]]; then
        if (( i >= n )); then c=$'\n'; else c="${t:i:1}"; i=$((i + 1)); fi
        case "$c" in
          $'\n') ;;
          t) val+=$'\t' ;;
          b) val+=$'\b' ;;
          n) val+=$'\n' ;;
          '\') val+='\' ;;
          '"') val+='"' ;;
          *) return 1 ;;
        esac
        continue
      fi
      if [[ "$c" == '"' ]]; then quote=$((1 - quote)); continue; fi
      val+="$c"
    done
    if (( isinc )) && [[ "$name" == path ]]; then GUARD_INC+=("$val"); fi
  done
  return 0
}
guard_resolve_include() {
  # sets GUARD_RESOLVED (git rules: ~/ = home, relative = next to the including file; ~user/ and %(prefix)/ fail)
  local v="$1" from="$2"
  GUARD_RESOLVED=''
  [[ -n "$v" ]] || return 1
  case "$v" in
    '~/'*) [[ -n "${HOME:-}" ]] || return 1; GUARD_RESOLVED="$HOME/${v#\~/}"; return 0 ;;
    '~'*) return 1 ;;
    '%(prefix)/'*) return 1 ;;
  esac
  if [[ "$v" == /* || "$v" =~ ^[A-Za-z]:[\\/] || "$v" == '\\'* ]]; then GUARD_RESOLVED="$v"; else GUARD_RESOLVED="${from%/*}/$v"; fi
  return 0
}
guard_record() {
  # guard_record KEY FILE ARRAYNAME: records a top-level guard file. For a link the content behind it is recorded too,
  # under "KEY (link content)". A directory behind the link fails; a dangling link is "missing".
  local key="$1" f="$2" e
  local -n _gr="$3"
  e="$(guard_entry "$f")" || return 1
  _gr["$key"]="$e"
  [[ -L "$f" ]] || return 0
  if [[ -f "$f" ]]; then
    e="$(guard_sha "$f")" || return 1
    _gr["$key (link content)"]="$e"
  elif [[ -e "$f" ]]; then return 1
  else _gr["$key (link content)"]="missing"; fi
  return 0
}
guard_add_config() {
  # guard_add_config FILE DEPTH ARRAYNAME: parses an already recorded config file and records every include target
  local f="$1" depth="$2" text target v e
  local -n _gg="$3"
  local -a incs
  if (( depth > 10 )); then GUARD_ERR="config include nesting is deeper than 10 at $f"; return 1; fi
  if [[ "${GUARD_STACK[$f]-}" == 1 ]]; then GUARD_ERR="config include cycle at $f"; return 1; fi
  if [[ -n "${GUARD_DONE[$f]+x}" ]]; then return 0; fi
  GUARD_STACK["$f"]=1
  if ! text="$(cat -- "$f" && printf x)"; then GUARD_ERR="cannot read config file $f"; return 1; fi
  text="${text%x}"
  text="${text//$'\r\n'/$'\n'}"
  text="${text#$'\xef\xbb\xbf'}"
  if ! guard_parse_config "$text"; then GUARD_ERR="cannot parse config file $f"; return 1; fi
  incs=("${GUARD_INC[@]+"${GUARD_INC[@]}"}")
  for v in "${incs[@]+"${incs[@]}"}"; do
    guard_resolve_include "$v" "$f" || { GUARD_ERR="cannot resolve include path '$v' in $f"; return 1; }
    target="$GUARD_RESOLVED"
    if [[ -L "$target" ]]; then
      e="$(guard_entry "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
      _gg["$target"]="$e"
      if [[ -f "$target" ]]; then
        e="$(guard_sha "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
        _gg["$target (link content)"]="$e"
        guard_add_config "$target" $((depth + 1)) "$3" || return 1
      elif [[ -e "$target" ]]; then GUARD_ERR="included path is not a file: $target"; return 1
      else _gg["$target (link content)"]="missing"; fi
    elif [[ -f "$target" ]]; then
      e="$(guard_entry "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
      _gg["$target"]="$e"
      guard_add_config "$target" $((depth + 1)) "$3" || return 1
    elif [[ -e "$target" ]]; then GUARD_ERR="included path is not a file: $target"; return 1
    else _gg["$target"]="missing"; fi
  done
  GUARD_STACK["$f"]=0
  GUARD_DONE["$f"]=1
  return 0
}
guard_collect() {
  # guard_collect ARRAYNAME: fills an associative array path -> entry; returns 1 (GUARD_ERR set) on any failure
  local -n _g="$1"
  _g=()
  GUARD_ERR=''
  GUARD_STACK=(); GUARD_DONE=()
  local dot_git="$ROOT/.git" git_dir common text p c f dir name list errf e
  git_dir="$dot_git"
  if [[ -L "$dot_git" || ! -d "$dot_git" ]]; then
    [[ -f "$dot_git" ]] || { GUARD_ERR="cannot read $dot_git"; return 1; }
    guard_record "$dot_git (gitdir file)" "$dot_git" "$1" || { GUARD_ERR="cannot record $dot_git"; return 1; }
    IFS= read -r text <"$dot_git" || [[ -n "$text" ]] || { GUARD_ERR="cannot read $dot_git"; return 1; }
    text="${text%$'\r'}"
    [[ "$text" == gitdir:* ]] || { GUARD_ERR="$dot_git has no gitdir line"; return 1; }
    p="${text#gitdir:}"; p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
    [[ -n "$p" ]] || { GUARD_ERR="$dot_git has an empty gitdir"; return 1; }
    [[ "$p" == /* || "$p" =~ ^[A-Za-z]:[\\/] ]] || p="$ROOT/$p"
    git_dir="$p"
    [[ -d "$git_dir" ]] || { GUARD_ERR="gitdir not found: $git_dir"; return 1; }
  fi
  common="$git_dir"
  if [[ -e "$git_dir/commondir" || -L "$git_dir/commondir" ]]; then
    guard_record "$git_dir/commondir" "$git_dir/commondir" "$1" || { GUARD_ERR="cannot record $git_dir/commondir"; return 1; }
    IFS= read -r c <"$git_dir/commondir" || [[ -n "$c" ]] || { GUARD_ERR="cannot read $git_dir/commondir"; return 1; }
    c="${c%$'\r'}"
    [[ -n "$c" ]] || { GUARD_ERR="commondir is empty: $git_dir/commondir"; return 1; }
    [[ "$c" == /* || "$c" =~ ^[A-Za-z]:[\\/] ]] || c="$git_dir/$c"
    common="$c"
    [[ -d "$common" ]] || { GUARD_ERR="commondir target not found: $common"; return 1; }
  fi
  for dir in "$common" "$git_dir"; do
    for name in config config.worktree; do
      f="$dir/$name"
      if [[ -e "$f" || -L "$f" ]]; then
        guard_record "$f" "$f" "$1" || { GUARD_ERR="cannot record $f"; return 1; }
        guard_add_config "$f" 0 "$1" || return 1
      fi
    done
  done
  if [[ -e "$common/hooks" || -L "$common/hooks" ]]; then
    if [[ -L "$common/hooks" || ! -d "$common/hooks" ]]; then
      # hooks itself is a link (or not a directory): one entry, nothing inside is looked at
      e="$(guard_entry "$common/hooks")" || { GUARD_ERR="cannot record $common/hooks"; return 1; }
      _g["$common/hooks"]="$e"
    else
      _g["$common/hooks"]="dir"
      list="$(mktemp)" || { GUARD_ERR="mktemp failed"; return 1; }
      errf="$list.err"
      # everything that is not a directory (files, links, others); directories are descended into, links are not
      if ! find "$common/hooks" -mindepth 1 ! -type d -print0 >"$list" 2>"$errf"; then
        GUARD_ERR="cannot list $common/hooks"; rm -f "$list" "$errf"; return 1
      fi
      while IFS= read -r -d '' f; do
        e="$(guard_entry "$f")" || { GUARD_ERR="cannot record $f"; rm -f "$list" "$errf"; return 1; }
        _g["$f"]="$e"
      done <"$list"
      rm -f "$list" "$errf"
    fi
  fi
  return 0
}
guard_compare() {
  local -n _b="$1" _a="$2"
  local k
  for k in "${!_b[@]}"; do
    if [[ -z "${_a[$k]+x}" ]]; then printf 'removed: %s\n' "$k"
    elif [[ "${_a[$k]}" != "${_b[$k]}" ]]; then printf 'modified: %s\n' "$k"; fi
  done
  for k in "${!_a[@]}"; do [[ -n "${_b[$k]+x}" ]] || printf 'added: %s\n' "$k"; done
}

# ---------------------------------------------------------------- git status helpers
# Dirty set as repo-relative paths; rename/copy entries carry two NUL fields and both are kept. Fails closed.
dirty_paths() {
  local -n _out="$1"
  _out=()
  local raw_file entry status path
  raw_file=$(mktemp "${TMPDIR:-/tmp}/claude_status.XXXXXX") || fail 1 'Could not create a temporary file.'
  if ! git -C "$ROOT" -c core.excludesFile= status --porcelain=v1 --untracked-files=all -z >"$raw_file" 2>/dev/null; then
    rm -f "$raw_file"
    fail 1 'Could not read Git status.'
  fi
  while IFS= read -r -d '' entry; do
    [[ ${#entry} -ge 3 ]] || continue
    status="${entry:0:2}"
    path="${entry:3}"
    _out+=("$path")
    if [[ "$status" == *[RC]* ]]; then
      IFS= read -r -d '' path || true
      _out+=("$path")
    fi
  done <"$raw_file"
  rm -f "$raw_file"
}
# Sorted unique through NUL-delimited streams only: a path with a newline must never be split.
dedup_sorted() {
  local -n _src="$1" _dst="$2"
  local -A seen=()
  local uniq=() sorted=() p
  for p in "${_src[@]+"${_src[@]}"}"; do
    [[ -n "$p" ]] || continue
    [[ -z "${seen[$p]+x}" ]] || continue
    seen[$p]=1
    uniq+=("$p")
  done
  if (( ${#uniq[@]} > 0 )); then
    mapfile -d '' -t sorted < <(printf '%s\0' "${uniq[@]}" | LC_ALL=C sort -z)
  fi
  _dst=("${sorted[@]+"${sorted[@]}"}")
}

# ---------------------------------------------------------------- session file (bash format; PowerShell uses JSON)
read_session_field() { awk -F= -v key="$2" '$1==key{print substr($0, length($1)+2); exit}' "$1"; }
count_session_field() { awk -F= -v key="$2" '$1==key{c++} END{print c+0}' "$1"; }
read_session_owned() {
  local -n _out="$1"
  local _sfile="$2" enc dec
  _out=()
  while IFS= read -r enc; do
    [[ -n "$enc" ]] || continue
    dec="$(b64d "$enc")" || fail 1 'Session file is invalid: unreadable owned entry.'
    _out+=("$dec")
  done < <(awk -F= '$1=="owned"{print substr($0, length($1)+2)}' "$_sfile")
}
validate_session_schema() {
  # Any line that is not a recognized key=value field invalidates the whole file (fail closed).
  local sfile="$1" line key
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    case "$line" in
      *=*) ;;
      *) fail 1 "Session file is invalid: malformed line: $line" ;;
    esac
    key="${line%%=*}"
    case "$key" in
      version|repo|snapshot|round|owned) ;;
      *) fail 1 "Session file is invalid: unknown field $key" ;;
    esac
  done <"$sfile"
}
validate_owned_path() {
  local p="$1" seg
  local -a segs
  [[ -n "$p" ]] || fail 1 'Session file is invalid: empty owned entry.'
  [[ "$p" != /* && ! "$p" =~ ^[A-Za-z]: ]] || fail 1 "Session file is invalid: owned entry is absolute: $p"
  [[ "$p" != *'\'* ]] || fail 1 "Session file is invalid: owned entry must use forward slashes: $p"
  IFS='/' read -ra segs <<<"$p"
  for seg in "${segs[@]}"; do
    [[ "$seg" != '..' ]] || fail 1 "Session file is invalid: owned entry contains '..': $p"
  done
}
session_write() {
  # session_write PATH SNAPSHOT ROUND OWNED... : written to a temporary file and moved into place
  local sfile="$1" path="$2" round="$3" tmp p
  shift 3
  [[ ! -d "$sfile" ]] || return 1
  tmp="$sfile.tmp.$$"
  {
    printf 'version=1\n'
    printf 'repo=%s\n' "$(b64e "$ROOT")"
    printf 'snapshot=%s\n' "$(b64e "$path")"
    printf 'round=%s\n' "$round"
    for p in "$@"; do
      [[ -n "$p" ]] || continue
      printf 'owned=%s\n' "$(b64e "$p")"
    done
  } >"$tmp" 2>/dev/null && mv -f -- "$tmp" "$sfile" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}
create_exclusive() {
  # fails if the path already exists, so a pre-existing link is never followed
  ( umask 077; set -o noclobber; : >"$1" ) 2>/dev/null || fail 1 "Could not create session file exclusively: $1"
}

IS_CONTINUATION=0
OWNED=()
ROUND=1
if [[ -n "$SESSION_PATH" && -e "$SESSION_PATH" ]]; then
  [[ -f "$SESSION_PATH" ]] || fail 1 "Session path is not a regular file: $SESSION_PATH"
  IS_CONTINUATION=1
  # --- strict integrity validation ---
  first_char=$(head -c 1 -- "$SESSION_PATH" 2>/dev/null || true)
  [[ "$first_char" != '{' ]] ||
    fail 1 'Session file was created by claude-implement.ps1 (JSON format). A session cannot be continued by the other implementation; use the same helper, or close it and start a new session.'
  validate_session_schema "$SESSION_PATH"
  for field in version repo snapshot round; do
    cnt="$(count_session_field "$SESSION_PATH" "$field")"
    [[ "$cnt" -eq 1 ]] || fail 1 "Session file is invalid: duplicated or missing '$field' field."
  done
  [[ "$(read_session_field "$SESSION_PATH" version)" == 1 ]] || fail 1 'Session file is invalid: unsupported version.'
  SREPO="$(b64d "$(read_session_field "$SESSION_PATH" repo)")" || fail 1 'Session file is invalid: unreadable repo field.'
  [[ "$SREPO" == "$ROOT" ]] || fail 1 "Session belongs to a different repository: $SREPO"
  SNAP="$(b64d "$(read_session_field "$SESSION_PATH" snapshot)")" || fail 1 'Session file is invalid: unreadable snapshot field.'
  [[ "$SNAP" == "$SNAP_SIDECAR" ]] || fail 1 "Session file is invalid: unexpected snapshot path: $SNAP"
  [[ -f "$SNAP" && ! -L "$SNAP" ]] || fail 1 "Session snapshot not found: $SNAP"
  SROUND="$(read_session_field "$SESSION_PATH" round)"
  [[ "$SROUND" =~ ^[0-9]+$ && "$SROUND" -ge 1 ]] || fail 1 "Session file is invalid: round is not a positive integer: $SROUND"
  ROUND=$((SROUND + 1))
  read_session_owned OWNED "$SESSION_PATH"
  for p in "${OWNED[@]+"${OWNED[@]}"}"; do validate_owned_path "$p"; done
  if ! grep -Fqx -- $'implementation\tbash' "$SNAP" 2>/dev/null; then
    fail 1 'Session snapshot was not created by the bash implementation (claude-verify.sh). A session cannot be continued by the other implementation.'
  fi
  SNAP_REPO_LINE="$(grep -m1 $'^repo64\t' "$SNAP" 2>/dev/null || true)"
  if [[ -n "$SNAP_REPO_LINE" ]]; then
    SNAP_REPO="$(b64d "${SNAP_REPO_LINE#*$'\t'}")" || fail 1 'Session snapshot is invalid: unreadable repo field.'
    [[ "$SNAP_REPO" == "$ROOT" ]] || fail 1 "Session snapshot belongs to a different repository: $SNAP_REPO"
  fi

  dirty_paths CURRENT_DIRTY
  declare -A OWNED_SET=()
  for p in "${OWNED[@]+"${OWNED[@]}"}"; do OWNED_SET["$p"]=1; done
  OUTSIDE=()
  for p in "${CURRENT_DIRTY[@]+"${CURRENT_DIRTY[@]}"}"; do
    [[ -n "$p" ]] || continue
    [[ -n "${OWNED_SET[$p]+x}" ]] || OUTSIDE+=("$p")
  done
  dedup_sorted OUTSIDE OUTSIDE
  if (( ${#OUTSIDE[@]} > 0 )); then
    (( ADOPT_CHANGES )) || fail 1 "Working tree has changes outside this delegation session: $(display_join "${OUTSIDE[@]}")"
    ADOPTED=("${OWNED[@]+"${OWNED[@]}"}" "${OUTSIDE[@]}")
    dedup_sorted ADOPTED OWNED
    printf '[CLAUDE_SESSION] adopted=%s paths=%s\n' "${#OUTSIDE[@]}" "$(display_join "${OUTSIDE[@]}")"
    printf 'CLAUDE: adopted=%s\n' "$(display_join "${OUTSIDE[@]}")" >&2
  fi
else
  (( ! ADOPT_CHANGES )) || fail 1 '--adopt-changes is only valid when continuing a session.'
  STATUS=$(git -C "$ROOT" -c core.excludesFile= status --porcelain=v1 --untracked-files=all) || fail 1 'Could not read Git status.'
  [[ -z "$STATUS" ]] || fail 1 'Working tree is not clean. Commit or stash changes before delegation.'
  if [[ -n "$SESSION_PATH" ]]; then
    SNAP="$SNAP_SIDECAR"
    # claude-verify would silently overwrite an existing file (or follow a link) at the snapshot path
    [[ ! -e "$SNAP" && ! -L "$SNAP" ]] || fail 1 "Session snapshot already exists: $SNAP"
    SNAP_SIDECAR_NEW=1
  else
    SNAP=$(mktemp "${TMPDIR:-/tmp}/claude_implement_snapshot.XXXXXX") || fail 1 'cannot create snapshot file'
    rm -f -- "$SNAP"
    SNAP_TEMP=1
  fi
  VOUT=$(bash "$VERIFY" snapshot --repo "$ROOT" --snapshot "$SNAP") || fail 1 "Could not create the pre-execution snapshot: $VOUT"
  if [[ -n "$SESSION_PATH" ]]; then
    create_exclusive "$SESSION_PATH"
    session_write "$SESSION_PATH" "$SNAP" 1 || fail 1 "Could not write the session file: $SESSION_PATH"
    SESSION_CREATED=1
  fi
fi

# ---------------------------------------------------------------- instruction file (safety + [opt-in addendum] + spec)
INSTRUCTION=$(mktemp "${TMPDIR:-/tmp}/claude_implement_prompt.XXXXXX") || fail 1 'Could not create the instruction file.'
instr_l=$(lower "$INSTRUCTION"); root_l=$(lower "$ROOT")
[[ "$instr_l" != "$root_l/"* ]] || fail 1 "The temporary directory is inside the repository: $INSTRUCTION"
# Allowed commands for the prompt (lenient read: the wrapper has already validated the same list).
ALLOW_FOR_PROMPT=()
if (( ALLOW_COMMAND_SET )) && [[ -n "$ALLOW_COMMAND" ]]; then ALLOW_FOR_PROMPT+=("$ALLOW_COMMAND"); fi
if (( ALLOW_COMMAND_FILE_SET )) && [[ -f "$ALLOW_COMMAND_FILE" ]]; then
  allow_n=0
  while IFS= read -r allow_line || [[ -n "$allow_line" ]]; do
    allow_n=$((allow_n + 1))
    allow_line="${allow_line%$'\r'}"
    if (( allow_n == 1 )); then allow_line="${allow_line#$'\xef\xbb\xbf'}"; fi
    [[ -n "${allow_line//[ $'\t']/}" ]] || continue
    ALLOW_FOR_PROMPT+=("$allow_line")
  done <"$ALLOW_COMMAND_FILE"
fi
{
  cat -- "$SAFETY_FILE"
  if (( ${#ALLOW_FOR_PROMPT[@]} > 0 || ALLOW_ALL )); then
    printf '\n\n## 実行許可の追記(この呼び出しのみ。第 6 項の例外)\n'
    if (( ALLOW_ALL )); then
      printf '%s\n' '呼び出し元の明示的な指示により、この呼び出しでは Bash の全コマンドの実行が許可されている。'
    fi
    if (( ${#ALLOW_FOR_PROMPT[@]} > 0 )); then
      printf '%s\n' '呼び出し元の明示的な指示により、この呼び出しでは次のコマンドの実行が許可されている(完全一致のみ。引数や形を変えたものは拒否される)。'
      for allow_item in "${ALLOW_FOR_PROMPT[@]}"; do printf -- '- %s\n' "$allow_item"; done
    fi
    printf '%s\n' '許可されたコマンドは、依頼の検証に必要な範囲でだけ実行する。実行した場合は結果を報告し、実行しなかった・できなかったものは `### Verification Plan` に書く。'
    printf '%s' '第 6 項の禁止が緩むのは、ここで許可されたコマンドの実行についてだけである。第 1〜5 項の制約(対象リポジトリ外の変更・読み取り、`.git`・認証情報・`.env` の変更、エージェント向け設定の無断の変更、commit、push、PR 作成、依存追加、破壊的な操作、外部への送信)は変わらない。許可されたコマンドの実行を口実にこれらを行わない。'
  fi
  printf '\n\n---\n\n'
  cat -- "$SPEC"
} >"$INSTRUCTION" || fail 1 'Could not write the instruction file.'

# ---------------------------------------------------------------- wrapper
ARGS=(--prompt-file "$INSTRUCTION" --workdir "$ROOT" --agent-mode accept-edits --timeout "$TIMEOUT" --max-budget-usd "$MAX_BUDGET_USD")
[[ -z "$MODEL" ]] || ARGS+=(--model "$MODEL")
for media in "${ATTACHMENTS[@]+"${ATTACHMENTS[@]}"}"; do ARGS+=(--attachment "$media"); done
[[ -z "$ATTACHMENT_LIST" ]] || ARGS+=(--attachment-list "$ATTACHMENT_LIST")
ARGS+=("${OPT_ARGS[@]+"${OPT_ARGS[@]}"}")
if (( ${#ALLOWS[@]} > 0 )); then
  ARGS+=(--no-secret-deny)
  printf 'CLAUDE: --allow given: the secret-read deny list is disabled for this run (approved protected files must be editable).\n' >&2
fi

# Git guard: record now (Claude has not started). A failure to record stops without starting Claude (exit 7);
# a failure to compare afterwards counts as a change (exit 6).
declare -A GUARD_BEFORE=() GUARD_AFTER=()
if ! guard_collect GUARD_BEFORE; then
  printf 'CLAUDE: git guard: cannot record the Git control files: %s\n' "$GUARD_ERR" >&2
  printf '[CLAUDE_GIT_GUARD_FAILED] The state of the files that control Git execution could not be recorded, so Claude was not started and no further git command was run. %s\n' "$GUARD_ERR"
  exit 7
fi
run_code=0
bash "$WRAPPER" "${ARGS[@]}" || run_code=$?
if guard_collect GUARD_AFTER; then GUARD_CHANGES="$(guard_compare GUARD_BEFORE GUARD_AFTER)"
else GUARD_CHANGES="unverifiable: $GUARD_ERR"; fi
if [[ -n "$GUARD_CHANGES" ]]; then
  while IFS= read -r guard_line; do printf 'CLAUDE: git guard: %s\n' "$guard_line" >&2; done <<<"$GUARD_CHANGES"
  printf '[CLAUDE_GIT_CONFIG_CHANGED] Files that control Git execution changed during the run, so no git command was run (no verification, no session update; the working tree was left as is). Changed: %s\n' "$(printf '%s' "$GUARD_CHANGES" | tr '\n' ';' | sed 's/;/; /g; s/; $//')"
  exit 6
fi

# ---------------------------------------------------------------- verification
VERIFY_ARGS=(check --repo "$ROOT" --snapshot "$SNAP")
for allow in "${ALLOWS[@]+"${ALLOWS[@]}"}"; do VERIFY_ARGS+=(--allow "$allow"); done
check_code=0
bash "$VERIFY" "${VERIFY_ARGS[@]}" || check_code=$?

# Exit precedence (most severe first): session write failure (4) > verify failure > wrapper failure > 0
session_write_failed=0
if [[ -n "$SESSION_PATH" ]]; then
  dirty_paths FINAL_DIRTY
  NEW_OWNED_RAW=("${OWNED[@]+"${OWNED[@]}"}" "${FINAL_DIRTY[@]+"${FINAL_DIRTY[@]}"}")
  dedup_sorted NEW_OWNED_RAW NEW_OWNED
  if session_write "$SESSION_PATH" "$SNAP" "$ROUND" "${NEW_OWNED[@]+"${NEW_OWNED[@]}"}"; then
    printf '[CLAUDE_SESSION] round=%s owned=%s path=%s\n' "$ROUND" "${#NEW_OWNED[@]}" "$SESSION_PATH"
    printf 'CLAUDE: owned=%s\n' "$(display_join "${NEW_OWNED[@]+"${NEW_OWNED[@]}"}")" >&2
  else
    session_write_failed=1
  fi
fi
if (( session_write_failed )); then
  fail 4 "Could not update session file $SESSION_PATH (wrapper_exit=$run_code verify_exit=$check_code)"
fi
[[ $check_code -eq 0 ]] || fail "$check_code" 'Post-execution verification failed. Changes were not rolled back.'
[[ $run_code -eq 0 ]] || fail "$run_code" "Claude run failed with exit code $run_code. See the wrapper output above."
exit 0
