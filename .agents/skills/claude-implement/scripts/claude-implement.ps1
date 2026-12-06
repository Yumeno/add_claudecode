# claude-implement.ps1 - Delegate an implementation to Claude Code (through claude-wrapper, accept-edits mode)
# on a clean Git repository, then check the Git invariants with claude-verify. Optional multi-round sessions.
# This file is ASCII only on purpose (Windows PowerShell 5.1 misreads non-ASCII in BOM-less UTF-8 sources).
param(
    [string]$SpecFile = "",
    [string]$Repo = "",
    [string]$RepoFile = "",
    [string]$Model = "",
    [int]$Timeout = 600,
    [decimal]$MaxBudgetUsd = 1.00,
    [string[]]$Allow = @(),
    [string[]]$Attachment = @(),
    [string]$AttachmentList = "",
    [string]$Session = "",
    [switch]$CloseSession,
    [switch]$AdoptChanges,
    [string]$AllowCommand = "",
    [string]$AllowCommandFile = "",
    [switch]$AllowAllCommands
)

[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
$Sentinel = "[CLAUDE_IMPLEMENT_ERROR]"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)

# ---- state that must be cleaned up on every exit path (Invoke-Cleanup is idempotent) ----
$script:allowTemp = ""
$script:attachTemp = ""
$script:promptFile = ""
$script:tempSnapshot = ""
$script:newSidecar = ""
$script:sessionCreated = $false
$script:lockPath = ""
$script:lockHeld = $false
function Invoke-Cleanup {
    foreach ($name in @("allowTemp", "attachTemp", "promptFile", "tempSnapshot")) {
        $p = (Get-Variable -Name $name -Scope Script -ValueOnly)
        if ($p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue; Set-Variable -Name $name -Scope Script -Value "" }
    }
    # a sidecar snapshot written for a brand-new session whose session file never came to exist
    if ($script:newSidecar -and -not $script:sessionCreated) {
        Remove-Item -LiteralPath $script:newSidecar -Force -ErrorAction SilentlyContinue
        $script:newSidecar = ""
    }
    if ($script:lockHeld) {
        Remove-Item -LiteralPath $script:lockPath -Force -ErrorAction SilentlyContinue
        $script:lockHeld = $false
    }
}
function Fail {
    param([int]$Code, [string]$Message)
    Invoke-Cleanup
    Write-Output "$Sentinel $Message"
    [Console]::Error.WriteLine("Error: $Message")
    exit $Code
}
function ConvertFrom-B64([string]$B64) { return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($B64)) }

