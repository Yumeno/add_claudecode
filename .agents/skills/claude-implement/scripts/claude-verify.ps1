param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet("snapshot", "check")]
    [string]$Command,
    [string]$Repo = "",
    [string]$RepoFile = "",
    [Parameter(Mandatory = $true)]
    [string]$Snapshot,
    [string[]]$Allow = @()
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding

function Fail([string]$Message) {
    Write-Output "[CLAUDE_VERIFY_ERROR] $Message"
    exit 2
}

if ([string]::IsNullOrEmpty($Repo) -and [string]::IsNullOrEmpty($RepoFile)) {
    Fail "Either -Repo or -RepoFile is required"
}
if (-not [string]::IsNullOrEmpty($Repo) -and -not [string]::IsNullOrEmpty($RepoFile)) {
    Fail "-Repo and -RepoFile are mutually exclusive"
}
if (-not [string]::IsNullOrEmpty($RepoFile)) {
    if (-not (Test-Path -LiteralPath $RepoFile -PathType Leaf)) {
        Fail "RepoFile not found: $RepoFile"
    }
    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    try {
        $Repo = [IO.File]::ReadAllText($RepoFile, $utf8Strict)
    } catch {
        Fail "RepoFile is not valid UTF-8"
    }
    $Repo = $Repo.TrimEnd([char[]]"`r`n")
    if ([string]::IsNullOrWhiteSpace($Repo)) {
        Fail "RepoFile contents are empty"
    }
    if (-not (Test-Path -LiteralPath $Repo -PathType Container)) {
        Fail "Repository path read from RepoFile does not exist"
    }
}

function Invoke-Git([string[]]$Arguments, [switch]$AllowFailure) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $result = & git -C $script:RepoRoot @Arguments 2>&1
    $ErrorActionPreference = $previous
    if ($LASTEXITCODE -ne 0) {
        if ($AllowFailure) { return "" }
        throw ($result -join "`n")
    }
    return (($result | Where-Object { $_ -notmatch '^warning: unable to access .*\.config/git/ignore' }) -join "`n")
}

