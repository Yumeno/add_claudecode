$ErrorActionPreference = "Continue"
# 1) Fixture-tree tests of tools\sync-skill-scripts.ps1
# 2) Real-tree check (sync tool -Check against this repo). This FAILS until tools\sync-skill-scripts.ps1
#    has been run (the canonical scripts are the source of truth; bundles are copies).
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Sync = Join-Path $Repo "tools\sync-skill-scripts.ps1"
$Tmp = Join-Path ([IO.Path]::GetTempPath()) ("add_claudecode_bundles_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $Tmp | Out-Null
$Skills = @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models", "claude-implement")
$Canon = @("claude-wrapper.sh", "claude-wrapper.ps1", "claude-implement.sh", "claude-implement.ps1", "claude-verify.sh", "claude-verify.ps1", "claude-implement-safety.txt")
$passed = 0; $failed = 0
$script:Fx = $null
function Test-Case($Name, [scriptblock]$Body) {
    try { & $Body | Out-Null; $script:passed++; Write-Host "PASS $Name" }
    catch { $script:failed++; Write-Host "FAIL $Name -- $_" }
}
function New-Fixture($Id) {
    $script:Fx = Join-Path $Tmp "fx$Id"
    New-Item -ItemType Directory -Force -Path (Join-Path $Fx "tools"), (Join-Path $Fx "scripts") | Out-Null
    Copy-Item -LiteralPath $Sync -Destination (Join-Path $Fx "tools")
    foreach ($f in $Canon) {
        $bytes = [Text.Encoding]::UTF8.GetBytes("canonical $f`r`nline2 ") + [byte[]](0xE3, 0x81, 0x82, 0x0A, 0x00, 0x01)
        [IO.File]::WriteAllBytes((Join-Path $Fx "scripts\$f"), $bytes)
    }
    foreach ($s in $Skills) {
        New-Item -ItemType Directory -Force -Path (Join-Path $Fx ".agents\skills\$s") | Out-Null
        Set-Content -LiteralPath (Join-Path $Fx ".agents\skills\$s\SKILL.md") -Value "x"
    }
    $lc = Join-Path $Fx ".agents\skills\ask-claude-with-context\scripts"
    New-Item -ItemType Directory -Force -Path $lc | Out-Null
    [IO.File]::WriteAllText((Join-Path $lc "collect-context.sh"), "local sh")
    [IO.File]::WriteAllText((Join-Path $lc "collect-context.ps1"), "local ps1")
}
function Invoke-FxSync([switch]$CheckMode) {
    $tool = Join-Path $Fx "tools\sync-skill-scripts.ps1"
    if ($CheckMode) { $o = & powershell -NoProfile -ExecutionPolicy Bypass -File $tool -Check 2>&1 }
    else { $o = & powershell -NoProfile -ExecutionPolicy Bypass -File $tool 2>&1 }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($o | Out-String) }
}
function Get-Bundle($Skill) { Join-Path $Fx ".agents\skills\$Skill\scripts" }
function Test-SameBytes($A, $B) {
    $x = [IO.File]::ReadAllBytes($A); $y = [IO.File]::ReadAllBytes($B)
    if ($x.Length -ne $y.Length) { return $false }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return $false } }
    return $true
}
function Get-FileCount($Dir) { @(Get-ChildItem -LiteralPath $Dir -File -Force).Count }
try {
    Test-Case "fixture: check fails when bundles missing" {
        New-Fixture 1; $r = Invoke-FxSync -CheckMode
        if ($r.Code -ne 1) { throw "code $($r.Code)" }
        if ($r.Out -notmatch "missing: \.agents/skills/ask-claude/scripts/claude-wrapper\.sh" -or $r.Out -notmatch "missing: \.agents/skills/claude-implement/scripts/claude-implement-safety\.txt") { throw $r.Out }
    }
    Test-Case "fixture: check changes nothing" {
        New-Fixture 2; Invoke-FxSync -CheckMode | Out-Null
        if ((Test-Path (Get-Bundle "ask-claude")) -or (Test-Path (Get-Bundle "claude-implement"))) { throw "check created files" }
    }
    Test-Case "fixture: copy is byte-identical and check passes" {
        New-Fixture 3; $r = Invoke-FxSync; if ($r.Code -ne 0) { throw $r.Out }
        foreach ($s in @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models")) {
            foreach ($f in @("claude-wrapper.sh", "claude-wrapper.ps1")) { if (-not (Test-SameBytes (Join-Path $Fx "scripts\$f") (Join-Path (Get-Bundle $s) $f))) { throw "$s/$f" } }
        }
        foreach ($f in $Canon) { if (-not (Test-SameBytes (Join-Path $Fx "scripts\$f") (Join-Path (Get-Bundle "claude-implement") $f))) { throw "implement/$f" } }
        $r = Invoke-FxSync -CheckMode; if ($r.Code -ne 0) { throw $r.Out }
    }
    Test-Case "fixture: bundle map is exact" {
        New-Fixture 4; Invoke-FxSync | Out-Null
        foreach ($s in @("ask-claude", "set-claude-model", "list-claude-models")) { if ((Get-FileCount (Get-Bundle $s)) -ne 2) { throw "$s count" } }
        if ((Get-FileCount (Get-Bundle "ask-claude-with-context")) -ne 4) { throw "context count" }
        if ((Get-FileCount (Get-Bundle "claude-implement")) -ne 7) { throw "implement count" }
        if (Test-Path (Join-Path (Get-Bundle "ask-claude") "claude-implement.sh")) { throw "extra implement in ask-claude" }
        if (Test-Path (Join-Path (Get-Bundle "claude-implement") "collect-context.sh")) { throw "collect-context in implement" }
    }
    Test-Case "fixture: collect-context untouched" {
        New-Fixture 5; Invoke-FxSync | Out-Null
        $b = Get-Bundle "ask-claude-with-context"
        if ([IO.File]::ReadAllText((Join-Path $b "collect-context.sh")) -ne "local sh" -or [IO.File]::ReadAllText((Join-Path $b "collect-context.ps1")) -ne "local ps1") { throw "changed" }
    }
    Test-Case "fixture: check detects difference and copy repairs" {
        New-Fixture 6; Invoke-FxSync | Out-Null
        $t = Join-Path (Get-Bundle "set-claude-model") "claude-wrapper.sh"; [IO.File]::WriteAllText($t, "tampered")
        $r = Invoke-FxSync -CheckMode
        if ($r.Code -ne 1 -or $r.Out -notmatch "differs: \.agents/skills/set-claude-model/scripts/claude-wrapper\.sh") { throw $r.Out }
        if ([IO.File]::ReadAllText($t) -ne "tampered") { throw "check modified file" }
        Invoke-FxSync | Out-Null
        $r = Invoke-FxSync -CheckMode; if ($r.Code -ne 0) { throw $r.Out }
    }
    Test-Case "fixture: extra file reported and not deleted" {
        New-Fixture 7; Invoke-FxSync | Out-Null
        $stray = Join-Path (Get-Bundle "ask-claude") "stray.txt"; Set-Content -LiteralPath $stray -Value x
        $r = Invoke-FxSync -CheckMode
        if ($r.Code -ne 1 -or $r.Out -notmatch "unexpected: \.agents/skills/ask-claude/scripts/stray\.txt") { throw $r.Out }
        $r = Invoke-FxSync
        if ($r.Code -ne 1 -or $r.Out -notmatch "unexpected:" -or -not (Test-Path -LiteralPath $stray)) { throw "copy mode: $($r.Out)" }
    }
    Test-Case "fixture: missing canonical source is error" {
        New-Fixture 8; Remove-Item -LiteralPath (Join-Path $Fx "scripts\claude-implement-safety.txt")
        $r = Invoke-FxSync -CheckMode
        if ($r.Code -ne 1 -or $r.Out -notmatch "missing canonical source: scripts/claude-implement-safety\.txt") { throw $r.Out }
        $r = Invoke-FxSync
        if ($r.Code -ne 1) { throw "copy mode code $($r.Code)" }
        if (Test-Path (Get-Bundle "ask-claude")) { throw "copied despite missing source" }
    }
    Test-Case "real: SKILL.md present for every managed skill" {
        foreach ($s in $Skills) { if (-not (Test-Path -LiteralPath (Join-Path $Repo ".agents\skills\$s\SKILL.md"))) { throw $s } }
    }
    Test-Case "real: collect-context present" {
        foreach ($f in @("collect-context.sh", "collect-context.ps1")) { if (-not (Test-Path -LiteralPath (Join-Path $Repo ".agents\skills\ask-claude-with-context\scripts\$f"))) { throw $f } }
    }
    Test-Case "real: bundles in sync with scripts" {
        $o = & powershell -NoProfile -ExecutionPolicy Bypass -File $Sync -Check 2>&1
        if ($LASTEXITCODE -ne 0) { throw (($o | Out-String).Trim()) }
    }
} finally { Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "Passed: $passed; Failed: $failed"
if ($failed) { exit 1 }