# ---- Git execution guard ----
# A change under .git (config, config.worktree, commondir, hooks/*) can make the next git command run arbitrary
# code (core.fsmonitor, core.pager, diff.external, hooks ...). So the state of these files is recorded before the
# wrapper starts, and after it exits it is compared by reading the files directly, before any git command runs.
# This code never calls git.
# Record format (one entry per path, identical in claude-implement.sh):
#   file <sha256 of the content>      a regular file (read through the entry itself)
#   symlink <link target string>      a symbolic link or any other reparse point (junction ...): never followed,
#                                     a link to a directory is one entry and is not descended into
#   other                             a device or anything else that is not a regular file: only the kind, never opened
# Directories are descended into (except links); a hooks directory that is itself a link is one entry.
# Any failure to list, open, hash or resolve something throws; the callers stop without running git.
function Get-GuardEntry([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $t = $item.Target
        if ($null -eq $t) { return "symlink (reparse point, target unavailable: $($item.LinkType))" }
        return "symlink " + (@($t) -join ";")
    }
    if ($item.PSIsContainer) { throw "unexpected directory: $Path" }
    if ($item.Attributes -band [IO.FileAttributes]::Device) { return "other" }   # only the kind, never opened
    return Get-GuardContentEntry $Path
}
function Get-GuardContentEntry([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $h = ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } finally { $fs.Dispose() }
    if ($h.Length -ne 64) { throw "hash failed: $Path" }
    return "file $h"
}
function Test-GuardExists([string]$Path) {
    try { $null = Get-Item -LiteralPath $Path -Force -ErrorAction Stop; return $true }
    catch [Management.Automation.ItemNotFoundException] { return $false }
}
function Resolve-GuardDir([string]$Base, [string]$P) {
    if (-not [IO.Path]::IsPathRooted($P)) { $P = Join-Path $Base $P }
    return [IO.Path]::GetFullPath($P)
}
function Add-GuardTree([hashtable]$State, [string]$Dir) {
    foreach ($item in @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction Stop)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $item.PSIsContainer) {
            $State[$item.FullName] = Get-GuardEntry $item.FullName
        } else { Add-GuardTree $State $item.FullName }
    }
}
# --- config include following (git's include.path / includeIf.<condition>.path), parsed without git ---
# The parser mirrors git's config.c (and the one in claude-implement.sh): case-insensitive section and variable
# names, "..." subsections, quoted values with \n \t \b \\ \" escapes, ; and # comments, backslash-newline
# continuation, CRLF, leading BOM. Anything it cannot parse, and anything it cannot resolve (~user/, %(prefix)/,
# empty paths, a directory as the target, nesting deeper than 10, a cycle), is a failure: the guard stops instead
# of guessing. Conditions of includeIf are never evaluated: every target is followed.
function Test-GuardSpace([char]$C) { return ($C -eq ' ' -or $C -eq "`t" -or $C -eq "`n" -or $C -eq "`r") }
function Get-GuardConfigIncludes([string]$T) {
    $n = $T.Length; $i = 0; $isinc = $false
    $result = New-Object Collections.Generic.List[string]
    while ($i -lt $n) {
        $c = $T[$i]
        if (Test-GuardSpace $c) { $i++; continue }
        if ($c -eq '#' -or $c -eq ';') { while ($i -lt $n -and $T[$i] -ne "`n") { $i++ }; continue }
        if ($c -eq '[') {
            $i++; $sec = ""
            while ($true) {
                if ($i -ge $n) { throw "unterminated section header" }
                $c = $T[$i]; $i++
                if ($c -eq ']') { break }
                if (Test-GuardSpace $c) {
                    if ($c -eq "`n") { throw "bad section header" }
                    while ($true) {
                        if ($i -ge $n) { throw "bad section header" }
                        $c = $T[$i]; $i++
                        if ($c -eq "`n") { throw "bad section header" }
                        if (-not (Test-GuardSpace $c)) { break }
                    }
                    if ($c -ne '"') { throw "bad section header" }
                    while ($true) {
                        if ($i -ge $n) { throw "bad section header" }
                        $c = $T[$i]; $i++
                        if ($c -eq "`n") { throw "bad section header" }
                        if ($c -eq '"') { break }
                        if ($c -eq '\') {
                            if ($i -ge $n) { throw "bad section header" }
                            $c = $T[$i]; $i++
                            if ($c -eq "`n") { throw "bad section header" }
                        }
                    }
                    if ($i -ge $n -or $T[$i] -ne ']') { throw "bad section header" }
                    $i++; break
                }
                if ($c -cmatch '^[a-zA-Z0-9.\-]$') { $sec += $c } else { throw "bad section header" }
            }
            $sec = $sec.ToLowerInvariant(); $first = $sec.Split('.')[0]
            $isinc = ($first -eq "include" -or $first -eq "includeif")
            continue
        }
        if ($c -cnotmatch '^[a-zA-Z]$') { throw "bad config line" }
        $name = ""
        while ($i -lt $n -and $T[$i] -cmatch '^[a-zA-Z0-9\-]$') { $name += $T[$i]; $i++ }
        $name = $name.ToLowerInvariant()
        while ($i -lt $n -and ($T[$i] -eq ' ' -or $T[$i] -eq "`t")) { $i++ }
        if ($i -ge $n -or $T[$i] -eq "`n") {
            if ($isinc -and $name -eq "path") { throw "include path without a value" }
            continue
        }
        if ($T[$i] -ne '=') { throw "bad config line" }
        $i++
        $val = New-Object Text.StringBuilder; $quote = $false; $space = 0; $comment = $false
        while ($true) {
            if ($i -ge $n) { $c = "`n" } else { $c = $T[$i]; $i++ }
            if ($c -eq "`n") { if ($quote) { throw "unterminated quote" }; break }
            if ($comment) { continue }
            if (-not $quote -and (Test-GuardSpace $c)) { if ($val.Length -gt 0) { $space++ }; continue }
            if (-not $quote -and ($c -eq ';' -or $c -eq '#')) { $comment = $true; continue }
            while ($space -gt 0) { [void]$val.Append(' '); $space-- }
            if ($c -eq '\') {
                if ($i -ge $n) { $c = "`n" } else { $c = $T[$i]; $i++ }
                switch -CaseSensitive ([string]$c) {
                    "`n" { }
                    "t" { [void]$val.Append("`t") }
                    "b" { [void]$val.Append([char]8) }
                    "n" { [void]$val.Append("`n") }
                    "\" { [void]$val.Append('\') }
                    '"' { [void]$val.Append('"') }
                    default { throw "invalid escape sequence" }
                }
                continue
            }
            if ($c -eq '"') { $quote = -not $quote; continue }
            [void]$val.Append($c)
        }
        if ($isinc -and $name -eq "path") { $result.Add($val.ToString()) }
    }
    return ,@($result)
}
function Resolve-GuardInclude([string]$Value, [string]$From) {
    if (-not $Value) { throw "empty include path" }
    if ($Value.StartsWith("~/")) {
        $home_ = $env:HOME; if (-not $home_) { $home_ = $env:USERPROFILE }
        if (-not $home_) { throw "no home directory for include path $Value" }
        return [IO.Path]::GetFullPath((Join-Path $home_ $Value.Substring(2)))
    }
    if ($Value.StartsWith("~")) { throw "unsupported include path (~user): $Value" }
    if ($Value.StartsWith("%(prefix)/")) { throw "unsupported include path (%(prefix)): $Value" }
    $p = $Value.Replace("/", "\")
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path (Split-Path -Parent $From) $p }
    return [IO.Path]::GetFullPath($p)
}
# Records a top-level guard file (config, config.worktree, .git file, commondir). When it is a link, the string
# of the target is not enough: the content it points to is recorded as well, under "<key> (link content)", the
# same way include targets are. A directory behind the link is a failure; a dangling link is recorded as missing.
function Add-GuardFileEntry([hashtable]$State, [string]$Key, [string]$Path) {
    $State[$Key] = Get-GuardEntry $Path
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    $through = $null
    try { $through = Get-Item -LiteralPath $Path -ErrorAction Stop } catch { }
    if ($null -eq $through -or -not (Test-Path -LiteralPath $Path)) { $State["$Key (link content)"] = "missing"; return }
    if ($through.PSIsContainer) { throw "guarded path is a link to a directory: $Path" }
    $State["$Key (link content)"] = Get-GuardContentEntry $Path
}
function Add-GuardConfig([hashtable]$State, [string]$File, [int]$Depth, [hashtable]$Ctx) {
    # parses an already recorded config file and records every include target
    if ($Depth -gt 10) { throw "config include nesting is deeper than 10 at $File" }
    if ($Ctx.Stack.ContainsKey($File)) { throw "config include cycle at $File" }
    if ($Ctx.Done.ContainsKey($File)) { return }
    $Ctx.Stack[$File] = $true
    $bytes = [IO.File]::ReadAllBytes($File)
    $text = $Utf8NoBom.GetString($bytes).Replace("`r`n", "`n")
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    try { $incs = Get-GuardConfigIncludes $text } catch { throw "cannot parse config file ${File}: $($_.Exception.Message)" }
    foreach ($v in $incs) {
        try { $target = Resolve-GuardInclude $v $File } catch { throw "cannot resolve include path '$v' in ${File}: $($_.Exception.Message)" }
        $item = $null
        try { $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop } catch [Management.Automation.ItemNotFoundException] { }
        if ($null -eq $item) { $State[$target] = "missing"; continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $State[$target] = Get-GuardEntry $target
            $through = $null
            try { $through = Get-Item -LiteralPath $target -ErrorAction Stop } catch { }
            if ($null -eq $through -or -not (Test-Path -LiteralPath $target)) { $State["$target (link content)"] = "missing"; continue }
            if ($through.PSIsContainer) { throw "included path is not a file: $target" }
            $State["$target (link content)"] = Get-GuardContentEntry $target
            Add-GuardConfig $State $target ($Depth + 1) $Ctx
        } elseif ($item.PSIsContainer) {
            throw "included path is not a file: $target"
        } else {
            $State[$target] = Get-GuardEntry $target
            Add-GuardConfig $State $target ($Depth + 1) $Ctx
        }
    }
    $Ctx.Stack.Remove($File)
    $Ctx.Done[$File] = $true
}
function Get-GitGuardState([string]$GuardRoot) {
    $state = @{}
    $guardCtx = @{ Stack = @{}; Done = @{} }
    $dotGit = Join-Path $GuardRoot ".git"
    $gitDir = $dotGit
    $di = Get-Item -LiteralPath $dotGit -Force -ErrorAction Stop
    if (-not $di.PSIsContainer) {
        Add-GuardFileEntry $state "$dotGit (gitdir file)" $dotGit
        $text = [IO.File]::ReadAllText($dotGit)
        if ($text -notmatch '(?m)^gitdir:\s*(.+?)\s*$') { throw ".git file has no gitdir line" }
        $gitDir = Resolve-GuardDir $GuardRoot $matches[1]
        if (-not (Test-Path -LiteralPath $gitDir -PathType Container)) { throw "gitdir not found: $gitDir" }
    }
    $common = $gitDir
    $commonFile = Join-Path $gitDir "commondir"
    if (Test-GuardExists $commonFile) {
        Add-GuardFileEntry $state $commonFile $commonFile
        $c = ([IO.File]::ReadAllText($commonFile)).Trim()
        if (-not $c) { throw "commondir is empty: $commonFile" }
        $common = Resolve-GuardDir $gitDir $c
        if (-not (Test-Path -LiteralPath $common -PathType Container)) { throw "commondir target not found: $common" }
    }
    foreach ($dir in @($common, $gitDir) | Select-Object -Unique) {
        foreach ($name in @("config", "config.worktree")) {
            $f = Join-Path $dir $name
            if (Test-GuardExists $f) {
                Add-GuardFileEntry $state $f $f
                Add-GuardConfig $state ([IO.Path]::GetFullPath($f)) 0 $guardCtx   # follow include.path / includeIf.*.path
            }
        }
    }
    $hooks = Join-Path $common "hooks"
    if (Test-GuardExists $hooks) {
        $hi = Get-Item -LiteralPath $hooks -Force -ErrorAction Stop
        if (($hi.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $hi.PSIsContainer) {
            # hooks itself is a link (or not a directory): one entry, nothing inside is looked at
            $state[$hooks] = Get-GuardEntry $hooks
        } else {
            $state[$hooks] = "dir"   # the existence of a real hooks directory is recorded too
            Add-GuardTree $state $hooks
        }
    }
    return $state
}
function Compare-GitGuardState($Before, $After) {
    $changes = New-Object Collections.Generic.List[string]
    foreach ($k in ($Before.Keys | Sort-Object)) {
        if (-not $After.ContainsKey($k)) { $changes.Add("removed: $k") }
        elseif ($After[$k] -cne $Before[$k]) { $changes.Add("modified: $k") }
    }
    foreach ($k in ($After.Keys | Sort-Object)) { if (-not $Before.ContainsKey($k)) { $changes.Add("added: $k") } }
    return @($changes)
}

# ---- argument checks (nothing is created yet) ----
$optIn = ($PSBoundParameters.ContainsKey('AllowCommand') -or $PSBoundParameters.ContainsKey('AllowCommandFile') -or [bool]$AllowAllCommands)
if ([string]::IsNullOrEmpty($Repo) -and [string]::IsNullOrEmpty($RepoFile)) { Fail 1 "Either -Repo or -RepoFile is required." }
if (-not [string]::IsNullOrEmpty($Repo) -and -not [string]::IsNullOrEmpty($RepoFile)) { Fail 1 "-Repo and -RepoFile are mutually exclusive." }
if (-not [string]::IsNullOrEmpty($RepoFile)) {
    if (-not (Test-Path -LiteralPath $RepoFile -PathType Leaf)) { Fail 1 "RepoFile not found: $RepoFile" }
    # ReadAllText would honour a UTF-16/32 BOM; the bytes are decoded as strict UTF-8 (one UTF-8 BOM is dropped).
    try {
        $repoBytes = [IO.File]::ReadAllBytes($RepoFile)
        $skipBom = 0
        if ($repoBytes.Length -ge 3 -and $repoBytes[0] -eq 0xEF -and $repoBytes[1] -eq 0xBB -and $repoBytes[2] -eq 0xBF) { $skipBom = 3 }
        $Repo = $Utf8Strict.GetString($repoBytes, $skipBom, $repoBytes.Length - $skipBom)
    } catch { Fail 1 "RepoFile is not valid UTF-8." }
    $Repo = $Repo.TrimEnd([char[]]"`r`n")
    if ([string]::IsNullOrWhiteSpace($Repo)) { Fail 1 "RepoFile contents are empty." }
}
if ($CloseSession) {
    if (-not $Session) { Fail 1 "-CloseSession requires -Session." }
    if ($SpecFile) { Fail 1 "-CloseSession cannot be combined with -SpecFile." }
    if ($optIn) { Fail 1 "-AllowCommand, -AllowCommandFile and -AllowAllCommands cannot be combined with -CloseSession." }
    if ($Attachment.Count -gt 0 -or $AttachmentList) { Fail 1 "-Attachment and -AttachmentList cannot be combined with -CloseSession." }
} else {
    if (-not $SpecFile -or -not (Test-Path -LiteralPath $SpecFile -PathType Leaf)) { Fail 1 "Spec file not found: $SpecFile" }
}
if ($AdoptChanges -and (-not $Session -or $CloseSession)) { Fail 1 "-AdoptChanges is only valid when continuing a session." }
if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Fail 1 "Repository not found: $Repo" }
if ($Timeout -le 0 -or $MaxBudgetUsd -le 0) { Fail 1 "Timeout and budget must be greater than zero." }
if ($Model -and $Model -notmatch '^[A-Za-z0-9._:/-]+$') { Fail 1 "Model name contains unsafe characters." }

