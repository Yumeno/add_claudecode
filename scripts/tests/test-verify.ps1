$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$verify = Join-Path (Split-Path -Parent $PSScriptRoot) "claude-verify.ps1"
$root = Join-Path ([IO.Path]::GetTempPath()) ("claude verify 日本語 " + [Guid]::NewGuid())
$repo = Join-Path $root "repo"
$snap = Join-Path $root "snapshot.json"
$hookSnap = Join-Path $root "hook-snapshot.json"
$externalSnap = Join-Path $root "external-snapshot.json"
$submoduleSnap = Join-Path $root "submodule-snapshot.json"

function Run-Verify([string[]]$VerifyArgs, [int]$Expected) {
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verify @VerifyArgs 2>&1
    if ($LASTEXITCODE -ne $Expected) { throw "expected $Expected, got $LASTEXITCODE`n$($out -join "`n")" }
    return ($out -join "`n")
}

try {
    New-Item -ItemType Directory -Path $repo | Out-Null
    & git -C $repo init -q
    & git -C $repo config user.email test@example.invalid
    & git -C $repo config user.name Test
    Set-Content -LiteralPath (Join-Path $repo "normal.txt") -Value "base" -Encoding UTF8
    & git -C $repo add normal.txt
    & git -C $repo commit -qm initial

    $out = Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $snap) -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_OK\]") { throw "snapshot sentinel missing" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap) -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_OK\]") { throw "check sentinel missing" }

    Set-Content -LiteralPath (Join-Path $repo "normal.txt") -Value "changed" -Encoding UTF8
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap) -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_OK\].*status") { throw "status comparison missing" }

    Set-Content -LiteralPath (Join-Path $repo ".env") -Value "secret" -Encoding UTF8
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap) -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_VIOLATION\].*\.env") { throw "protected violation missing" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap, "-Allow", ".env") -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_ALLOWED\].*\.env") { throw "allow sentinel missing" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap, "-Allow", "../.env") -Expected 2
    if ($out -notmatch "\[CLAUDE_VERIFY_ERROR\]") { throw "invalid allow error missing" }

    & git -C $repo add normal.txt
    & git -C $repo commit -qm changed
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $snap, "-Allow", ".env") -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_VIOLATION\].*HEAD") { throw "HEAD violation missing" }

    $hook = Join-Path $repo ".git\hooks\test-hook"
    $hookCreated = $false
    try {
        New-Item -ItemType SymbolicLink -Path $hook -Target (Join-Path $repo "normal.txt") -ErrorAction Stop | Out-Null
        $hookCreated = $true
        [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $hookSnap) -Expected 0)
        Remove-Item -LiteralPath $hook -Force
        $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $hookSnap) -Expected 1
        if ($out -notmatch "\[CLAUDE_VERIFY_VIOLATION\].*\.git/hooks/test-hook") { throw "symlink hook violation missing" }
    } catch {
        if ($hookCreated) { throw }
        Write-Output "SKIP: symlink hook test ($($_.Exception.Message))"
    } finally {
        Remove-Item -LiteralPath $hook -Force -ErrorAction SilentlyContinue
    }

    $outside = Join-Path $root "outside.txt"
    Set-Content -LiteralPath $outside -Value "outside" -Encoding UTF8
    $externalLink = Join-Path $repo "external-link"
    $externalLinkCreated = $false
    try {
        New-Item -ItemType SymbolicLink -Path $externalLink -Target $outside -ErrorAction Stop | Out-Null
        $externalLinkCreated = $true
        $out = Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $externalSnap) -Expected 2
        if ($out -notmatch "\[CLAUDE_VERIFY_ERROR\] symlink escapes repository: external-link ->") { throw "escaping symlink error missing" }
    } catch {
        if ($externalLinkCreated) { throw }
        Write-Output "SKIP: escaping symlink test ($($_.Exception.Message))"
    } finally {
        Remove-Item -LiteralPath $externalLink -Force -ErrorAction SilentlyContinue
    }

    Set-Content -LiteralPath (Join-Path $repo ".gitmodules") -Value "[submodule `"sample`"]`n`tpath = sample`n`turl = local" -Encoding UTF8
    $out = Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $submoduleSnap) -Expected 2
    if ($out -notmatch "\[CLAUDE_VERIFY_ERROR\] repository contains submodules; not supported by claude-verify") { throw "submodule rejection missing" }

    Remove-Item -LiteralPath (Join-Path $repo ".gitmodules") -Force
    $repoFile = Join-Path $root "repo-file.txt"
    [IO.File]::WriteAllText($repoFile, $repo, (New-Object Text.UTF8Encoding($false)))
    $repoFileSnap = Join-Path $root "repofile-snapshot.json"
    $out = Run-Verify -VerifyArgs @("snapshot", "-RepoFile", $repoFile, "-Snapshot", $repoFileSnap) -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_OK\] snapshot created") { throw "RepoFile snapshot failed on Japanese repo path" }
    $out = Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-RepoFile", $repoFile, "-Snapshot", $repoFileSnap) -Expected 2
    if ($out -notmatch "mutually exclusive") { throw "RepoFile + Repo conflict not caught" }
    $out = Run-Verify -VerifyArgs @("snapshot", "-Snapshot", $repoFileSnap) -Expected 2
    if ($out -notmatch "Either -Repo or -RepoFile is required") { throw "missing Repo/RepoFile not caught" }
    $missingFile = Join-Path $root "does-not-exist.txt"
    $out = Run-Verify -VerifyArgs @("snapshot", "-RepoFile", $missingFile, "-Snapshot", $repoFileSnap) -Expected 2
    if ($out -notmatch "RepoFile not found") { throw "missing RepoFile not caught" }
    $emptyFile = Join-Path $root "empty.txt"
    Set-Content -LiteralPath $emptyFile -Value "" -NoNewline
    $out = Run-Verify -VerifyArgs @("snapshot", "-RepoFile", $emptyFile, "-Snapshot", $repoFileSnap) -Expected 2
    if ($out -notmatch "empty") { throw "empty RepoFile not caught" }
    # --- permission hardening: refs / packed-refs / info/exclude / config.worktree ---
    Remove-Item -LiteralPath (Join-Path $repo ".env") -Force -ErrorAction SilentlyContinue
    $v2Snap = Join-Path $root "v2-snapshot.json"
    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)
    if ((Get-Content -LiteralPath $v2Snap -Raw -Encoding UTF8 | ConvertFrom-Json).version -ne 2) { throw "snapshot version is not 2" }
    $v1Snap = Join-Path $root "v1-snapshot.json"
    $v1Text = (Get-Content -LiteralPath $v2Snap -Raw -Encoding UTF8) -replace '"version":\s*2', '"version": 1'
    [IO.File]::WriteAllText($v1Snap, $v1Text, (New-Object Text.UTF8Encoding($false)))
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v1Snap) -Expected 2
    if ($out -notmatch "\[CLAUDE_VERIFY_ERROR] Snapshot format") { throw "v1 snapshot not rejected" }

    & git -C $repo branch newbranch
    & git -C $repo tag newtag
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_VIOLATION\] protected change: \.git/refs/heads/newbranch") { throw "new branch violation missing" }
    if ($out -notmatch "protected change: \.git/refs/tags/newtag") { throw "new tag violation missing" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap, "-Allow", ".git/refs/heads/newbranch") -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_ALLOWED\] protected change: \.git/refs/heads/newbranch" -or $out -notmatch "VIOLATION\] protected change: \.git/refs/tags/newtag") { throw "ref allow wrong" }

    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)
    & git -C $repo branch -D newbranch -q
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 1
    if ($out -notmatch "protected change: \.git/refs/heads/newbranch") { throw "ref deletion violation missing" }

    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)
    & git -C $repo pack-refs --all
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 1
    if ($out -notmatch "protected change: \.git/packed-refs") { throw "packed-refs violation missing" }

    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)
    New-Item -ItemType Directory -Force -Path (Join-Path $repo ".git\info") | Out-Null
    Add-Content -LiteralPath (Join-Path $repo ".git\info\exclude") -Value "ignored-by-exclude"
    Set-Content -LiteralPath (Join-Path $repo ".git\config.worktree") -Value "[user]`n`tname = X"
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 1
    if ($out -notmatch "protected change: \.git/info/exclude" -or $out -notmatch "protected change: \.git/config\.worktree") { throw "exclude/config.worktree violation missing" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap, "-Allow", ".git/info/exclude") -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_ALLOWED\] protected change: \.git/info/exclude" -or $out -notmatch "VIOLATION\] protected change: \.git/config\.worktree") { throw "exclude allow wrong" }
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap, "-Allow", ".git/config.worktree") -Expected 1
    if ($out -notmatch "\[CLAUDE_VERIFY_ALLOWED\] protected change: \.git/config\.worktree") { throw "config.worktree allow missing" }
    Remove-Item -LiteralPath (Join-Path $repo ".git\config.worktree") -Force
    Set-Content -LiteralPath (Join-Path $repo ".git\info\exclude") -Value "# restored"

    # --- globally ignored file still shows as dirty ---
    $gIgnore = Join-Path $root "global-ignore"
    Set-Content -LiteralPath $gIgnore -Value "globally-ignored.txt" -Encoding ASCII
    & git -C $repo config core.excludesFile $gIgnore
    Set-Content -LiteralPath (Join-Path $repo "globally-ignored.txt") -Value "x"
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 1
    if ($out -notmatch "\?\? globally-ignored\.txt") { throw "globally ignored file hidden" }
    Remove-Item -LiteralPath (Join-Path $repo "globally-ignored.txt") -Force
    & git -C $repo config --unset core.excludesFile
    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)

    # --- customization warnings (do not affect exit code) ---
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0
    if ($out -match "CLAUDE_VERIFY_CUSTOMIZATION") { throw "unexpected customization warning" }
    $nihon = ([string][char]0x65E5) + [char]0x672C
    foreach ($d in @("sub\.claude", ".github\workflows", ".agents", "dir with space\.codex")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $repo $d) | Out-Null
    }
    foreach ($f in @("sub\.claude\x.md", "AGENTS.md", ".github\workflows\x.yml", "dir with space\.codex\a b.md",
            "dir with space\.codex\$nihon.md", "plain-file.txt", ".github\other.yml", "CLAUDE.md.bak")) {
        Set-Content -LiteralPath (Join-Path $repo $f) -Value "a"
    }
    & git -C $repo mv normal.txt .agents/renamed.txt
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0
    foreach ($w in @("sub/.claude/x.md", "AGENTS.md", ".github/workflows/x.yml", ".agents/renamed.txt",
            "dir with space/.codex/a b.md", "dir with space/.codex/$nihon.md")) {
        if ($out -notmatch ("\[CLAUDE_VERIFY_CUSTOMIZATION\] " + [regex]::Escape($w) + "(\r?\n|$)")) { throw "customization warning missing: $w" }
    }
    foreach ($w in @("plain-file.txt", ".github/other.yml", "CLAUDE.md.bak", "normal.txt")) {
        if ($out -match ("CUSTOMIZATION\] " + [regex]::Escape($w) + "(\r?\n|$)")) { throw "unexpected customization warning: $w" }
    }
    if ($out -notmatch "\[CLAUDE_VERIFY_OK\] no unapproved changes") { throw "customization changed the verdict" }
    & git -C $repo add -A
    & git -C $repo commit -qm custom
    [void](Run-Verify -VerifyArgs @("snapshot", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0)
    & git -C $repo mv AGENTS.md renamed-agents.txt
    $out = Run-Verify -VerifyArgs @("check", "-Repo", $repo, "-Snapshot", $v2Snap) -Expected 0
    if ($out -notmatch "\[CLAUDE_VERIFY_CUSTOMIZATION\] AGENTS\.md" -or $out -match "CUSTOMIZATION\] renamed-agents\.txt") { throw "rename old-path warning wrong" }
    Write-Output "test-verify.ps1: OK"
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
