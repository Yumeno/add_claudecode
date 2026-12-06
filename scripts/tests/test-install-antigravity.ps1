$ErrorActionPreference = "Continue"
# Installer test (antigravity). test-install-gemini.ps1 / test-install-antigravity.ps1 are the same with other constants.
$Target = "antigravity"
$DefaultRel = ".gemini\antigravity-cli"
$Installer = Join-Path (Split-Path $PSScriptRoot -Parent) "install-for-$Target.ps1"
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Source = Join-Path $Repo ".agents\skills"
$Root = Join-Path ([IO.Path]::GetTempPath()) ("add_claudecode_install_" + [guid]::NewGuid().ToString("N"))
$Dest = Join-Path $Root "install root"
$Names = @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models", "claude-implement")
# "Skill" + katakana-based Japanese message fragment, as base64(UTF-8): the part after "CLI".
$JaFragment = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("55SoU2tpbGzjgpLjgqTjg7Pjgrnjg4jjg7zjg6vjgZfjgb7jgZfjgZ8="))
$passed = 0; $failed = 0; $skipped = 0
function Test-Case($Name, [scriptblock]$Body) {
    try { $result = & $Body; if ($result -eq "SKIP") { $script:skipped++; Write-Host "SKIP $Name" } else { $script:passed++; Write-Host "PASS $Name" } }
    catch { $script:failed++; Write-Host "FAIL $Name -- $_" }
}
function Install { param($D = $Dest) $o = & powershell -NoProfile -ExecutionPolicy Bypass -File $Installer -DestinationRoot $D; if ($LASTEXITCODE -ne 0) { throw "installer failed" }; return $o }
function Get-TreeHash($Path) {
    $base = (Resolve-Path -LiteralPath $Path).Path.TrimEnd('\')
    $items = Get-ChildItem -LiteralPath $Path -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($base.Length) + ":" + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }
    return ($items -join "|")
}
function Set-DenyWrite($Path) {
    $acl = Get-Acl -LiteralPath $Path; $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($identity, [Security.AccessControl.FileSystemRights]::Write, "ContainerInherit,ObjectInherit", "None", "Deny")
    $acl.AddAccessRule($rule); Set-Acl -LiteralPath $Path -AclObject $acl
}
try {
    Test-Case "installs managed skills" { Install | Out-Null; foreach ($n in $Names) { if (-not (Test-Path (Join-Path $Dest "skills\$n\SKILL.md"))) { throw $n } } }
    Test-Case "installed tree matches source" { foreach ($n in $Names) { if ((Get-TreeHash (Join-Path $Source $n)) -ne (Get-TreeHash (Join-Path $Dest "skills\$n"))) { throw "differs: $n" } } }
    Test-Case "only managed skills present" { foreach ($d in Get-ChildItem (Join-Path $Dest "skills") -Directory) { if ($Names -notcontains $d.Name) { throw $d.Name } } }
    Test-Case "nothing outside skills dir" { if (Test-Path (Join-Path $Dest "scripts")) { throw "scripts under root" } }
    Test-Case "preserves unrelated skills and replaces managed skill" {
        New-Item -ItemType Directory -Force -Path (Join-Path $Dest "skills\unrelated") | Out-Null
        Set-Content (Join-Path $Dest "skills\unrelated\keep.txt") x
        Set-Content (Join-Path $Dest "skills\ask-claude\stale.txt") x
        Install | Out-Null
        if (-not (Test-Path (Join-Path $Dest "skills\unrelated\keep.txt")) -or (Test-Path (Join-Path $Dest "skills\ask-claude\stale.txt"))) { throw "preservation" }
    }
    Test-Case "is idempotent and absorbs stale new" {
        Install | Out-Null; Install | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $Dest "skills\ask-claude.new") | Out-Null
        Set-Content (Join-Path $Dest "skills\ask-claude.new\leftover.txt") x
        Install | Out-Null
        if (Test-Path (Join-Path $Dest "skills\ask-claude.new")) { throw "new" }
    }
    Test-Case "absorbs stale old (crash recovery)" {
        Move-Item -LiteralPath (Join-Path $Dest "skills\ask-claude") -Destination (Join-Path $Dest "skills\ask-claude.old")
        Install | Out-Null
        if (-not (Test-Path (Join-Path $Dest "skills\ask-claude\SKILL.md")) -or (Test-Path (Join-Path $Dest "skills\ask-claude.old")) -or (Test-Path (Join-Path $Dest "skills\ask-claude.new"))) { throw "crash recovery" }
    }
    Test-Case "default destination root" {
        $home2 = Join-Path $Root "home"; New-Item -ItemType Directory -Force -Path $home2 | Out-Null
        $saved = $env:USERPROFILE
        try { $env:USERPROFILE = $home2; & powershell -NoProfile -ExecutionPolicy Bypass -File $Installer | Out-Null; if ($LASTEXITCODE -ne 0) { throw "installer failed" } } finally { $env:USERPROFILE = $saved }
        if (-not (Test-Path (Join-Path $home2 "$DefaultRel\skills\ask-claude\SKILL.md"))) { throw "default root" }
    }
    Test-Case "missing source fails before touching destination" {
        $fx = Join-Path $Root "fx"; $fxDest = Join-Path $Root "fxdest"
        New-Item -ItemType Directory -Force -Path (Join-Path $fx "scripts"), (Join-Path $fx ".agents\skills"), (Join-Path $fxDest "skills\ask-claude") | Out-Null
        Copy-Item -LiteralPath $Installer -Destination (Join-Path $fx "scripts")
        foreach ($n in @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models")) {
            New-Item -ItemType Directory -Force -Path (Join-Path $fx ".agents\skills\$n") | Out-Null
            Set-Content (Join-Path $fx ".agents\skills\$n\SKILL.md") x
        }
        Set-Content (Join-Path $fxDest "skills\ask-claude\previous.txt") x
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fx "scripts\install-for-$Target.ps1") -DestinationRoot $fxDest 2>&1; $code = $LASTEXITCODE
        if ($code -eq 0 -or "$out" -notmatch "Missing source skill: claude-implement") { throw "no failure: $out" }
        if (-not (Test-Path (Join-Path $fxDest "skills\ask-claude\previous.txt")) -or (Test-Path (Join-Path $fxDest "skills\ask-claude-with-context"))) { throw "destination touched" }
        # directory present but SKILL.md missing
        New-Item -ItemType Directory -Force -Path (Join-Path $fx ".agents\skills\claude-implement") | Out-Null
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fx "scripts\install-for-$Target.ps1") -DestinationRoot $fxDest 2>&1; $code = $LASTEXITCODE
        if ($code -eq 0 -or "$out" -notmatch "Missing source skill: claude-implement") { throw "no failure without SKILL.md: $out" }
    }
    Test-Case "Japanese completion message" {
        $out = (Install | Out-String)
        if ($out -notmatch [regex]::Escape($JaFragment)) { throw "message: $out" }
    }
    Test-Case "preserves old recovery copy when staging fails" {
        Install | Out-Null; $skills = Join-Path $Dest "skills"; $final = Join-Path $skills "ask-claude"; $old = "$final.old"
        Move-Item -LiteralPath $final -Destination $old; Set-Content (Join-Path $old "recovery-sentinel.txt") x
        $originalSddl = (Get-Acl -LiteralPath $skills).Sddl
        try {
            Set-DenyWrite $skills
            try { Set-Content (Join-Path $skills ".permission-probe.txt") x -ErrorAction Stop; Remove-Item (Join-Path $skills ".permission-probe.txt") -Force; return "SKIP" } catch {}
            $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $Installer -DestinationRoot $Dest 2>&1; $code = $LASTEXITCODE
            if ($code -eq 0 -or -not (Test-Path $old) -or "$out" -notmatch "Failed to stage new skill:") { throw "staging failure did not preserve old recovery copy: $out" }
        } finally {
            $a = Get-Acl -LiteralPath $skills; $a.SetSecurityDescriptorSddlForm($originalSddl); Set-Acl -LiteralPath $skills -AclObject $a -ErrorAction Stop
            if (Test-Path $old) { Move-Item -LiteralPath $old -Destination $final }
        }
    }
    Test-Case "read-only skills directory preserves prior content on failure" {
        Install | Out-Null; $skills = Join-Path $Dest "skills"; $sentinel = Join-Path $skills "ask-claude\previous.txt"; Set-Content $sentinel x
        $originalSddl = (Get-Acl -LiteralPath $skills).Sddl
        try {
            Set-DenyWrite $skills
            try { Set-Content (Join-Path $skills ".permission-probe.txt") x -ErrorAction Stop; Remove-Item (Join-Path $skills ".permission-probe.txt") -Force; return "SKIP" } catch {}
            $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $Installer -DestinationRoot $Dest 2>&1; $code = $LASTEXITCODE
            if ($code -eq 0 -or -not (Test-Path $sentinel)) { throw "read-only failure did not preserve prior content: $out" }
        } finally {
            $a = Get-Acl -LiteralPath $skills; $a.SetSecurityDescriptorSddlForm($originalSddl); Set-Acl -LiteralPath $skills -AclObject $a -ErrorAction Stop
        }
    }
    Test-Case "cleans promotion and staging artifacts" {
        Install | Out-Null
        if (Get-ChildItem (Join-Path $Dest skills) -Force | Where-Object { $_.Name -match '\.(new|old)$' }) { throw "artifact" }
        if (Get-ChildItem $Dest -Force | Where-Object { $_.Name -like '.add-claudecode-stage-*' }) { throw "stage" }
    }
    Test-Case "installer sources are ASCII-only" {
        foreach ($f in @($Installer, $PSCommandPath)) { foreach ($b in [IO.File]::ReadAllBytes($f)) { if ($b -gt 127) { throw "non-ASCII in $f" } } }
    }
} finally { Remove-Item $Root -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host "Passed: $passed; Failed: $failed; Skipped: $skipped"
if ($failed) { exit 1 }