# Normalize -Allow: `powershell -File` binds "a,b" as a single [string[]] element instead of splitting on comma,
# so external callers cannot reliably pass several values with the native array syntax. Accept comma-separated
# tokens inside each element too.
if ($Allow.Count -gt 0) {
    $normalized = New-Object Collections.Generic.List[string]
    foreach ($item in $Allow) {
        foreach ($piece in ([string]$item).Split(",")) {
            $trimmed = $piece.Trim()
            if (-not [string]::IsNullOrEmpty($trimmed)) { [void]$normalized.Add($trimmed) }
        }
    }
    $Allow = $normalized.ToArray()
}

$verify = Join-Path $PSScriptRoot "claude-verify.ps1"
$wrapper = Join-Path $PSScriptRoot "claude-wrapper.ps1"
$safetyFile = Join-Path $PSScriptRoot "claude-implement-safety.txt"
if (-not (Test-Path -LiteralPath $verify -PathType Leaf)) { Fail 1 "Verification helper not found: $verify" }
if (-not (Test-Path -LiteralPath $wrapper -PathType Leaf)) { Fail 1 "Wrapper not found: $wrapper" }
if (-not (Test-Path -LiteralPath $safetyFile -PathType Leaf)) { Fail 1 "Safety constraints file not found: $safetyFile" }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail 1 "'git' not found in PATH." }

