# Tests for claude-implement.ps1 with the fake claude CLI only (the real CLI is never called).
# ASCII only: non-ASCII test strings are built from base64 (UTF-8) or code points.
$ErrorActionPreference = "Continue"
$Script = Join-Path (Split-Path $PSScriptRoot -Parent) "claude-implement.ps1"
$Root = Join-Path ([IO.Path]::GetTempPath()) ("claude_impl_test_" + [guid]::NewGuid().ToString("N"))
$Repo = Join-Path $Root "repo"
$Spec = Join-Path $Root "spec.txt"
$SessionDir = Join-Path $Root "sess"
$Session = Join-Path $SessionDir "session.json"
$Utf8 = New-Object Text.UTF8Encoding($false)
$oldPath = $env:PATH
$RealGit = (Get-Command git -ErrorAction Stop).Source
$passed = 0
$failed = 0
function B64([string]$s) { return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
$JaSafety = B64 "5qyh44Gu5a6J5YWo5Yi257SE44KS5b+F44Ga5a6I44Gj44Gm44GP44Gg44GV44GE"   # first line of the safety text
$JaAddendum = B64 "5a6f6KGM6Kix5Y+v44Gu6L+96KiY"
$JaItems15 = B64 "56ysIDHjgJw1IOmgheOBruWItue0hA=="
$JaAllCmds = B64 "QmFzaCDjga7lhajjgrPjg57jg7Pjg4k="
$JaWord = B64 "5pel5pys6Kqe"
$JaSpec = B64 "UkVBRE1FIOOCkuS9nOaIkOOBmeOCiw=="

function Write-Utf8([string]$Path, [string]$Text) {
    [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, $Utf8)
}
function Quote-TestArg {
    param([string]$Value)
    if ($Value -notmatch '[\s"]' -and $Value -ne "") { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}
function Assert-True { param($Condition, [string]$Message) if (-not $Condition) { throw $Message } }
$Only = @($args)   # optional: run only the tests whose name contains one of the arguments
function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    if ($Only.Count -gt 0 -and -not (@($Only | Where-Object { $Name -like "*$_*" }).Count)) { return }
    try { & $Body; $script:passed++; Write-Host "PASS $Name" }
    catch { $script:failed++; Write-Host "FAIL $Name -- $_" }
}

# Runs the helper in a child powershell (like a real caller). $Env sets variables for this call only.
function Invoke-Helper {
    param([string[]]$Arguments, [hashtable]$Env = @{})
    foreach ($f in @($env:FAKE_ARGS, $env:FAKE_STDIN, $env:FAKE_CWD, $env:FAKE_ENV, $env:FAKE_SETTINGS, $env:FAKE_MARK_FILE)) {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
    $saved = @{}
    foreach ($key in $Env.Keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key); [Environment]::SetEnvironmentVariable($key, [string]$Env[$key]) }
    try {
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = (Get-Command powershell).Source
        $parts = @("-ExecutionPolicy", "Bypass", "-NoProfile", "-File", $Script) + $Arguments
        $info.Arguments = ($parts | ForEach-Object { Quote-TestArg $_ }) -join " "
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $Utf8
        $info.StandardErrorEncoding = $Utf8
        $p = [Diagnostics.Process]::Start($info)
        $errTask = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        return @{ Code = $p.ExitCode; Out = ($out -replace "`r`n", "`n").TrimEnd("`n"); Err = ($errTask.Result -replace "`r`n", "`n").TrimEnd("`n") }
    } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
}
function Invoke-Impl { param([string[]]$Extra = @(), [hashtable]$Env = @{}) return (Invoke-Helper (@("-SpecFile", $Spec, "-Repo", $Repo, "-Timeout", "60") + $Extra) $Env) }
function Git { & $RealGit -C $Repo @args 2>&1 | Out-Null }
function New-TestRepo {
    Remove-Item -LiteralPath $Repo -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $SessionDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $Repo, $SessionDir -Force | Out-Null
    & $RealGit -C $Repo init -q
    Git config user.email "test@example.invalid"
    Git config user.name "Test"
    Git config core.autocrlf false
    foreach ($n in @("base.txt", ".env.example", ".env.sample")) { Write-Utf8 (Join-Path $Repo $n) "base" }
    Git add -A
    Git commit -qm base
}
function Get-Args { return @(Get-Content -LiteralPath $env:FAKE_ARGS -Encoding UTF8) }
function Get-Stdin { return [IO.File]::ReadAllText($env:FAKE_STDIN, $Utf8) }
function Get-SettingsText { return ((Get-Content -LiteralPath $env:FAKE_SETTINGS -Raw -Encoding UTF8) -replace "[`r`n]", "") }
function Test-FakeRan { return (Test-Path -LiteralPath $env:FAKE_ARGS) }
function Test-RepoClean { return (-not (& $RealGit -C $Repo status --porcelain=v1 --untracked-files=all)) }
function Test-NothingCreated { return (-not (Test-Path -LiteralPath $Session) -and -not (Test-Path -LiteralPath "$Session.snapshot") -and -not (Test-Path -LiteralPath "$Session.lock")) }
function Get-GitCallsAfterFake {
    if (-not (Test-Path -LiteralPath $env:FAKE_MARK_FILE)) { return -1 }
    $lines = @(Get-Content -LiteralPath $env:FAKE_MARK_FILE)
    $idx = [Array]::IndexOf($lines, "CLAUDE-RAN")
    if ($idx -lt 0) { return -1 }
    return @($lines | Select-Object -Skip ($idx + 1) | Where-Object { $_ -like "git *" }).Count
}
function Get-NoShimPath { return ($oldPath) }

try {
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    Write-Utf8 $Spec $JaSpec
    # git shim: logs every call (cmd.exe cannot carry non-ASCII arguments, so the unicode test runs without it)
    $ShimDir = Join-Path $Root "shim"
    New-Item -ItemType Directory -Path $ShimDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $ShimDir "git.cmd"), "@echo off`r`nif defined FAKE_MARK_FILE echo git %*>>`"%FAKE_MARK_FILE%`"`r`n`"$RealGit`" %*`r`n", (New-Object Text.ASCIIEncoding))
    $env:PATH = "$ShimDir;$PSScriptRoot;$oldPath"
    $env:FAKE_ARGS = Join-Path $Root "args.txt"
    $env:FAKE_STDIN = Join-Path $Root "stdin.txt"
    $env:FAKE_CWD = Join-Path $Root "cwd.txt"
    $env:FAKE_ENV = Join-Path $Root "env.txt"
    $env:FAKE_SETTINGS = Join-Path $Root "settings.txt"
    $env:FAKE_MARK_FILE = Join-Path $Root "mark.txt"
    $env:CLAUDE_WRAPPER_CONFIG = Join-Path $Root "no-such.conf"
    foreach ($name in @("CLAUDE_ALLOW_DANGEROUS", "CLAUDE_WRAPPER_MODEL", "FAKE_WRITE_FILES", "FAKE_APPEND_FILES", "FAKE_DIR_PATHS")) {
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $env:FAKE_MODE = "success"

    Test-Case "happy path" {
        New-TestRepo
        $r = Invoke-Impl
        Assert-True ($r.Code -eq 0) "exit $($r.Code): $($r.Out) $($r.Err)"
        Assert-True ($r.Out -match "fake response") "response not streamed"
        Assert-True ($r.Out -match "\[CLAUDE_VERIFY_OK\] no unapproved changes") "verify did not run"
        $a = Get-Args
        foreach ($required in @("--safe-mode", "--restricted", "--permission-mode", "acceptEdits", "--permission-prompts", "none", "Read,Edit,Write,Glob,Grep", "--no-session-persistence")) {
            Assert-True ($a -contains $required) "missing argv: $required"
        }
        $stdin = Get-Stdin
        Assert-True ($stdin.Contains($JaSafety)) "safety text missing"
        Assert-True ($stdin.Contains($JaSpec)) "spec missing"
        Assert-True (-not $stdin.Contains($JaAddendum)) "addendum without opt-in"
        $settings = Get-SettingsText
        Assert-True ($settings.Contains('Read(**/.env)') -and $settings.Contains('"allow":[]')) "settings: $settings"
        Assert-True ((Get-Content -LiteralPath $env:FAKE_ENV) -match "absent") "key leaked to claude"
        Assert-True ($r.Out -notmatch "\[CLAUDE_SESSION\]") "session output without --session"
    }
    Test-Case "instruction layout is safety + separator + spec" {
        New-TestRepo
        $r = Invoke-Impl
        $safety = [IO.File]::ReadAllText((Join-Path (Split-Path $PSScriptRoot -Parent) "claude-implement-safety.txt"), $Utf8)
        $expected = $safety + "`n`n---`n`n" + $JaSpec
        # the wrapper reads the prompt file as text and passes it through unchanged
        Assert-True ((Get-Stdin).Replace("`r`n", "`n").TrimEnd() -eq $expected.Replace("`r`n", "`n").TrimEnd()) "stdin differs from safety + spec"
    }
    Test-Case "model is forwarded, unsafe model rejected" {
        New-TestRepo
        $r = Invoke-Impl @("-Model", "claude-test-1")
        Assert-True ($r.Code -eq 0 -and ((Get-Args) -contains "claude-test-1")) "model not forwarded"
        $r = Invoke-Impl @("-Model", "bad name")
        Assert-True ($r.Code -eq 1 -and -not (Test-FakeRan)) "unsafe model accepted"
    }
    Test-Case "default budget is 1.00" {
        New-TestRepo
        $r = Invoke-Impl
        $a = Get-Args
        $i = [Array]::IndexOf([object[]]$a, "--max-budget-usd")
        Assert-True ($i -ge 0 -and [decimal]::Parse($a[$i + 1], [Globalization.CultureInfo]::InvariantCulture) -eq 1) "budget: $($a[$i + 1])"
    }
    Test-Case "dirty tree rejected" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo "dirty.txt") "dirty"
        $r = Invoke-Impl
        Assert-True ($r.Code -eq 1 -and $r.Out -match "\[CLAUDE_IMPLEMENT_ERROR\]" -and $r.Err -match "not clean") "$($r.Out) $($r.Err)"
        Assert-True (-not (Test-FakeRan)) "fake ran on a dirty tree"
    }
    Test-Case "argument errors" {
        New-TestRepo
        Assert-True ((Invoke-Helper @("-Repo", $Repo)).Code -eq 1) "spec required"
        Assert-True ((Invoke-Helper @("-SpecFile", $Spec)).Code -eq 1) "repo required"
        Assert-True ((Invoke-Impl @("-Timeout", "0")).Code -eq 1) "timeout 0"
        Assert-True ((Invoke-Impl @("-MaxBudgetUsd", "0")).Code -eq 1) "budget 0"
        Assert-True ((Invoke-Helper @("-SpecFile", (Join-Path $Root "nope"), "-Repo", $Repo)).Code -eq 1) "missing spec"
        $notRepo = Join-Path $Root "notrepo"
        New-Item -ItemType Directory -Path $notRepo -Force | Out-Null
        Assert-True ((Invoke-Helper @("-SpecFile", $Spec, "-Repo", $notRepo)).Code -eq 1) "not a repo"
        Assert-True (-not (Test-FakeRan)) "fake ran"
    }
    Test-Case "subdirectory of the repository is rejected" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo "sub\f.txt") "x"
        Git add -A; Git commit -qm sub
        $r = Invoke-Helper @("-SpecFile", $Spec, "-Repo", (Join-Path $Repo "sub"))
        Assert-True ($r.Code -eq 1 -and $r.Err -match "repository root" -and -not (Test-FakeRan)) "$($r.Out) $($r.Err)"
    }
    Test-Case "repo-file cases" {
        New-TestRepo
        $rf = Join-Path $Root "repo.txt"
        Write-Utf8 $rf ($Repo + "`r`n")
        $r = Invoke-Helper @("-SpecFile", $Spec, "-RepoFile", $rf, "-Timeout", "60")
        Assert-True ($r.Code -eq 0) "repo-file: $($r.Out) $($r.Err)"
        $r = Invoke-Helper @("-SpecFile", $Spec, "-Repo", $Repo, "-RepoFile", $rf)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "mutually exclusive") "exclusive"
        $r = Invoke-Helper @("-SpecFile", $Spec, "-RepoFile", (Join-Path $Root "missing.txt"))
        Assert-True ($r.Code -eq 1) "missing repo-file"
        Write-Utf8 (Join-Path $Root "empty.txt") ""
        $r = Invoke-Helper @("-SpecFile", $Spec, "-RepoFile", (Join-Path $Root "empty.txt"))
        Assert-True ($r.Code -eq 1) "empty repo-file"
        [IO.File]::WriteAllBytes((Join-Path $Root "bad.txt"), [byte[]](0xFF, 0xFE, 0xFA))
        $r = Invoke-Helper @("-SpecFile", $Spec, "-RepoFile", (Join-Path $Root "bad.txt"))
        Assert-True ($r.Code -eq 1 -and $r.Err -match "UTF-8") "invalid utf-8: $($r.Err)"
    }
    Test-Case "unicode and space repo path through -RepoFile" {
        New-TestRepo
        $uni = Join-Path $Root ($JaWord + " repo")
        Remove-Item -LiteralPath $uni -Recurse -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $Repo -Destination $uni
        try {
            $rf = Join-Path $Root "uni.txt"
            Write-Utf8 $rf $uni
            $r = Invoke-Helper @("-SpecFile", $Spec, "-RepoFile", $rf, "-Timeout", "60") @{ PATH = "$PSScriptRoot;$oldPath" }
            Assert-True ($r.Code -eq 0) "unicode path: $($r.Out) $($r.Err)"
        } finally { Move-Item -LiteralPath $uni -Destination $Repo }
    }

    Test-Case "allow: approved change passes, second protected change is a violation" {
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_MODE = "edit-env-example" }
        Assert-True ($r.Code -eq 1 -and $r.Out -match "\[CLAUDE_VERIFY_VIOLATION\]" -and $r.Out -match "\[CLAUDE_IMPLEMENT_ERROR\]") "no allow: $($r.Code) $($r.Out)"
        Assert-True ((Get-SettingsText).Contains('Read(**/.env)')) "deny list missing without --allow"
        Git checkout -q -- .env.example
        $r = Invoke-Impl @("-Allow", ".env.example") @{ FAKE_MODE = "edit-env-example" }
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_VERIFY_ALLOWED\] protected change: \.env\.example") "allowed: $($r.Code) $($r.Out) $($r.Err)"
        Assert-True ((Get-SettingsText).Contains('"deny":[]')) "deny list not emptied: $(Get-SettingsText)"
        Assert-True ($r.Err -match "-Allow given") "stderr note missing"
        Git checkout -q -- .env.example
        $r = Invoke-Impl @("-Allow", ".env.example") @{ FAKE_WRITE_FILES = ".env.example|.env.sample" }
        Assert-True ($r.Code -eq 1 -and $r.Out -match "\[CLAUDE_VERIFY_VIOLATION\] protected change: \.env\.sample") "second change: $($r.Code) $($r.Out)"
        Git checkout -q -- .env.example .env.sample
        $r = Invoke-Impl @("-Allow", ".env.example,.env.sample") @{ FAKE_WRITE_FILES = ".env.example|.env.sample" }
        Assert-True ($r.Code -eq 0) "comma-separated allow: $($r.Code) $($r.Out)"
    }
    Test-Case "attachments: -Attachment and -AttachmentList" {
        New-TestRepo
        $png = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4, 5, 6, 7, 8)
        $a = Join-Path $Root "a.png"; $b = Join-Path $Root "b b.png"
        [IO.File]::WriteAllBytes($a, $png); [IO.File]::WriteAllBytes($b, $png)
        $r = Invoke-Impl @("-Attachment", $a)
        Assert-True ($r.Code -eq 0 -and ((Get-Args) -contains "--add-dir") -and (Get-Stdin).Contains("media-001.png")) "single: $($r.Out) $($r.Err)"
        $list = Join-Path $Root "list.txt"
        Write-Utf8 $list ($a + "`n" + $b + "`n")
        $r = Invoke-Impl @("-AttachmentList", $list)
        Assert-True ($r.Code -eq 0 -and (Get-Stdin).Contains("media-002.png")) "list: $($r.Out) $($r.Err)"
        $r = Invoke-Impl @("-Attachment", (Join-Path $Root "missing.png"))
        Assert-True ($r.Code -eq 1 -and $r.Out -match "\[CLAUDE_WRAPPER_ERROR\]") "missing attachment"
    }
    Test-Case "wrapper failure codes propagate and verify still runs" {
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_MODE = "budget" }
        Assert-True ($r.Code -eq 3 -and $r.Out -match "### git status" -and $r.Out -match "used up --max-budget-usd" -and $r.Out -match "\[CLAUDE_IMPLEMENT_ERROR\] Claude run failed with exit code 3") "budget: $($r.Code) $($r.Out)"
        $r = Invoke-Helper @("-SpecFile", $Spec, "-Repo", $Repo, "-Timeout", "2") @{ FAKE_MODE = "hang" }
        Assert-True ($r.Code -eq 2 -and $r.Out -match "partial answer" -and $r.Out -match "### git status") "timeout: $($r.Code) $($r.Out)"
    }
    Test-Case "denied actions and customization warnings pass through" {
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_MODE = "denied-text" }
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_DENIED_ACTIONS\] tool=Write" -and $r.Out -match "\[CLAUDE_DENIED_ACTIONS\] tool=Bash") "denied: $($r.Out)"
        $r = Invoke-Impl @() @{ FAKE_WRITE_FILES = "AGENTS.md" }
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_VERIFY_CUSTOMIZATION\] AGENTS.md") "customization: $($r.Out)"
    }

    # ---------------------------------------------------------------- git guard
    Test-Case "git guard: .git/config change -> exit 6, no verify, no git after the run" {
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_APPEND_FILES = ".git/config" }
        Assert-True ($r.Code -eq 6 -and $r.Out -match "\[CLAUDE_GIT_CONFIG_CHANGED\]") "$($r.Code) $($r.Out)"
        Assert-True ($r.Out -notmatch "\[CLAUDE_VERIFY" -and $r.Out -notmatch "### git status" -and $r.Out -notmatch "\[CLAUDE_IMPLEMENT_ERROR\]") "verify output present"
        Assert-True ($r.Err -match "CLAUDE: git guard: modified:") "stderr: $($r.Err)"
        Assert-True ((Get-GitCallsAfterFake) -eq 0) "git was called after the fake: $(Get-GitCallsAfterFake)"
    }
    Test-Case "git guard: new hook and config.worktree -> exit 6" {
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_WRITE_FILES = ".git/hooks/pre-commit" }
        Assert-True ($r.Code -eq 6 -and $r.Err -match "added:" -and (Get-GitCallsAfterFake) -eq 0) "hook: $($r.Code) $($r.Err)"
        New-TestRepo
        $r = Invoke-Impl @() @{ FAKE_WRITE_FILES = ".git/config.worktree" }
        Assert-True ($r.Code -eq 6 -and $r.Err -match "added:") "config.worktree: $($r.Code) $($r.Err)"
    }
    Test-Case "git guard: include.path and nested includeIf targets" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo ".git\inc.cfg") "[user]`n`tname = Inc`n"
        [IO.File]::AppendAllText((Join-Path $Repo ".git\config"), "[include]`n`tpath = inc.cfg`n")
        $r = Invoke-Impl @() @{ FAKE_APPEND_FILES = ".git/inc.cfg" }
        Assert-True ($r.Code -eq 6 -and $r.Err -match "inc.cfg" -and (Get-GitCallsAfterFake) -eq 0) "include: $($r.Code) $($r.Err)"
        New-TestRepo
        Write-Utf8 (Join-Path $Repo ".git\inc1.cfg") "[includeIf `"gitdir:/nowhere/`"]`n`tpath = inc2.cfg`n"
        Write-Utf8 (Join-Path $Repo ".git\inc2.cfg") "[core]`n`tabbrev = 9`n"
        [IO.File]::AppendAllText((Join-Path $Repo ".git\config"), "[include]`n`tpath = inc1.cfg`n")
        $r = Invoke-Impl @() @{ FAKE_APPEND_FILES = ".git/inc2.cfg" }
        Assert-True ($r.Code -eq 6) "nested: $($r.Code) $($r.Err)"
    }
    Test-Case "git guard: unchanged control files pass; record failure -> exit 7, fake never invoked" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo ".git\inc.cfg") "[user]`n`tname = Inc`n"
        [IO.File]::AppendAllText((Join-Path $Repo ".git\config"), "[include]`n`tpath = inc.cfg`n")
        $r = Invoke-Impl
        Assert-True ($r.Code -eq 0) "unchanged: $($r.Code) $($r.Out) $($r.Err)"
        New-TestRepo
        [IO.File]::AppendAllText((Join-Path $Repo ".git\config"), "[include]`n`tpath = %(prefix)/none.cfg`n")
        $r = Invoke-Impl
        Assert-True ($r.Code -eq 7 -and $r.Out -match "\[CLAUDE_GIT_GUARD_FAILED\]" -and $r.Err -match "CLAUDE: git guard: cannot record") "exit 7: $($r.Code) $($r.Out) $($r.Err)"
        Assert-True (-not (Test-FakeRan)) "fake invoked after a guard failure"
    }
    Test-Case "git guard: exit 6 leaves the session untouched" {
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0) "round 1: $($r.Out) $($r.Err)"
        $before = [IO.File]::ReadAllText($Session)
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_WRITE_FILES = "round2.txt"; FAKE_APPEND_FILES = ".git/config" }
        Assert-True ($r.Code -eq 6) "exit: $($r.Code)"
        Assert-True ([IO.File]::ReadAllText($Session) -eq $before) "session was updated"
        Assert-True ($r.Out -notmatch "\[CLAUDE_SESSION\]") "session line printed"
        Assert-True ((Test-Path -LiteralPath (Join-Path $Repo "round2.txt")) -and -not (Test-Path -LiteralPath "$Session.lock")) "tree or lock state wrong"
    }

    # ---------------------------------------------------------------- sessions
    Test-Case "session flow: round 1, owned continuation, outside change, adopt, close" {
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_WRITE_FILES = "new.txt" }
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_SESSION\] round=1 owned=1" -and $r.Err -match "CLAUDE: owned=new.txt") "round 1: $($r.Code) $($r.Out) $($r.Err)"
        Assert-True ((Test-Path -LiteralPath $Session) -and (Test-Path -LiteralPath "$Session.snapshot") -and -not (Test-Path -LiteralPath "$Session.lock")) "files"
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_WRITE_FILES = "second.txt" }
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_SESSION\] round=2 owned=2") "round 2: $($r.Code) $($r.Out) $($r.Err)"
        Write-Utf8 (Join-Path $Repo "unrelated.txt") "x"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "outside this delegation session" -and $r.Err -match "unrelated.txt" -and -not (Test-FakeRan)) "outside: $($r.Code) $($r.Err)"
        $r = Invoke-Impl @("-Session", $Session, "-AdoptChanges")
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_SESSION\] adopted=1 paths=unrelated.txt" -and $r.Out -match "\[CLAUDE_SESSION\] round=3 owned=3" -and $r.Err -match "CLAUDE: adopted=unrelated.txt") "adopt: $($r.Code) $($r.Out) $($r.Err)"
        Assert-True (([IO.File]::ReadAllText($Session)).Contains("unrelated.txt")) "owned not recorded"
        $r = Invoke-Helper @("-Repo", $Repo, "-Session", $Session, "-CloseSession")
        Assert-True ($r.Code -eq 0 -and $r.Out -match "\[CLAUDE_SESSION\] closed path=" -and (Test-NothingCreated)) "close: $($r.Code) $($r.Out)"
        $r = Invoke-Helper @("-Repo", $Repo, "-Session", $Session, "-CloseSession")
        Assert-True ($r.Code -eq 1) "closing a missing session"
    }
    Test-Case "session: clean start required, adopt needs a continuation, unicode owned path" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo "dirty.txt") "x"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and (Test-NothingCreated) -and -not (Test-FakeRan)) "dirty start"
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session, "-AdoptChanges")
        Assert-True ($r.Code -eq 1 -and $r.Err -match "only valid when continuing a session" -and (Test-NothingCreated)) "adopt on new session"
        $r = Invoke-Impl @("-AdoptChanges")
        Assert-True ($r.Code -eq 1) "adopt without session"
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_WRITE_FILES = "sub dir/$JaWord file.txt" }
        Assert-True ($r.Code -eq 0 -and ([IO.File]::ReadAllText($Session, $Utf8)).Contains("sub dir/$JaWord file.txt")) "unicode owned: $($r.Out) $($r.Err)"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0) "second round accepts the owned path: $($r.Err)"
    }
    Test-Case "session: rename reports both names" {
        New-TestRepo
        Write-Utf8 (Join-Path $Repo "pre.txt") "pre"
        Git add pre.txt; Git commit -qm pre
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Out -match "round=1 owned=0") "round 1: $($r.Out)"
        Git mv pre.txt renamed.txt
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "pre.txt" -and $r.Err -match "renamed.txt") "rename: $($r.Err)"
        $r = Invoke-Impl @("-Session", $Session, "-AdoptChanges")
        $text = [IO.File]::ReadAllText($Session)
        Assert-True ($r.Code -eq 0 -and $text.Contains("pre.txt") -and $text.Contains("renamed.txt")) "adopt rename: $($r.Err)"
    }
    Test-Case "session: inside the repository, lock contention, existing sidecar" {
        New-TestRepo
        $r = Invoke-Impl @("-Session", (Join-Path $Repo "s.json"))
        Assert-True ($r.Code -eq 1 -and $r.Err -match "outside the repository" -and (Test-RepoClean) -and -not (Test-FakeRan)) "inside repo: $($r.Err)"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0) "round 1"
        Write-Utf8 "$Session.lock" "pid=999999 time=2020-01-01T00:00:00Z`n"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "locked" -and (Test-Path -LiteralPath "$Session.lock") -and -not (Test-FakeRan)) "lock: $($r.Err)"
        $r = Invoke-Helper @("-Repo", $Repo, "-Session", $Session, "-CloseSession")
        Assert-True ($r.Code -eq 1) "close blocked by lock"
        Remove-Item -LiteralPath "$Session.lock" -Force
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0 -and -not (Test-Path -LiteralPath "$Session.lock")) "after removing the lock"
        New-TestRepo
        Write-Utf8 "$Session.snapshot" "x"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "snapshot already exists" -and -not (Test-FakeRan)) "existing sidecar: $($r.Err)"
    }
    function Test-Tamper([string]$Label, [scriptblock]$Mutate, [string]$Expect) {
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0) "$Label setup: $($r.Err)"
        & $Mutate
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match $Expect -and -not (Test-FakeRan)) "$Label : $($r.Code) $($r.Err)"
    }
    Test-Case "session: tampered files are rejected" {
        Test-Tamper "bad round" { $j = (Get-Content -LiteralPath $Session -Raw) -replace '"round":\s*\d+', '"round": "x"'; Write-Utf8 $Session $j } "Session file is invalid"
        Test-Tamper "unknown field" { $j = (Get-Content -LiteralPath $Session -Raw) -replace '"version":', '"foo": 1, "version":'; Write-Utf8 $Session $j } "unknown field"
        Test-Tamper "not json" { Write-Utf8 $Session "{ nope" } "not valid JSON"
        Test-Tamper "traversal" { $o = Get-Content -LiteralPath $Session -Raw | ConvertFrom-Json; $o.owned = @("../x"); Write-Utf8 $Session ($o | ConvertTo-Json) } "contains '\.\.'"
        Test-Tamper "absolute owned" { $o = Get-Content -LiteralPath $Session -Raw | ConvertFrom-Json; $o.owned = @("C:/Windows/x"); Write-Utf8 $Session ($o | ConvertTo-Json) } "absolute"
        Test-Tamper "snapshot field" { $o = Get-Content -LiteralPath $Session -Raw | ConvertFrom-Json; $o.snapshot = (Join-Path $Root "other.json"); Write-Utf8 $Session ($o | ConvertTo-Json) } "unexpected snapshot path"
        Test-Tamper "repo field" { $o = Get-Content -LiteralPath $Session -Raw | ConvertFrom-Json; $o.repo = "C:\some\other\repo"; Write-Utf8 $Session ($o | ConvertTo-Json) } "different repository"
        Test-Tamper "missing sidecar" { Remove-Item -LiteralPath "$Session.snapshot" -Force } "Session snapshot not found"
    }
    Test-Case "session: a bash-format session or snapshot is refused clearly" {
        New-TestRepo
        Write-Utf8 $Session "version=1`nrepo=eA==`nsnapshot=eA==`nround=1`n"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "claude-implement.sh" -and -not (Test-FakeRan)) "bash session: $($r.Err)"
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session)
        $o = Get-Content -LiteralPath "$Session.snapshot" -Raw | ConvertFrom-Json
        Write-Utf8 "$Session.snapshot" "version`t2`nimplementation`tbash`n"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 1 -and $r.Err -match "other implementation" -and -not (Test-FakeRan)) "bash snapshot: $($r.Err)"
    }
    Test-Case "exit precedence: verify failure over wrapper failure; wrapper failure still recorded; write failure -> 4" {
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_MODE = "budget"; FAKE_WRITE_FILES = ".env.example" }
        Assert-True ($r.Code -eq 1 -and $r.Out -match "\[CLAUDE_SESSION\] round=1" -and $r.Out -match "Post-execution verification failed") "verify over wrapper: $($r.Code) $($r.Out)"
        New-TestRepo
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_MODE = "budget"; FAKE_WRITE_FILES = "failed.txt" }
        Assert-True ($r.Code -eq 3 -and $r.Out -match "\[CLAUDE_SESSION\] round=1 owned=1") "wrapper failure recorded: $($r.Code) $($r.Out)"
        $r = Invoke-Impl @("-Session", $Session) @{ FAKE_MODE = "budget"; FAKE_DIR_PATHS = $Session }
        Assert-True ($r.Code -eq 4 -and $r.Out -match "wrapper_exit=3 verify_exit=0") "write failure: $($r.Code) $($r.Out)"
        Remove-Item -LiteralPath $Session -Recurse -Force -ErrorAction SilentlyContinue
    }
    Test-Case "no session: single shot leaves no temp snapshot; close-session conflicts" {
        New-TestRepo
        $before = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter "claude-verify-*.json" -ErrorAction SilentlyContinue).Count
        $r = Invoke-Impl
        $after = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter "claude-verify-*.json" -ErrorAction SilentlyContinue).Count
        Assert-True ($r.Code -eq 0 -and $r.Out -notmatch "\[CLAUDE_SESSION\]" -and $before -eq $after) "single shot: $before/$after"
        Assert-True ((Invoke-Helper @("-Repo", $Repo, "-Session", $Session, "-CloseSession", "-SpecFile", $Spec)).Code -eq 1) "close + spec"
        Assert-True ((Invoke-Helper @("-Repo", $Repo, "-CloseSession")).Code -eq 1) "close without session"
    }

    # ---------------------------------------------------------------- opt-in
    Test-Case "opt-in without the key is rejected and creates nothing" {
        New-TestRepo
        $list = Join-Path $Root "allow.txt"
        Write-Utf8 $list "ls`n"
        foreach ($opt in @(@("-AllowAllCommands"), @("-AllowCommand", "git status"), @("-AllowCommandFile", $list))) {
            foreach ($key in @($null, "0", "true")) {
                $envs = @{}; if ($null -ne $key) { $envs["CLAUDE_ALLOW_DANGEROUS"] = $key }
                $r = Invoke-Impl (@("-Session", $Session) + $opt) $envs
                Assert-True ($r.Code -eq 1 -and $r.Out -match "CLAUDE_ALLOW_DANGEROUS=1") "$($opt -join ' ') / $key : $($r.Code) $($r.Out)"
                Assert-True ((Test-NothingCreated) -and -not (Test-FakeRan)) "something created or fake ran ($($opt -join ' '))"
            }
        }
        Assert-True (Test-RepoClean) "repo not clean"
    }
    Test-Case "opt-in command: rules, Bash tool and addendum" {
        New-TestRepo
        $r = Invoke-Impl @("-AllowCommand", "python t.py") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 0) "exit: $($r.Code) $($r.Out) $($r.Err)"
        Assert-True ((Get-Args) -contains "Read,Edit,Write,Glob,Grep,Bash") "Bash tool missing"
        $s = Get-SettingsText
        Assert-True ($s.Contains('"Bash(python t.py)"') -and $s.Contains('Read(**/.env)')) "settings: $s"
        $stdin = Get-Stdin
        Assert-True ($stdin.Contains($JaAddendum) -and $stdin.Contains("- python t.py") -and $stdin.Contains($JaItems15)) "addendum"
        Assert-True ($stdin.IndexOf($JaSafety) -lt $stdin.IndexOf($JaAddendum) -and $stdin.IndexOf($JaAddendum) -lt $stdin.IndexOf($JaSpec)) "order safety < addendum < spec"
        Assert-True ((Get-Content -LiteralPath $env:FAKE_ENV) -match "absent") "key leaked to claude"
    }
    Test-Case "opt-in: embedded quotes, command file + command, allow-all, invalid input, close-session" {
        New-TestRepo
        $r = Invoke-Impl @("-AllowCommand", 'echo "hi"') @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 0 -and (Get-SettingsText).Contains('"Bash(echo \"hi\")"')) "quotes: $($r.Code) $($r.Out) $(Get-SettingsText)"
        $list = Join-Path $Root "allow.txt"
        [IO.File]::WriteAllBytes($list, [byte[]](0xEF, 0xBB, 0xBF) + $Utf8.GetBytes("python a.py`r`n`r`nnpm test`n"))
        $r = Invoke-Impl @("-AllowCommandFile", $list, "-AllowCommand", "make check") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 0 -and (Get-SettingsText).Contains('"Bash(make check)","Bash(python a.py)","Bash(npm test)"') -and (Get-Stdin).Contains("- npm test")) "file + command: $($r.Code) $(Get-SettingsText)"
        Assert-True ((Test-Path -LiteralPath $list) -and @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter "claude-allow-*" -ErrorAction SilentlyContinue).Count -eq 0) "original kept / temp copy removed"
        $r = Invoke-Impl @("-AllowAllCommands") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 0 -and (Get-SettingsText).Contains('"allow":["Bash"]') -and (Get-Stdin).Contains($JaAllCmds)) "allow-all: $($r.Code) $(Get-SettingsText)"
        $r = Invoke-Impl @("-Session", $Session, "-AllowCommand", "git *") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 1 -and (Test-NothingCreated) -and -not (Test-FakeRan)) "wildcard: $($r.Code) $($r.Out)"
        $r = Invoke-Impl @("-AllowCommandFile", (Join-Path $Root "missing.txt")) @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 1) "missing allow file"
        $r = Invoke-Impl @("-Session", $Session)
        Assert-True ($r.Code -eq 0) "session for close test: $($r.Err)"
        $r = Invoke-Helper @("-Repo", $Repo, "-Session", $Session, "-CloseSession", "-AllowAllCommands") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
        Assert-True ($r.Code -eq 1 -and (Test-Path -LiteralPath $Session)) "opt-in + close-session"
    }

    Write-Host ""
    Write-Host "test-implement.ps1: $passed passed, $failed failed"
    if ($failed -gt 0) { exit 1 }
} finally {
    $env:PATH = $oldPath
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