function Relative-Path([string]$FullName) {
    $root = $script:RepoRoot.TrimEnd("\", "/") + "\"
    if (-not $FullName.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw "repository path escape"
    }
    return $FullName.Substring($root.Length).Replace("\", "/")
}

function Is-Protected([string]$Path) {
    $p = $Path.Replace("\", "/")
    $name = [IO.Path]::GetFileName($p)
    if ($p -ieq ".git/config" -or $p -ieq ".git/config.worktree" -or $p -ieq ".git/packed-refs" -or
        $p -ieq ".git/info/exclude" -or $p -ilike ".git/hooks/*" -or $p -ilike ".git/refs/*") { return $true }
    if ($name -ieq ".env" -or $name -ilike ".env.*") { return $true }
    return $name -imatch '\.(pem|key|p12|pfx)$'
}

function File-State([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    $kind = "file"
    $target = $null
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        $kind = "reparse"
        $target = [string]@($item.Target)[0]
    }
    if ($kind -eq "reparse") {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes([string]$target)
            $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
        } finally { $sha.Dispose() }
    } else {
        $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return [ordered]@{ kind = $kind; target = $target; sha256 = $hash }
}

function Assert-SnapshotSafe {
    if (Test-Path -LiteralPath (Join-Path $script:RepoRoot ".gitmodules")) {
        Fail "repository contains submodules; not supported by claude-verify"
    }
    $modules = Invoke-Git @("rev-parse", "--path-format=absolute", "--git-path", "modules")
    if ((Test-Path -LiteralPath $modules -PathType Container) -and
        @(Get-ChildItem -LiteralPath $modules -Force -Directory -ErrorAction Stop).Count -gt 0) {
        Fail "repository contains submodules; not supported by claude-verify"
    }

    $rootPrefix = $script:RepoRoot + [IO.Path]::DirectorySeparatorChar
    $items = @(Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Force -ErrorAction Stop |
        Where-Object {
            $_.FullName -notlike "$($script:RepoRoot)\.git\*" -and
            ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
        })
    foreach ($item in $items) {
        $rel = Relative-Path $item.FullName
        $targetValue = @($item.Target)[0]
        if ([string]::IsNullOrWhiteSpace([string]$targetValue)) {
            Fail "cannot resolve symlink target: $rel"
        }
        if ([IO.Path]::IsPathRooted([string]$targetValue)) {
            $candidate = [IO.Path]::GetFullPath([string]$targetValue)
        } else {
            $candidate = [IO.Path]::GetFullPath((Join-Path $item.DirectoryName ([string]$targetValue)))
        }
        if (Test-Path -LiteralPath $candidate) {
            $candidate = (Resolve-Path -LiteralPath $candidate).Path
        }
        if ($candidate -ine $script:RepoRoot -and
            -not $candidate.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Fail "symlink escapes repository: $rel -> $candidate"
        }
    }
}

function Protected-State {
    $state = [ordered]@{}
    $items = @(Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Force -File -ErrorAction Stop |
        Where-Object { $_.FullName -notlike "$($script:RepoRoot)\.git\*" })
    foreach ($item in $items) {
        $rel = Relative-Path $item.FullName
        if (Is-Protected $rel) { $state[$rel] = File-State $item.FullName }
    }
    foreach ($name in @("config", "config.worktree", "packed-refs", "info/exclude")) {
        $gp = Invoke-Git @("rev-parse", "--path-format=absolute", "--git-path", $name)
        if (Test-Path -LiteralPath $gp -PathType Leaf) { $state[".git/$name"] = File-State $gp }
    }
    foreach ($dirName in @("hooks", "refs")) {
        $dir = Invoke-Git @("rev-parse", "--path-format=absolute", "--git-path", $dirName)
        if (Test-Path -LiteralPath $dir -PathType Container) {
            foreach ($item in (Get-ChildItem -LiteralPath $dir -Recurse -Force |
                Where-Object { -not $_.PSIsContainer })) {
                $subRel = $item.FullName.Substring($dir.Length).TrimStart("\", "/").Replace("\", "/")
                $state[".git/$dirName/$subRel"] = File-State $item.FullName
            }
        }
    }
    return $state
}

function Current-State {
    return [ordered]@{
        version = 2
        implementation = "powershell"
        repo = $script:RepoRoot
        head = Invoke-Git @("rev-parse", "HEAD")
        branch = Invoke-Git @("symbolic-ref", "--quiet", "--short", "HEAD") -AllowFailure
        status = Invoke-Git @("-c", "core.excludesFile=", "-c", "core.quotepath=true", "status", "--porcelain=v1", "--untracked-files=all")
        protected = Protected-State
    }
}

function Status-Paths {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "git"
    $psi.Arguments = '-C "' + $script:RepoRoot + '" -c core.excludesFile= status --porcelain=v1 -z --untracked-files=all'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $proc = [Diagnostics.Process]::Start($psi)
    $text = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) { throw "git status failed" }
    $tokens = $text.Split([char]0)
    $paths = New-Object Collections.Generic.List[string]
    $i = 0
    while ($i -lt $tokens.Count) {
        $entry = $tokens[$i]; $i++
        if ($entry.Length -lt 4) { continue }
        $paths.Add($entry.Substring(3))
        if ($entry.Substring(0, 2) -match '[RC]' -and $i -lt $tokens.Count) { $paths.Add($tokens[$i]); $i++ }
    }
    return $paths
}

function Is-Customization([string]$Path) {
    $parts = $Path.Replace("\", "/").Split("/")
    $last = $parts.Count - 1
    if (@("CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "GEMINI.md", ".mcp.json") -contains $parts[$last]) { return $true }
    for ($i = 0; $i -lt $last; $i++) {
        if (@(".claude", ".agents", ".agent", "_agents", "_agent", ".codex", ".gemini") -contains $parts[$i]) { return $true }
        if ($parts[$i] -ieq ".github" -and $i + 1 -lt $last -and $parts[$i + 1] -ieq "workflows") { return $true }
    }
    return $false
}

function Same-Value($A, $B) {
    return (($A | ConvertTo-Json -Depth 8 -Compress) -ceq ($B | ConvertTo-Json -Depth 8 -Compress))
}

try {
    $script:RepoRoot = (Resolve-Path -LiteralPath $Repo).Path.TrimEnd("\", "/")
    $gitTop = (Resolve-Path -LiteralPath (Invoke-Git @("rev-parse", "--show-toplevel"))).Path.TrimEnd("\", "/")
    if ($gitTop -ine $script:RepoRoot) {
        Fail "Repo must be the Git repository root"
    }
    $snapshotFull = [IO.Path]::GetFullPath($Snapshot)
    if ($snapshotFull.StartsWith($script:RepoRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        Fail "Snapshot must be stored outside the repository"
    }

    if ($Command -eq "snapshot") {
        if ($Allow.Count -gt 0) { Fail "Allow is valid only with check" }
        $parent = Split-Path -Parent $snapshotFull
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { Fail "Snapshot directory does not exist" }
        Assert-SnapshotSafe
        Current-State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $snapshotFull -Encoding UTF8
        Write-Output "[CLAUDE_VERIFY_OK] snapshot created"
        exit 0
    }

    if (-not (Test-Path -LiteralPath $snapshotFull -PathType Leaf)) { Fail "Snapshot not found" }
    $before = Get-Content -LiteralPath $snapshotFull -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($before.version -ne 2 -or $before.implementation -cne "powershell" -or $before.repo -ine $script:RepoRoot) {
        Fail "Snapshot format, implementation, or repository mismatch"
    }
    $after = Current-State
    $violations = New-Object Collections.Generic.List[string]
    if ($before.head -cne $after.head) { $violations.Add("HEAD changed") }
    if ($before.branch -cne $after.branch) { $violations.Add("branch changed") }
    if ($before.status -cne $after.status) {
        Write-Output "[CLAUDE_VERIFY_OK] working tree status changed"
    }
    Write-Output "### git status --porcelain=v1 --untracked-files=all"
    Write-Output $after.status
    Write-Output "### git diff HEAD --stat"
    Write-Output (Invoke-Git @("diff", "HEAD", "--stat"))
    $warned = New-Object Collections.Generic.HashSet[string]
    foreach ($sp in (Status-Paths)) {
        if ((Is-Customization $sp) -and $warned.Add($sp)) { Write-Output "[CLAUDE_VERIFY_CUSTOMIZATION] $sp" }
    }

    $beforeProtected = @{}
    $before.protected.PSObject.Properties | ForEach-Object { $beforeProtected[$_.Name] = $_.Value }
    $afterProtected = $after.protected
    $paths = @($beforeProtected.Keys + $afterProtected.Keys | Sort-Object -Unique)
    $changed = @($paths | Where-Object {
        -not $beforeProtected.ContainsKey($_) -or -not $afterProtected.Contains($_) -or
        -not (Same-Value $beforeProtected[$_] $afterProtected[$_])
    })
    $allowed = New-Object Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($raw in $Allow) {
        $p = $raw.Replace("\", "/")
        if ([IO.Path]::IsPathRooted($raw) -or $p -match '(^|/)\.\.(/|$)' -or
            $p.IndexOfAny([char[]]"*?[]") -ge 0 -or $p.EndsWith("/") -or -not (Is-Protected $p) -or
            -not ($changed -icontains $p)) { Fail "Invalid or overbroad allow path: $raw" }
        [void]$allowed.Add($p)
    }
    foreach ($p in $changed) {
        if ($allowed.Contains($p)) {
            Write-Output "[CLAUDE_VERIFY_ALLOWED] protected change: $p"
        } else {
            $violations.Add("protected change: $p")
        }
    }
    if ($violations.Count -gt 0) {
        $violations | ForEach-Object { Write-Output "[CLAUDE_VERIFY_VIOLATION] $_" }
        exit 1
    }
    Write-Output "[CLAUDE_VERIFY_OK] no unapproved changes"
    exit 0
} catch {
    Fail $_.Exception.Message
}