# ---- opt-in pre-validation (creates nothing but one private temp file) ----
# claude-wrapper owns the validation (key CLAUDE_ALLOW_DANGEROUS=1 and every command). Before any snapshot, session,
# lock or prompt exists, -AllowCommand and -AllowCommandFile are read exactly once, merged into ONE temporary file,
# validated by the wrapper (-ValidateExecOptInOnly), and the very same file is handed to the real run: the validated
# list is the list that is used. (-AllowCommand goes through a file because Windows PowerShell 5.1 does not pass
# embedded double quotes through a native call intact.) A value the wrapper must reject anyway (empty, control
# characters, a BOM, an unreadable or non-UTF-8 file) is forwarded unchanged to the validation, which fails.
$hasAllowCmd = $PSBoundParameters.ContainsKey('AllowCommand')
$hasAllowFile = $PSBoundParameters.ContainsKey('AllowCommandFile')
$allowForPrompt = @()
$allowArgs = @()
$allowPassThrough = $false
if ($optIn) {
    $cmdOk = $hasAllowCmd -and $AllowCommand.Length -gt 0 -and $AllowCommand -notmatch '\p{Cc}' -and $AllowCommand.IndexOf([char]0xFEFF) -lt 0
    $fileBytes = $null
    $fileText = $null
    if ($hasAllowFile) {
        try {
            $fileBytes = [IO.File]::ReadAllBytes($AllowCommandFile)
            $fileText = $Utf8Strict.GetString($fileBytes)
        } catch { $fileBytes = $null; $fileText = $null }
    }
    if (($hasAllowCmd -and -not $cmdOk) -or ($hasAllowFile -and $null -eq $fileBytes)) {
        $allowPassThrough = $true
        if ($hasAllowCmd) { $allowArgs += @("-AllowCommand", $AllowCommand) }
        if ($hasAllowFile) { $allowArgs += @("-AllowCommandFile", $AllowCommandFile) }
    } elseif ($hasAllowCmd -or $hasAllowFile) {
        $allowLines = New-Object Collections.Generic.List[string]
        if ($hasAllowCmd) { $allowLines.Add($AllowCommand) }
        if ($hasAllowFile) {
            $n = 0
            foreach ($l in @($fileText -split "`r`n|`n")) {
                $n++
                if ($n -eq 1 -and $l.Length -gt 0 -and $l[0] -eq [char]0xFEFF) { $l = $l.Substring(1) }
                if ($l -notmatch '^[ \t]*$') { $allowLines.Add($l) }
            }
        }
        $allowForPrompt = @($allowLines)
        $script:allowTemp = Join-Path ([IO.Path]::GetTempPath()) ("claude-allow-" + [guid]::NewGuid().ToString("N") + ".txt")
        # The wrapper validates exactly the bytes it is given, so the temporary file is not a re-assembled copy.
        # With only a file it is the original bytes. With -AllowCommand as well, the command becomes line 1 and the
        # file bytes follow verbatim; the one BOM the wrapper would have stripped from the file's first line is
        # removed here (and only that one).
        $tempBytes = New-Object Collections.Generic.List[byte]
        if ($hasAllowCmd) { $tempBytes.AddRange($Utf8NoBom.GetBytes($AllowCommand + "`n")) }
        if ($hasAllowFile) {
            $skip = 0
            if ($hasAllowCmd -and $fileBytes.Length -ge 3 -and $fileBytes[0] -eq 0xEF -and $fileBytes[1] -eq 0xBB -and $fileBytes[2] -eq 0xBF) { $skip = 3 }
            for ($bi = $skip; $bi -lt $fileBytes.Length; $bi++) { $tempBytes.Add($fileBytes[$bi]) }
        }
        [IO.File]::WriteAllBytes($script:allowTemp, $tempBytes.ToArray())
        $allowArgs += @("-AllowCommandFile", $script:allowTemp)
    }
    if ($AllowAllCommands) { $allowArgs += "-AllowAllCommands" }
    $validateArgs = @($allowArgs)
    & powershell -NoProfile -ExecutionPolicy Bypass -File $wrapper -ValidateExecOptInOnly @validateArgs
    $validateCode = $LASTEXITCODE
    if ($validateCode -ne 0) { Invoke-Cleanup; exit $validateCode }
    if ($allowPassThrough) { Fail 1 "The allow command options were not accepted." }
}

