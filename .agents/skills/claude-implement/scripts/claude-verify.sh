#!/usr/bin/env bash
set -uo pipefail

fail() { printf '[CLAUDE_VERIFY_ERROR] %s\n' "$1"; exit 2; }
command_name=${1:-}; shift || true
repo= repo_file= snapshot=; allows=()
while (($#)); do
  case "$1" in
    --repo) (($# >= 2)) || fail "missing --repo value"; repo=$2; shift 2 ;;
    --repo-file) (($# >= 2)) || fail "missing --repo-file value"; repo_file=$2; shift 2 ;;
    --snapshot) (($# >= 2)) || fail "missing --snapshot value"; snapshot=$2; shift 2 ;;
    --allow) (($# >= 2)) || fail "missing --allow value"; allows+=("$2"); shift 2 ;;
    *) fail "unknown option: $1" ;;
  esac
done
[[ $command_name == snapshot || $command_name == check ]] || fail "command must be snapshot or check"
if [[ -n $repo && -n $repo_file ]]; then fail "--repo and --repo-file are mutually exclusive"; fi
if [[ -z $repo && -z $repo_file ]]; then fail "--repo or --repo-file is required"; fi
if [[ -n $repo_file ]]; then
  [[ -f $repo_file ]] || fail "--repo-file not found: $repo_file"
  repo=$(<"$repo_file")
  while [[ ${repo} == *[$' \t\r\n'] ]]; do repo=${repo:0:-1}; done
  [[ -n $repo ]] || fail "--repo-file contents are empty"
fi
[[ -n $snapshot ]] || fail "--snapshot is required"
repo=$(cd "$repo" 2>/dev/null && pwd -P) || fail "repository not found"
top=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) || fail "not a Git repository"
top=$(cd "$top" 2>/dev/null && pwd -P) || fail "could not canonicalize repository root"
[[ $top == "$repo" ]] || fail "Repo must be the Git repository root"
snapshot_dir=$(dirname "$snapshot")
snapshot_name=$(basename "$snapshot")
snapshot_dir=$(cd "$snapshot_dir" 2>/dev/null && pwd -P) || fail "Snapshot directory does not exist"
snapshot="$snapshot_dir/$snapshot_name"
[[ $snapshot != "$repo"/* ]] || fail "Snapshot must be stored outside the repository"

is_protected() {
  local p=${1//\\//}
  local n=${p##*/}
  [[ $p == .git/config || $p == .git/config.worktree || $p == .git/hooks/* || $p == .git/refs/* ||
     $p == .git/packed-refs || $p == .git/info/exclude || $n == .env || $n == .env.* ||
     $n == *.pem || $n == *.key || $n == *.p12 || $n == *.pfx ]]
}

resolve_link() {
  local link=$1 resolved
  if resolved=$(readlink -f -- "$link" 2>/dev/null) && [[ -n $resolved ]]; then
    printf '%s\n' "$resolved"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$link"
  elif command -v python >/dev/null 2>&1; then
    python -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$link"
  else
    return 1
  fi
}

assert_snapshot_safe() {
  local modules p rel target
  [[ ! -e "$repo/.gitmodules" ]] ||
    fail "repository contains submodules; not supported by claude-verify"
  modules=$(git -C "$repo" rev-parse --path-format=absolute --git-path modules 2>/dev/null) ||
    fail "could not locate submodule metadata"
  if [[ -d $modules ]] && find "$modules" -mindepth 1 -maxdepth 1 -type d -print -quit | grep -q .; then
    fail "repository contains submodules; not supported by claude-verify"
  fi
  while IFS= read -r -d '' p; do
    rel=${p#"$repo"/}
    target=$(resolve_link "$p") ||
      fail "cannot resolve symlink target: $rel"
    case "$target" in
      "$repo"|"$repo"/*) ;;
      *) fail "symlink escapes repository: $rel -> $target" ;;
    esac
  done < <(find "$repo" -path "$repo/.git" -prune -o -type l -print0)
}

emit_protected() {
  local p=$1 rel=$2 kind=file hash
  if [[ -L $p ]]; then kind=symlink; hash=$(printf %s "$(readlink "$p")" | sha256sum | cut -d' ' -f1)
  else hash=$(sha256sum "$p" | cut -d' ' -f1) || return 1; fi
  printf 'protected\t%s\t%s\t%s\n' "$(printf %s "$rel" | base64 | tr -d '\r\n')" "$kind" "$hash"
}

emit_state() {
  local out=$1 p rel kind hash gp name dir
  {
    printf 'version\t2\nimplementation\tbash\nrepo64\t%s\n' "$(printf %s "$repo" | base64 | tr -d '\r\n')"
    printf 'head\t'; git -C "$repo" rev-parse HEAD
    printf 'branch\t'; git -C "$repo" symbolic-ref --quiet --short HEAD || true
    printf 'status64\t'; git -C "$repo" -c core.excludesFile= -c core.quotepath=true status --porcelain=v1 --untracked-files=all |
      base64 | tr -d '\r\n'; printf '\n'
    while IFS= read -r -d '' p; do
      rel=${p#"$repo"/}
      if is_protected "$rel"; then
        kind=file
        if [[ -L $p ]]; then kind=symlink; hash=$(printf %s "$(readlink "$p")" | sha256sum | cut -d' ' -f1)
        else hash=$(sha256sum "$p" | cut -d' ' -f1) || return 1; fi
        printf 'protected\t%s\t%s\t%s\n' "$(printf %s "$rel" | base64 | tr -d '\r\n')" "$kind" "$hash"
      fi
    done < <(find "$repo" -path "$repo/.git" -prune -o \( -type f -o -type l \) -print0)
    git_hooks=$(git -C "$repo" rev-parse --path-format=absolute --git-path hooks) || return 1
    git_refs=$(git -C "$repo" rev-parse --path-format=absolute --git-path refs) || return 1
    for name in config config.worktree packed-refs info/exclude; do
      gp=$(git -C "$repo" rev-parse --path-format=absolute --git-path "$name") || return 1
      if [[ -e $gp || -L $gp ]]; then emit_protected "$gp" ".git/$name" || return 1; fi
    done
    for dir in hooks refs; do
      if [[ $dir == hooks ]]; then gp=$git_hooks; else gp=$git_refs; fi
      [[ -d $gp ]] || continue
      while IFS= read -r -d '' p; do
        emit_protected "$p" ".git/$dir/${p#"$gp"/}" || return 1
      done < <(find "$gp" \( -type f -o -type l \) -print0)
    done
  } | LC_ALL=C sort > "$out"
}

if [[ $command_name == snapshot ]]; then
  ((${#allows[@]} == 0)) || fail "allow is valid only with check"
  assert_snapshot_safe
  emit_state "$snapshot" || fail "could not create snapshot"
  printf '[CLAUDE_VERIFY_OK] snapshot created\n'
  exit 0
fi
[[ -f $snapshot ]] || fail "Snapshot not found"
grep -Fqx $'implementation\tbash' "$snapshot" || fail "Snapshot implementation mismatch"
grep -Fqx $'version\t2' "$snapshot" || fail "Snapshot version mismatch"
grep -Fqx "$(printf 'repo64\t%s' "$(printf %s "$repo" | base64 | tr -d '\r\n')")" "$snapshot" ||
  fail "Snapshot repository mismatch"
current=$(mktemp) || fail "could not create temporary file"
trap 'rm -f "$current"' EXIT
emit_state "$current" || fail "could not inspect repository"

violations=()
for key in head branch; do
  [[ $(grep "^$key	" "$snapshot" || true) == $(grep "^$key	" "$current" || true) ]] ||
    violations+=("$key changed")
done
if [[ $(grep $'^status64\t' "$snapshot" || true) != $(grep $'^status64\t' "$current" || true) ]]; then
  printf '[CLAUDE_VERIFY_OK] working tree status changed\n'
fi
printf '### git status --porcelain=v1 --untracked-files=all\n'
git -C "$repo" -c core.excludesFile= -c core.quotepath=true status --porcelain=v1 --untracked-files=all
printf '### git diff HEAD --stat\n'
git -C "$repo" diff HEAD --stat
contains_exact() {
  local wanted=$1 item
  shift
  for item in "$@"; do [[ $item == "$wanted" ]] && return 0; done
  return 1
}
is_customization() {
  local p=/$1 n=${1##*/}
  case "$p" in
    */.claude/*|*/.agents/*|*/.agent/*|*/_agents/*|*/_agent/*|*/.codex/*|*/.gemini/*|*/.github/workflows/*) return 0 ;;
  esac
  case "$n" in CLAUDE.md|CLAUDE.local.md|AGENTS.md|GEMINI.md|.mcp.json) return 0 ;; esac
  return 1
}
status_paths=()
while IFS= read -r -d '' entry; do
  status_paths+=("${entry:3}")
  if [[ ${entry:0:2} == *[RC]* ]]; then IFS= read -r -d '' entry && status_paths+=("$entry"); fi
done < <(git -C "$repo" -c core.excludesFile= status --porcelain=v1 -z --untracked-files=all)
warned=()
for p in "${status_paths[@]}"; do
  if is_customization "$p" && ! contains_exact "$p" "${warned[@]}"; then
    warned+=("$p"); printf '[CLAUDE_VERIFY_CUSTOMIZATION] %s\n' "$p"
  fi
done
mapfile -t changed_lines < <(LC_ALL=C comm -3 \
  <(grep $'^protected\t' "$snapshot" | LC_ALL=C sort || true) \
  <(grep $'^protected\t' "$current" | LC_ALL=C sort || true))
changed=()
for line in "${changed_lines[@]}"; do
  line=${line#$'\t'}
  encoded=$(printf %s "$line" | cut -f2)
  path=$(printf %s "$encoded" | base64 -d) || fail "invalid protected path in snapshot"
  contains_exact "$path" "${changed[@]}" || changed+=("$path")
done
allowed=()
for p in "${allows[@]}"; do
  p=${p//\\//}
  [[ $p != /* && $p != *"/../"* && $p != ../* && $p != */.. &&
     $p != *[\*\?\[\]]* && $p != */ ]] || fail "Invalid or overbroad allow path: $p"
  is_protected "$p" || fail "Invalid or overbroad allow path: $p"
  contains_exact "$p" "${changed[@]}" || fail "Invalid or overbroad allow path: $p"
  allowed+=("$p")
done
for p in "${changed[@]}"; do
  if contains_exact "$p" "${allowed[@]}"; then
    printf '[CLAUDE_VERIFY_ALLOWED] protected change: %s\n' "$p"
  else
    violations+=("protected change: $p")
  fi
done
if ((${#violations[@]})); then
  printf '[CLAUDE_VERIFY_VIOLATION] %s\n' "${violations[@]}"
  exit 1
fi
printf '[CLAUDE_VERIFY_OK] no unapproved changes\n'