# ---- repository ----
$requestedRoot = (Resolve-Path -LiteralPath $Repo).Path
$root = & git -C $requestedRoot -c core.excludesFile= rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0 -or -not $root) { Fail 1 "Target is not a Git working tree: $Repo" }
$root = (Resolve-Path -LiteralPath ($root | Select-Object -First 1)).Path

# Win32 real-path resolver: Resolve-Path/GetFullPath never resolve reparse points (symlinks/junctions), and .Target
# on Get-Item only shows the immediate link target, not a chain through further ancestor junctions.
# CreateFileW + GetFinalPathNameByHandleW ask the filesystem for the true underlying path, resolving every hop in
# one call -- the reliable way to defeat an ancestor junction planted anywhere above a path.
Add-Type -Namespace ClaudeWin32 -Name NativeMethods -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr CreateFileW(
    string lpFileName, uint dwDesiredAccess, uint dwShareMode,
    IntPtr lpSecurityAttributes, uint dwCreationDisposition,
    uint dwFlagsAndAttributes, IntPtr hTemplateFile);

[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern uint GetFinalPathNameByHandleW(
    IntPtr hFile, System.Text.StringBuilder lpszFilePath, uint cchFilePath, uint dwFlags);

[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(IntPtr hObject);
'@
# Resolves $Path (which must exist as a directory) to its canonical, fully reparse-point-resolved absolute path.
function Get-Win32RealPath([string]$Path) {
    $INVALID_HANDLE = [IntPtr]::new(-1)
    $handle = [ClaudeWin32.NativeMethods]::CreateFileW(
        $Path, 0, 7, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
    if ($handle -eq $INVALID_HANDLE) { Fail 1 "Could not open path to resolve its real location: $Path" }
    try {
        $sb = New-Object Text.StringBuilder 32768
        $len = [ClaudeWin32.NativeMethods]::GetFinalPathNameByHandleW($handle, $sb, $sb.Capacity, 0)
        if ($len -eq 0 -or $len -ge $sb.Capacity) { Fail 1 "Could not resolve the real path of: $Path" }
        $resolved = $sb.ToString(0, [int]$len)
    } finally {
        [void][ClaudeWin32.NativeMethods]::CloseHandle($handle)
    }
    if ($resolved.StartsWith('\\?\UNC\')) { $resolved = '\\' + $resolved.Substring(8) }
    elseif ($resolved.StartsWith('\\?\')) { $resolved = $resolved.Substring(4) }
    return $resolved
}
$root = Get-Win32RealPath $root
$requestedReal = Get-Win32RealPath $requestedRoot
if ($requestedReal.TrimEnd('\') -ine $root.TrimEnd('\')) { Fail 1 "Repo must be the Git repository root (top level: $root)." }

function Quote-Arg {
    param([string]$Value)
    if ($Value -notmatch '[\s"]' -and $Value -ne "") { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}
# Display-only: join a list with commas, replacing embedded newlines with the literal text "\n" so a single log
# line cannot be split by a crafted filename. Never feed this back into comparison logic.
function Join-Display([string[]]$Items) { return (($Items | ForEach-Object { $_ -replace "`r?`n", '\n' }) -join ',') }

function Get-DirtyPaths {
    # NUL-separated output so names with spaces/unicode are unambiguous. A rename ("R  new\0old\0") carries the old
    # path as a separate NUL field that follows; both are kept. Fails closed: any git failure stops the helper.
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = (Get-Command git -ErrorAction Stop).Source
    $info.Arguments = (@("-C", $root, "-c", "core.excludesFile=", "status", "--porcelain=v1", "--untracked-files=all", "-z") | ForEach-Object { Quote-Arg $_ }) -join " "
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $Utf8NoBom
    $info.StandardErrorEncoding = $Utf8NoBom
    $p = [Diagnostics.Process]::Start($info)
    $errTask = $p.StandardError.ReadToEndAsync()
    $text = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { Fail 1 "Could not read Git status." }
    $fields = @($text.Split([char]0) | Where-Object { $_ -ne "" })
    $paths = New-Object Collections.Generic.List[string]
    $i = 0
    while ($i -lt $fields.Count) {
        $entry = $fields[$i]
        if ($entry.Length -lt 3) { $i++; continue }
        $status = $entry.Substring(0, 2)
        $paths.Add($entry.Substring(3))
        if ($status -match '[RC]') {
            $i++
            if ($i -lt $fields.Count) { $paths.Add($fields[$i]) }
        }
        $i++
    }
    return @($paths | Sort-Object -Unique)
}

# ---- session ----
function Get-SessionPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $parent = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { Fail 1 "Session directory not found: $parent" }
    # The parent is resolved through the real Win32 API: every reparse-point hop in the chain is followed, so an
    # ancestor junction anywhere above the session path cannot smuggle it inside the repository.
    $realParent = Get-Win32RealPath $parent
    return (Join-Path $realParent (Split-Path -Leaf $full))
}
function Test-InsideRoot([string]$Path) {
    return ($Path.StartsWith($root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or ($Path -ieq $root))
}
function Test-IsLink([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    return (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}
function New-FileExclusive([string]$Path) {
    # CreateNew fails if the file already exists, so a pre-existing link is never followed
    try { $fs = [IO.File]::Open($Path, [IO.FileMode]::CreateNew); $fs.Close() }
    catch { Fail 1 "Could not create session file exclusively: $Path" }
}
function Enter-SessionLock([string]$Path) {
    $script:lockPath = "$Path.lock"
    try {
        $fs = [IO.File]::Open($script:lockPath, [IO.FileMode]::CreateNew)
        $writer = New-Object IO.StreamWriter($fs, $Utf8NoBom)
        $iso = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $writer.Write("pid=$PID time=$iso`n")
        $writer.Flush(); $writer.Close(); $fs.Close()
        $script:lockHeld = $true
    } catch {
        $info = ""
        if (Test-Path -LiteralPath $script:lockPath -PathType Leaf) { $info = (Get-Content -LiteralPath $script:lockPath -Raw -ErrorAction SilentlyContinue) }
        Fail 1 "Session is locked by another run (lock: $($script:lockPath), $info). Remove the lock file manually if that run is no longer active."
    }
}
function Test-OwnedPathValid([string]$Path) {
    # Non-empty, relative, forward-slash, no ".." segment, not absolute.
    if ([string]::IsNullOrEmpty($Path)) { Fail 1 "Session file is invalid: empty owned entry." }
    if ($Path.StartsWith("/") -or [IO.Path]::IsPathRooted($Path) -or $Path -match '^[A-Za-z]:') { Fail 1 "Session file is invalid: owned entry is absolute: $Path" }
    if ($Path.Contains("\")) { Fail 1 "Session file is invalid: owned entry must use forward slashes: $Path" }
    foreach ($seg in $Path -split '/') { if ($seg -eq '..') { Fail 1 "Session file is invalid: owned entry contains '..': $Path" } }
}
function Read-SessionStrict([string]$Path, [string]$ExpectedSnapshot) {
    $raw = [IO.File]::ReadAllText($Path, $Utf8NoBom)
    if (-not $raw.TrimStart().StartsWith("{")) {
        Fail 1 "Session file was created by claude-implement.sh (bash format). A session cannot be continued by the other implementation; use the same helper, or close it and start a new session."
    }
    try { $obj = $raw | ConvertFrom-Json } catch { Fail 1 "Session file is invalid: not valid JSON." }
    $props = @($obj.PSObject.Properties | ForEach-Object { $_.Name })
    $dupes = @($props | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($dupes.Count) { Fail 1 "Session file is invalid: duplicated field '$($dupes[0].Name)'." }
    $known = @("version", "repo", "snapshot", "round", "owned")
    $unknown = @($props | Where-Object { $known -notcontains $_ })
    if ($unknown.Count) { Fail 1 "Session file is invalid: unknown field '$($unknown[0])'." }
    foreach ($req in @("version", "repo", "snapshot", "round")) {
        if (-not ($props -contains $req)) { Fail 1 "Session file is invalid: missing field '$req'." }
    }
    if ($obj.version -ne 1) { Fail 1 "Session file is invalid: unsupported version." }
    if ($obj.repo -isnot [string] -or $obj.repo -ine $root) { Fail 1 "Session belongs to a different repository: $($obj.repo)" }
    if ($obj.snapshot -isnot [string] -or $obj.snapshot -ine $ExpectedSnapshot) { Fail 1 "Session file is invalid: unexpected snapshot path: $($obj.snapshot)" }
    $roundOk = $false
    if ($obj.round -is [int] -or $obj.round -is [long]) { if ([int64]$obj.round -ge 1) { $roundOk = $true } }
    if (-not $roundOk) { Fail 1 "Session file is invalid: round is not a positive integer: $($obj.round)" }
    $ownedList = @()
    if ($props -contains "owned") { if ($null -ne $obj.owned) { $ownedList = @($obj.owned) } }
    foreach ($p in $ownedList) { Test-OwnedPathValid ([string]$p) }
    return [ordered]@{ round = [int]$obj.round; owned = @($ownedList | ForEach-Object { [string]$_ }) }
}
function Write-Session([string]$Path, [string]$Snap, [int]$Round, [string[]]$Owned) {
    # written to a temporary file and moved into place; a directory at $Path is a failure
    if (Test-Path -LiteralPath $Path -PathType Container) { throw "session path is a directory: $Path" }
    $obj = [ordered]@{ version = 1; repo = $root; snapshot = $Snap; round = $Round; owned = @($Owned) }
    $tmp = "$Path.tmp$PID"
    try {
        [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 8), $Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
}

$sessionPath = ""
$snapshotSidecar = ""
if ($Session) {
    $sessionPath = Get-SessionPath $Session
    $snapshotSidecar = "$sessionPath.snapshot"
    foreach ($sp in @($sessionPath, $snapshotSidecar, "$sessionPath.lock")) {
        if (Test-InsideRoot $sp) { Fail 1 "Session files must be outside the repository: $Session" }
    }
    # Refuse a link at any of these paths: following it could write session data through it.
    if ((Test-IsLink $sessionPath) -or (Test-IsLink $snapshotSidecar) -or (Test-IsLink "$sessionPath.lock")) { Fail 1 "Session file must not be a link." }
}

if ($CloseSession) {
    Enter-SessionLock $sessionPath
    try {
        if (-not (Test-Path -LiteralPath $sessionPath -PathType Leaf)) { Fail 1 "Session file not found: $Session" }
        Remove-Item -LiteralPath $sessionPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $snapshotSidecar -Force -ErrorAction SilentlyContinue
        Write-Output "[CLAUDE_SESSION] closed path=$sessionPath"
    } finally { Invoke-Cleanup }
    exit 0
}

if ($Session) { Enter-SessionLock $sessionPath }

$isContinuation = $false
$owned = @()
$round = 1
$snapshot = ""
$exitCode = 0
try {
    if ($Session -and (Test-Path -LiteralPath $sessionPath)) {
        if (-not (Test-Path -LiteralPath $sessionPath -PathType Leaf)) { Fail 1 "Session path is not a regular file: $sessionPath" }
        $isContinuation = $true
        $parsed = Read-SessionStrict $sessionPath $snapshotSidecar
        $snapshot = $snapshotSidecar
        if (-not (Test-Path -LiteralPath $snapshot -PathType Leaf) -or (Test-IsLink $snapshot)) { Fail 1 "Session snapshot not found: $snapshot" }
        # The sidecar snapshot's own fields must match before it is used.
        $snapRaw = [IO.File]::ReadAllText($snapshot, $Utf8NoBom)
        if (-not $snapRaw.TrimStart().StartsWith("{")) {
            Fail 1 "Session snapshot was not created by the PowerShell implementation (claude-verify.ps1). A session cannot be continued by the other implementation."
        }
        try { $snapObj = $snapRaw | ConvertFrom-Json } catch { Fail 1 "Session snapshot is invalid: not valid JSON." }
        if ($snapObj.implementation -cne "powershell") { Fail 1 "Session snapshot was not created by the PowerShell implementation (claude-verify.ps1). A session cannot be continued by the other implementation." }
        if ($snapObj.repo -and ($snapObj.repo -ine $root)) { Fail 1 "Session snapshot belongs to a different repository: $($snapObj.repo)" }
        $owned = @($parsed.owned)
        $round = [int]$parsed.round + 1
        $dirtyNow = Get-DirtyPaths
        $ownedSet = New-Object Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $owned) { [void]$ownedSet.Add($p) }
        $outside = @($dirtyNow | Where-Object { -not $ownedSet.Contains($_) })
        if ($outside.Count) {
            if (-not $AdoptChanges) { Fail 1 "Working tree has changes outside this delegation session: $(Join-Display $outside)" }
            $owned = @($owned + $outside | Sort-Object -Unique)
            Write-Output "[CLAUDE_SESSION] adopted=$($outside.Count) paths=$(Join-Display $outside)"
            [Console]::Error.WriteLine("CLAUDE: adopted=$(Join-Display $outside)")
        }
    } else {
        if ($AdoptChanges) { Fail 1 "-AdoptChanges is only valid when continuing a session." }
        $dirty = @(Get-DirtyPaths)
        if ($dirty.Count) { Fail 1 "Working tree is not clean. Commit or stash changes before delegation." }
        if ($Session) {
            $snapshot = $snapshotSidecar
            # claude-verify would silently overwrite an existing file (including a link) at -Snapshot
            if (Test-Path -LiteralPath $snapshot) { Fail 1 "Session snapshot already exists: $snapshot" }
            $script:newSidecar = $snapshot
        } else {
            $snapshot = Join-Path ([IO.Path]::GetTempPath()) ("claude-verify-" + [guid]::NewGuid().ToString("N") + ".json")
            $script:tempSnapshot = $snapshot
        }
        $snapOut = & $verify snapshot -Repo $root -Snapshot $snapshot
        if ($LASTEXITCODE -ne 0) { Fail 1 "Could not create the pre-execution snapshot: $(@($snapOut) -join ' ')" }
        if ($Session) {
            New-FileExclusive $sessionPath
            try { Write-Session $sessionPath $snapshot 1 @() } catch { Fail 1 "Could not write the session file: $sessionPath" }
            $script:sessionCreated = $true
        }
    }

    # ---- instruction file: safety + [opt-in addendum] + spec ----
    $script:promptFile = Join-Path ([IO.Path]::GetTempPath()) ("claude-prompt-" + [guid]::NewGuid().ToString("N") + ".txt")
    if (Test-InsideRoot $script:promptFile) { Fail 1 "The temporary directory is inside the repository: $($script:promptFile)" }
    $spec = [IO.File]::ReadAllText($SpecFile, $Utf8NoBom)
    $safety = [IO.File]::ReadAllText($safetyFile, $Utf8NoBom)
    $addendum = ""
    if ($allowForPrompt.Count -or $AllowAllCommands) {
        # Japanese text kept as base64 (UTF-8) so this file stays ASCII; identical to the text in claude-implement.sh.
        $addLines = @(ConvertFrom-B64 "IyMg5a6f6KGM6Kix5Y+v44Gu6L+96KiYKOOBk+OBruWRvOOBs+WHuuOBl+OBruOBv+OAguesrCA2IOmgheOBruS+i+Wklik=")
        if ($AllowAllCommands) {
            $addLines += ConvertFrom-B64 "5ZG844Gz5Ye644GX5YWD44Gu5piO56S655qE44Gq5oyH56S644Gr44KI44KK44CB44GT44Gu5ZG844Gz5Ye644GX44Gn44GvIEJhc2gg44Gu5YWo44Kz44Oe44Oz44OJ44Gu5a6f6KGM44GM6Kix5Y+v44GV44KM44Gm44GE44KL44CC"
        }
        if ($allowForPrompt.Count) {
            $addLines += ConvertFrom-B64 "5ZG844Gz5Ye644GX5YWD44Gu5piO56S655qE44Gq5oyH56S644Gr44KI44KK44CB44GT44Gu5ZG844Gz5Ye644GX44Gn44Gv5qyh44Gu44Kz44Oe44Oz44OJ44Gu5a6f6KGM44GM6Kix5Y+v44GV44KM44Gm44GE44KLKOWujOWFqOS4gOiHtOOBruOBv+OAguW8leaVsOOChOW9ouOCkuWkieOBiOOBn+OCguOBruOBr+aLkuWQpuOBleOCjOOCiynjgII="
            foreach ($c in $allowForPrompt) { $addLines += "- $c" }
        }
        $addLines += ConvertFrom-B64 "6Kix5Y+v44GV44KM44Gf44Kz44Oe44Oz44OJ44Gv44CB5L6d6aC844Gu5qSc6Ki844Gr5b+F6KaB44Gq56+E5Zuy44Gn44Gg44GR5a6f6KGM44GZ44KL44CC5a6f6KGM44GX44Gf5aC05ZCI44Gv57WQ5p6c44KS5aCx5ZGK44GX44CB5a6f6KGM44GX44Gq44GL44Gj44Gf44O744Gn44GN44Gq44GL44Gj44Gf44KC44Gu44GvIGAjIyMgVmVyaWZpY2F0aW9uIFBsYW5gIOOBq+abuOOBj+OAgg=="
        $addLines += ConvertFrom-B64 "56ysIDYg6aCF44Gu56aB5q2i44GM57ep44KA44Gu44Gv44CB44GT44GT44Gn6Kix5Y+v44GV44KM44Gf44Kz44Oe44Oz44OJ44Gu5a6f6KGM44Gr44Gk44GE44Gm44Gg44GR44Gn44GC44KL44CC56ysIDHjgJw1IOmgheOBruWItue0hCjlr77osaHjg6rjg53jgrjjg4jjg6rlpJbjga7lpInmm7Tjg7voqq3jgb/lj5bjgorjgIFgLmdpdGDjg7voqo3oqLzmg4XloLHjg7tgLmVudmAg44Gu5aSJ5pu044CB44Ko44O844K444Kn44Oz44OI5ZCR44GR6Kit5a6a44Gu54Sh5pat44Gu5aSJ5pu044CBY29tbWl044CBcHVzaOOAgVBSIOS9nOaIkOOAgeS+neWtmOi/veWKoOOAgeegtOWjiueahOOBquaTjeS9nOOAgeWklumDqOOBuOOBrumAgeS/oSnjga/lpInjgo/jgonjgarjgYTjgILoqLHlj6/jgZXjgozjgZ/jgrPjg57jg7Pjg4njga7lrp/ooYzjgpLlj6Plrp/jgavjgZPjgozjgonjgpLooYzjgo/jgarjgYTjgII="
        $addendum = ($addLines -join "`n")
    }
    if ($addendum) { $promptText = $safety + "`n`n" + $addendum + "`n`n---`n`n" + $spec }
    else { $promptText = $safety + "`n`n---`n`n" + $spec }
    [IO.File]::WriteAllText($script:promptFile, $promptText, $Utf8NoBom)

    # ---- wrapper arguments ----
    $procArgs = @("-PromptFile", $script:promptFile, "-WorkDir", $root, "-Timeout", [string]$Timeout,
        "-MaxBudgetUsd", ([string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0}", $MaxBudgetUsd)),
        "-AgentMode", "accept-edits")
    if ($Model) { $procArgs += @("-Model", $Model) }
    # Attachments (an array cannot be repeated across `powershell -File`) go through one UTF-8 list file.
    if ($Attachment.Count -gt 0 -or $AttachmentList) {
        $lines = New-Object Collections.Generic.List[string]
        foreach ($a in $Attachment) { if (-not [string]::IsNullOrWhiteSpace($a)) { $lines.Add($a) } }
        if ($AttachmentList) {
            if (-not (Test-Path -LiteralPath $AttachmentList -PathType Leaf)) { Fail 1 "Attachment list not found: $AttachmentList" }
            foreach ($l in (Get-Content -LiteralPath $AttachmentList -Encoding UTF8)) { if (-not [string]::IsNullOrWhiteSpace($l)) { $lines.Add($l) } }
        }
        $script:attachTemp = Join-Path ([IO.Path]::GetTempPath()) ("claude-attach-" + [guid]::NewGuid().ToString("N") + ".txt")
        [IO.File]::WriteAllText($script:attachTemp, (($lines.ToArray() -join "`n") + "`n"), $Utf8NoBom)
        $procArgs += @("-AttachmentList", $script:attachTemp)
    }
    $procArgs += $allowArgs
    if ($Allow.Count -gt 0) {
        $procArgs += "-NoSecretDeny"
        [Console]::Error.WriteLine("CLAUDE: -Allow given: the secret-read deny list is disabled for this run (approved protected files must be editable).")
    }

    # ---- git guard: record now (Claude has not started), compare right after the wrapper, before any git command ----
    # A failure to record stops without starting Claude (exit 7); a failure to compare counts as a change (exit 6).
    try { $guardBefore = Get-GitGuardState $root }
    catch {
        [Console]::Error.WriteLine("CLAUDE: git guard: cannot record the Git control files: $($_.Exception.Message)")
        Write-Output "[CLAUDE_GIT_GUARD_FAILED] The state of the files that control Git execution could not be recorded, so Claude was not started and no further git command was run. $($_.Exception.Message)"
        $exitCode = 7
    }
    if ($exitCode -eq 0) {
        # The wrapper's output is not captured: it streams, so the report precedes the verification log.
        & powershell -NoProfile -ExecutionPolicy Bypass -File $wrapper @procArgs
        $code = $LASTEXITCODE
        try { $guardChanges = @(Compare-GitGuardState $guardBefore (Get-GitGuardState $root)) }
        catch { $guardChanges = @("unverifiable: $($_.Exception.Message)") }
        if ($guardChanges.Count) {
            foreach ($c in $guardChanges) { [Console]::Error.WriteLine("CLAUDE: git guard: $c") }
            Write-Output "[CLAUDE_GIT_CONFIG_CHANGED] Files that control Git execution changed during the run, so no git command was run (no verification, no session update; the working tree was left as is). Changed: $($guardChanges -join '; ')"
            $exitCode = 6
        }
    }
    if ($exitCode -eq 0) {
        # claude-verify runs in-process: `powershell -File` cannot bind a repeated/array -Allow.
        if ($Allow.Count -gt 0) { & $verify check -Repo $root -Snapshot $snapshot -Allow $Allow }
        else { & $verify check -Repo $root -Snapshot $snapshot }
        $verifyCode = $LASTEXITCODE

        # Exit precedence (most severe first): session write failure (4) > verify failure > wrapper failure > 0
        $sessionWriteFailed = $false
        if ($Session) {
            $finalDirty = @(Get-DirtyPaths)
            $newSet = New-Object Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
            foreach ($p in $owned) { [void]$newSet.Add($p) }
            foreach ($p in $finalDirty) { [void]$newSet.Add($p) }
            $newOwned = @($newSet | Sort-Object)
            try {
                Write-Session $sessionPath $snapshot $round $newOwned
                Write-Output "[CLAUDE_SESSION] round=$round owned=$($newOwned.Count) path=$sessionPath"
                [Console]::Error.WriteLine("CLAUDE: owned=$(Join-Display $newOwned)")
            } catch { $sessionWriteFailed = $true }
        }
        if ($sessionWriteFailed) { Fail 4 "Could not update session file $sessionPath (wrapper_exit=$code verify_exit=$verifyCode)" }
        if ($verifyCode -ne 0) { Fail $verifyCode "Post-execution verification failed. Changes were not rolled back." }
        if ($code -ne 0) { Fail $code "Claude run failed with exit code $code. See the wrapper output above." }
    }
} finally {
    Invoke-Cleanup
}
exit $exitCode
