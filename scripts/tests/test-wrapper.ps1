$ErrorActionPreference = "Continue"
$Wrapper = Join-Path (Split-Path $PSScriptRoot -Parent) "claude-wrapper.ps1"
$passed = 0
$failed = 0
$TempRoot = Join-Path ([IO.Path]::GetTempPath()) ("claude_wrapper_test_" + [guid]::NewGuid().ToString("N"))
$WorkDir = Join-Path $TempRoot "work dir"
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$env:PATH = "$PSScriptRoot;$env:PATH"
$env:FAKE_ARGS = Join-Path $TempRoot "args.txt"
$env:FAKE_STDIN = Join-Path $TempRoot "stdin.txt"
$env:FAKE_CWD = Join-Path $TempRoot "cwd.txt"
$env:FAKE_ENV = Join-Path $TempRoot "env.txt"
$env:FAKE_SETTINGS = Join-Path $TempRoot "settings.txt"
foreach ($name in @("CLAUDE_ALLOW_DANGEROUS", "CLAUDE_WRAPPER_CONFIG", "CLAUDE_WRAPPER_MODEL", "FAKE_MODE")) {
    [Environment]::SetEnvironmentVariable($name, $null)
}
$Utf8 = New-Object Text.UTF8Encoding($false)
# Non-ASCII test strings are built from code points so this file stays encoding-agnostic.
$JaTest = -join ([char]0x30c6, [char]0x30b9, [char]0x30c8)                       # katakana "TESUTO"
$JaAnswer = -join ([char]0x30c6, [char]0x30b9, [char]0x30c8, [char]0x56de, [char]0x7b54)
$JaPrompt = -join ([char]0x30c6, [char]0x30b9, [char]0x30c8, "_", [char]0x8cea, [char]0x554f)
$DenyDefault = '"Read(**/.env)","Read(**/.env.*)","Read(**/*.pem)","Read(**/*.key)","Read(**/*.p12)","Read(**/*.pfx)"'

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:passed++; Write-Host "PASS $Name" }
    catch { $script:failed++; Write-Host "FAIL $Name -- $_" }
}

function Quote-TestArg {
    param([string]$Value)
    if ($Value -notmatch '[\s"]' -and $Value -ne "") { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

# Runs the wrapper in a child powershell. Returns Code, Out (stdout), Err (stderr). $Env sets variables for this call only.
function Invoke-Wrapper {
    param([string[]]$Arguments, [hashtable]$Env = @{}, [string]$Script = $Wrapper)
    foreach ($f in @($env:FAKE_ARGS, $env:FAKE_STDIN, $env:FAKE_CWD, $env:FAKE_ENV, $env:FAKE_SETTINGS)) {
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

function Assert-True { param($Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Get-Args { return @(Get-Content -LiteralPath $env:FAKE_ARGS -Encoding UTF8) }
function Get-ArgAfter {
    param([string]$Flag)
    $a = Get-Args
    $i = [Array]::IndexOf([object[]]$a, $Flag)
    if ($i -lt 0 -or $i + 1 -ge $a.Count) { return $null }
    return [string]$a[$i + 1]
}
function Get-SettingsText { return ((Get-Content -LiteralPath $env:FAKE_SETTINGS -Raw -Encoding UTF8) -replace "[`r`n]", "") }
function Get-AllowedSettings { param([string[]]$Allow, [string]$Deny = $DenyDefault) return '{"permissions":{"allow":[' + ($Allow -join ",") + '],"deny":[' + $Deny + ']}}' }

Test-Case "missing prompt emits sentinel" {
    $r = Invoke-Wrapper @()
    Assert-True ($r.Code -ne 0 -and $r.Out -match '\[CLAUDE_WRAPPER_ERROR\]') $r.Out
}

Test-Case "unsafe model emits sentinel" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-Model", "bad`nname")
    Assert-True ($r.Code -ne 0 -and $r.Out -match '\[CLAUDE_WRAPPER_ERROR\]') $r.Out
}

Test-Case "missing context file emits sentinel" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-ContextFile", "Z:\missing.txt")
    Assert-True ($r.Code -ne 0 -and $r.Out -match 'Context file not found') $r.Out
}

Test-Case "CLI model overrides environment model" {
    $r = Invoke-Wrapper @("-ShowModel", "-Model", "cli-model") @{ CLAUDE_WRAPPER_MODEL = "env-model" }
    Assert-True ($r.Code -eq 0 -and $r.Out -match "model=cli-model \(source: cli\)") $r.Out
}

Test-Case "bundled skill wrapper uses repo-level shared config" {
    $skillWrapperDir = Join-Path $TempRoot ".agents\skills\probe\scripts"
    New-Item -ItemType Directory -Path $skillWrapperDir -Force | Out-Null
    Copy-Item -LiteralPath $Wrapper -Destination $skillWrapperDir -Force
    $skillWrapper = Join-Path $skillWrapperDir "claude-wrapper.ps1"
    $r = Invoke-Wrapper @("-SetModel", "shared-model") -Script $skillWrapper
    Assert-True ($r.Code -eq 0) $r.Out
    $sharedConfig = Join-Path $TempRoot "scripts\claude-wrapper.conf"
    Assert-True (Test-Path -LiteralPath $sharedConfig -PathType Leaf) "shared config missing: $sharedConfig"
    $r = Invoke-Wrapper @("-ShowModel") -Script $skillWrapper
    Assert-True ($r.Code -eq 0 -and $r.Out -match "model=shared-model \(source: config\)") $r.Out
}

Test-Case "user-installed skill wrapper uses bundle config" {
    $homeDir = Join-Path $TempRoot "home"
    $skillWrapperDir = Join-Path $homeDir ".agents\skills\probe\scripts"
    New-Item -ItemType Directory -Path $skillWrapperDir -Force | Out-Null
    Copy-Item -LiteralPath $Wrapper -Destination $skillWrapperDir -Force
    $skillWrapper = Join-Path $skillWrapperDir "claude-wrapper.ps1"
    $r = Invoke-Wrapper @("-SetModel", "user-shared-model") @{ USERPROFILE = $homeDir } -Script $skillWrapper
    Assert-True ($r.Code -eq 0) $r.Out
    $sharedConfig = Join-Path $homeDir ".agents\add_claudecode\claude-wrapper.conf"
    Assert-True (Test-Path -LiteralPath $sharedConfig -PathType Leaf) "bundle config missing: $sharedConfig"
    $r = Invoke-Wrapper @("-ShowModel") @{ USERPROFILE = $homeDir } -Script $skillWrapper
    Assert-True ($r.Code -eq 0 -and $r.Out -match "model=user-shared-model \(source: config\)") $r.Out
}

Test-Case "CLAUDE_WRAPPER_CONFIG overrides the config path" {
    $conf = Join-Path $TempRoot "override.conf"
    [IO.File]::WriteAllText($conf, "model=cfg-model`n", $Utf8)
    $r = Invoke-Wrapper @("-ShowModel") @{ CLAUDE_WRAPPER_CONFIG = $conf }
    Assert-True ($r.Code -eq 0 -and $r.Out -match "model=cfg-model \(source: config\)" -and $r.Out.Contains("config_file=$conf")) $r.Out
    $conf2 = Join-Path $TempRoot "override2.conf"
    $r = Invoke-Wrapper @("-SetModel", "other-model") @{ CLAUDE_WRAPPER_CONFIG = $conf2 }
    Assert-True ($r.Code -eq 0 -and (Get-Content -LiteralPath $conf2 -Raw) -match "model=other-model") $r.Out
}

Test-Case "success preserves stdin argv and cwd" {
    $r = Invoke-Wrapper @("-Prompt", "request text", "-Context", "context text", "-WorkDir", $WorkDir, "-Model", "claude-test") @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "fake response") "code=$($r.Code) out=$($r.Out)"
    $stdin = Get-Content -LiteralPath $env:FAKE_STDIN -Raw -Encoding UTF8
    Assert-True ($stdin -eq "## Context`n`ncontext text`n`n---`n`n## Request`n`nrequest text") "stdin mismatch"
    $arguments = Get-Args
    Assert-True ($arguments -contains "--tools" -and $arguments -contains "claude-test") "argv mismatch: $arguments"
    Assert-True ((Get-Content -LiteralPath $env:FAKE_CWD -Raw -Encoding UTF8) -eq $WorkDir) "cwd mismatch"
    Assert-True ($r.Err -match "CLAUDE: session_id=fake-session" -and $r.Err -match "CLAUDE: cost_usd=0.001 turns=1 terminal_reason=completed") $r.Err
}

Test-Case "default mode argv flags and settings" {
    $r = Invoke-Wrapper @("-Prompt", "hello", "-WorkDir", $WorkDir) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0) $r.Out
    $a = Get-Args
    foreach ($flag in @("-p", "--verbose", "--safe-mode", "--restricted", "--no-session-persistence")) {
        Assert-True ($a -contains $flag) "missing $flag in $a"
    }
    Assert-True ((Get-ArgAfter "--output-format") -eq "stream-json") "output-format"
    Assert-True ((Get-ArgAfter "--permission-prompts") -eq "none") "permission-prompts"
    Assert-True ((Get-ArgAfter "--max-budget-usd") -eq "0.25") "budget"
    Assert-True ($a -contains "--tools") "tools flag"
    Assert-True ($a -notcontains "--permission-mode" -and $a -notcontains "--add-dir") "unexpected flags: $a"
    Assert-True ((Get-SettingsText) -eq (Get-AllowedSettings @())) (Get-SettingsText)
    $settingsPath = Get-ArgAfter "--settings"
    Assert-True ($settingsPath -and -not $settingsPath.StartsWith($WorkDir) -and -not (Test-Path -LiteralPath $settingsPath)) "settings file location/cleanup: $settingsPath"
    Assert-True ($r.Err.Contains("CLAUDE: mode=default workdir=$WorkDir tools= allow_commands=0 allow_all=0 secret_deny=1")) $r.Err
}

Test-Case "-NoSecretDeny empties deny" {
    $r = Invoke-Wrapper @("-Prompt", "hello", "-WorkDir", $WorkDir, "-NoSecretDeny") @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and (Get-SettingsText) -eq (Get-AllowedSettings @() "") -and $r.Err -match "secret_deny=0") (Get-SettingsText)
}

Test-Case "accept-edits argv" {
    $r = Invoke-Wrapper @("-Prompt", "hello", "-AgentMode", "accept-edits", "-WorkDir", $WorkDir) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and (Get-ArgAfter "--tools") -eq "Read,Edit,Write,Glob,Grep" -and (Get-ArgAfter "--permission-mode") -eq "acceptEdits") "$($r.Out) $(Get-Args)"
    Assert-True ($r.Err -match "CLAUDE: mode=accept-edits .* tools=Read,Edit,Write,Glob,Grep allow_commands=0") $r.Err
}

$png = Join-Path $TempRoot "first image.bin"
$pdf = Join-Path $TempRoot "second document.dat"
[IO.File]::WriteAllBytes($png, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
[IO.File]::WriteAllBytes($pdf, [Text.Encoding]::ASCII.GetBytes("%PDF-1.4`n"))

Test-Case "ordered media are staged by magic bytes and cleaned" {
    $list = Join-Path $TempRoot "attachments.txt"
    [IO.File]::WriteAllLines($list, [string[]]@($png, $pdf), $Utf8)
    $r = Invoke-Wrapper @("-Prompt", "inspect", "-AttachmentList", $list) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0) $r.Out
    $stdin = Get-Content -LiteralPath $env:FAKE_STDIN -Raw -Encoding UTF8
    Assert-True ($stdin -match '1\..*mime=image/png.*support=probe-verified') $stdin
    Assert-True ($stdin -match '2\..*mime=application/pdf.*support=experimental') $stdin
    $arguments = Get-Args
    $addDir = Get-ArgAfter "--add-dir"
    Assert-True ($arguments -contains "Read" -and $addDir) "media argv mismatch: $arguments"
    Assert-True (-not (Test-Path -LiteralPath $addDir)) "media staging directory leaked"
}

Test-Case "media rejects explicit workdir in default mode" {
    $r = Invoke-Wrapper @("-Prompt", "inspect", "-WorkDir", $WorkDir, "-Attachment", $png)
    Assert-True ($r.Code -ne 0 -and $r.Out -match "cannot be combined") $r.Out
}

Test-Case "accept-edits allows attachments" {
    $r = Invoke-Wrapper @("-Prompt", "inspect", "-AgentMode", "accept-edits", "-WorkDir", $WorkDir, "-Attachment", $png) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and (Get-ArgAfter "--add-dir") -and (Get-ArgAfter "--tools") -eq "Read,Edit,Write,Glob,Grep") "$($r.Out) $(Get-Args)"
}

Test-Case "unsupported media is rejected and staging is cleaned" {
    $mediaTemp = Join-Path $TempRoot "media-temp"
    New-Item -ItemType Directory -Path $mediaTemp | Out-Null
    $bad = Join-Path $TempRoot "audio.wav"
    [IO.File]::WriteAllBytes($bad, [Text.Encoding]::ASCII.GetBytes("RIFFxxxxWAVE"))
    $r = Invoke-Wrapper @("-Prompt", "inspect", "-Attachment", $bad) @{ TEMP = $mediaTemp }
    Assert-True ($r.Code -ne 0 -and $r.Out -match "Unsupported media format for Claude Code Read") $r.Out
    Assert-True (-not (Get-ChildItem -LiteralPath $mediaTemp -Force)) "temporary media directory leaked"
}

Test-Case "child failure without result exits 3 and keeps stderr" {
    $r = Invoke-Wrapper @("-Prompt", "x") @{ FAKE_MODE = "fail" }
    Assert-True ($r.Code -eq 3 -and $r.Out -match "fake failure") "code=$($r.Code) $($r.Out)"
}

Test-Case "empty output is rejected" {
    $r = Invoke-Wrapper @("-Prompt", "x") @{ FAKE_MODE = "empty" }
    Assert-True ($r.Code -eq 1 -and $r.Out -match "empty output") $r.Out
}

Test-Case "silent hang times out with exit code 2" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-Timeout", "1") @{ FAKE_MODE = "sleep" }
    Assert-True ($r.Code -eq 2 -and $r.Out -match "timed out") "code=$($r.Code) $($r.Out)"
}

Test-Case "PowerShell source is UTF-8 BOM and otherwise ASCII" {
    $bytes = [IO.File]::ReadAllBytes($Wrapper)
    Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "UTF-8 BOM is missing"
    for ($i = 3; $i -lt $bytes.Length; $i++) { if ($bytes[$i] -gt 127) { throw "non-ASCII byte at offset $i" } }
}

Test-Case "PromptFile reads UTF-8 content and forwards to stdin" {
    $promptFile = Join-Path $TempRoot "prompt.txt"
    [IO.File]::WriteAllText($promptFile, $JaPrompt, $Utf8)
    $r = Invoke-Wrapper @("-PromptFile", $promptFile, "-WorkDir", $WorkDir) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0) $r.Out
    $stdin = Get-Content -LiteralPath $env:FAKE_STDIN -Raw -Encoding UTF8
    Assert-True ($stdin -eq $JaPrompt) "stdin mismatch: [$stdin]"
}

Test-Case "Prompt and PromptFile are mutually exclusive" {
    $promptFile = Join-Path $TempRoot "prompt2.txt"
    [IO.File]::WriteAllText($promptFile, "x", $Utf8)
    $r = Invoke-Wrapper @("-Prompt", "y", "-PromptFile", $promptFile)
    Assert-True ($r.Code -ne 0 -and $r.Out -match "mutually exclusive") $r.Out
}

Test-Case "Missing PromptFile is rejected" {
    $r = Invoke-Wrapper @("-PromptFile", (Join-Path $TempRoot "missing.txt"))
    Assert-True ($r.Code -ne 0 -and $r.Out -match "Prompt file not found") $r.Out
}

# --- agent mode validation ---
Test-Case "bad agent mode rejected" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-AgentMode", "bogus")
    Assert-True ($r.Code -eq 1 -and $r.Out -match "-AgentMode must be") $r.Out
}
Test-Case "accept-edits requires workdir" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-AgentMode", "accept-edits")
    Assert-True ($r.Code -eq 1 -and $r.Out -match "requires -WorkDir" -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) $r.Out
}

# --- stream-json handling ---
Test-Case "multiple text blocks stream in order; tool_use summary on stderr" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "text-multi" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "first block`nsecond block`nthird block") "code=$($r.Code) out=[$($r.Out)]"
    Assert-True ($r.Err.Contains('CLAUDE: tool=Read {"file_path":"a.txt"}')) $r.Err
}
Test-Case "denied actions follow the body, exit 0" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "denied-text" }
    $expected = "I could not write it`n" + '[CLAUDE_DENIED_ACTIONS] tool=Write input={"file_path":"x.txt","content":"hi"}' + "`n" + '[CLAUDE_DENIED_ACTIONS] tool=Bash input={"command":"python t.py"}'
    Assert-True ($r.Code -eq 0 -and $r.Out -eq $expected) "code=$($r.Code) out=[$($r.Out)]"
}
Test-Case "empty body with denials fails with exit 1" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "denied-empty" }
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("[CLAUDE_DENIED_ACTIONS] tool=Write") -and $r.Out.Contains("no response because tool permissions were denied in headless mode.")) $r.Out
}
Test-Case "budget exhaustion exits 3 with subtype and terminal_reason" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir, "-MaxBudgetUsd", "0.05") @{ FAKE_MODE = "budget" }
    Assert-True ($r.Code -eq 3 -and $r.Out.Contains("[CLAUDE_WRAPPER_ERROR]") -and $r.Out.Contains("--max-budget-usd 0.05") -and $r.Out.Contains("error_max_budget_usd") -and $r.Out.Contains("budget_exhausted")) "code=$($r.Code) $($r.Out)"
}
Test-Case "timeout exits 2 after the partial text" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir, "-Timeout", "2") @{ FAKE_MODE = "hang" }
    Assert-True ($r.Code -eq 2 -and $r.Out -eq "partial answer`n[CLAUDE_WRAPPER_ERROR] Claude Code CLI timed out after 2s") "code=$($r.Code) out=[$($r.Out)]"
}
Test-Case "non-JSON line is a stderr diagnostic" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "garbage" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "after garbage" -and $r.Err.Contains("non-JSON output: this is not json {")) "code=$($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
}
Test-Case "non-ASCII text is UTF-8" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "unicode" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq $JaAnswer) "code=$($r.Code) out=[$($r.Out)]"
}
Test-Case "result field is used when there is no text block" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "result-only" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "from result field") $r.Out
}

# --- opt-in ---
function Invoke-OptIn {
    param([string[]]$Extra, [string]$Key = "1", [hashtable]$Env = @{})
    $e = @{ FAKE_MODE = "success" } + $Env
    if ($null -ne $Key) { $e["CLAUDE_ALLOW_DANGEROUS"] = $Key }
    return (Invoke-Wrapper (@("-Prompt", "x", "-AgentMode", "accept-edits", "-WorkDir", $WorkDir) + $Extra) $e)
}

Test-Case "allow-command adds Bash, exact allow entry, and removes the key from the child env" {
    $r = Invoke-OptIn @("-AllowCommand", "python t.py")
    Assert-True ($r.Code -eq 0 -and (Get-ArgAfter "--tools") -eq "Read,Edit,Write,Glob,Grep,Bash") "$($r.Out) $(Get-Args)"
    Assert-True ((Get-SettingsText) -eq (Get-AllowedSettings @('"Bash(python t.py)"'))) (Get-SettingsText)
    Assert-True ($r.Err -match "allow_commands=1 allow_all=0") $r.Err
    Assert-True ((Get-Content -LiteralPath $env:FAKE_ENV -Raw).Trim() -eq "CLAUDE_ALLOW_DANGEROUS=absent") "key leaked to child"
}
Test-Case "allow-command is JSON-escaped (quote, backslash, non-ASCII)" {
    $r = Invoke-OptIn @("-AllowCommand", ('echo "hi" \ x ' + $JaTest))
    $expected = '"Bash(echo \"hi\" \\ x ' + $JaTest + ')"'
    Assert-True ($r.Code -eq 0 -and (Get-SettingsText) -eq (Get-AllowedSettings @($expected))) (Get-SettingsText)
}
Test-Case "allow-all-commands allows Bash" {
    $r = Invoke-OptIn @("-AllowAllCommands")
    Assert-True ($r.Code -eq 0 -and (Get-SettingsText) -eq (Get-AllowedSettings @('"Bash"')) -and (Get-ArgAfter "--tools").EndsWith(",Bash") -and $r.Err -match "allow_all=1") (Get-SettingsText)
}
Test-Case "allow-command-file: BOM, CRLF, blank lines; combined with allow-command and no-secret-deny" {
    $f = Join-Path $TempRoot "allow.txt"
    $bytes = [byte[]](0xEF,0xBB,0xBF) + $Utf8.GetBytes("echo one`r`n`r`n   `t`r`npython two.py`r`n")
    [IO.File]::WriteAllBytes($f, $bytes)
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 0 -and (Get-SettingsText) -eq (Get-AllowedSettings @('"Bash(echo one)"', '"Bash(python two.py)"'))) "$($r.Out) $(Get-SettingsText)"
    $r = Invoke-OptIn @("-AllowCommand", "a", "-AllowCommandFile", $f, "-NoSecretDeny")
    Assert-True ($r.Code -eq 0 -and (Get-SettingsText) -eq (Get-AllowedSettings @('"Bash(a)"', '"Bash(echo one)"', '"Bash(python two.py)"') "")) (Get-SettingsText)
}
Test-Case "key is stripped from child env even without opt-in" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir) @{ FAKE_MODE = "success"; CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 0 -and (Get-Content -LiteralPath $env:FAKE_ENV -Raw).Trim() -eq "CLAUDE_ALLOW_DANGEROUS=absent") $r.Out
}
Test-Case "validate-only accepts valid input and creates nothing" {
    $tempDir = Join-Path $TempRoot "vtmp"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $r = Invoke-Wrapper @("-ValidateExecOptInOnly", "-AllowCommand", "echo hi") @{ CLAUDE_ALLOW_DANGEROUS = "1"; TEMP = $tempDir; TMP = $tempDir }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "" -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) "code=$($r.Code) $($r.Out)"
    Assert-True (-not (Get-ChildItem -LiteralPath $tempDir -Force)) "validate-only left files behind"
    $r = Invoke-Wrapper @("-ValidateExecOptInOnly", "-AllowAllCommands", "-AgentMode", "default") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 0) "validate-only should ignore mode: $($r.Out)"
}
Test-Case "validate-only requires an opt-in option and rejects bad commands" {
    $r = Invoke-Wrapper @("-ValidateExecOptInOnly") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 1 -and $r.Out -match "CLAUDE_WRAPPER_ERROR") $r.Out
    $r = Invoke-Wrapper @("-ValidateExecOptInOnly", "-AllowCommand", "a*") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 1 -and $r.Out -match "wildcards") $r.Out
}

$Rejections = @(
    ,@("empty command", "is empty", "")
    ,@("leading space", "leading or trailing whitespace", " x")
    ,@("trailing space", "leading or trailing whitespace", "x ")
    ,@("leading NBSP", "leading or trailing whitespace", ([string][char]0xA0 + "x"))
    ,@("trailing ideographic space", "leading or trailing whitespace", ("x" + [char]0x3000))
    ,@("tab inside", "control character", "a`tb")
    ,@("C1 control", "control character", ("a" + [char]0x85 + "b"))
    ,@("zero width space", "invisible", ("a" + [char]0x200B + "b"))
    ,@("bidi override", "invisible", ("a" + [char]0x202E + "b"))
    ,@("BOM char inside", "invisible", ("a" + [char]0xFEFF + "b"))
    ,@("asterisk", "contains '*'", "echo *")
    ,@("open paren", "'(' or ')'", "echo (x")
    ,@("close paren", "'(' or ')'", "echo x)")
    ,@("regex prefix", "'regex:'", "regex:x")
    ,@("REGEX prefix", "'regex:'", "ReGeX:x")
    ,@("over 1000 bytes", "1000 bytes", ("a" * 1001))
)
foreach ($case in $Rejections) {
    Test-Case "opt-in rejects: $($case[0])" {
        $r = Invoke-OptIn @("-AllowCommand", $case[2])
        Assert-True ($r.Code -eq 1 -and $r.Out.Contains($case[1]) -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) "code=$($r.Code) $($r.Out)"
    }
}
Test-Case "opt-in accepts exactly 1000 bytes and 10 commands" {
    $r = Invoke-OptIn @("-AllowCommand", ("a" * 1000))
    Assert-True ($r.Code -eq 0) $r.Out
    $f = Join-Path $TempRoot "ten.txt"
    [IO.File]::WriteAllLines($f, [string[]](1..10 | ForEach-Object { "cmd $_" }), $Utf8)
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 0) $r.Out
}
Test-Case "opt-in rejects 11 commands, bad file lines, NUL, missing file" {
    $f = Join-Path $TempRoot "eleven.txt"
    [IO.File]::WriteAllLines($f, [string[]](1..11 | ForEach-Object { "cmd $_" }), $Utf8)
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("At most 10") -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) $r.Out
    $f = Join-Path $TempRoot "badline.txt"
    [IO.File]::WriteAllLines($f, [string[]]@("ok", "bad*"), $Utf8)
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("line 2")) $r.Out
    $f = Join-Path $TempRoot "nulbyte.txt"
    [IO.File]::WriteAllBytes($f, [byte[]](0x61, 0, 0x62, 0x0A))
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("NUL byte")) $r.Out
    $f = Join-Path $TempRoot "invalid.txt"
    [IO.File]::WriteAllBytes($f, [byte[]](0x61, 0xFF, 0x62, 0x0A))
    $r = Invoke-OptIn @("-AllowCommandFile", $f)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("not valid UTF-8")) $r.Out
    $r = Invoke-OptIn @("-AllowCommandFile", (Join-Path $TempRoot "none.txt"))
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("Allow command file not found")) $r.Out
}
Test-Case "opt-in rejected in default mode, with show/set-model" {
    $r = Invoke-Wrapper @("-Prompt", "x", "-WorkDir", $WorkDir, "-AllowCommand", "echo hi") @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("only with -AgentMode accept-edits") -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) $r.Out
    $r = Invoke-Wrapper @("-ShowModel", "-AllowCommand", "echo hi", "-AgentMode", "accept-edits", "-WorkDir", $WorkDir) @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("cannot be combined")) $r.Out
    $r = Invoke-Wrapper @("-SetModel", "m", "-AllowAllCommands", "-AgentMode", "accept-edits", "-WorkDir", $WorkDir) @{ CLAUDE_ALLOW_DANGEROUS = "1" }
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("cannot be combined")) $r.Out
}
Test-Case "opt-in rejected without the exact key" {
    foreach ($key in @("0", "true", "", $null)) {
        $r = Invoke-OptIn @("-AllowAllCommands") -Key $key
        Assert-True ($r.Code -eq 1 -and $r.Out.Contains("CLAUDE_ALLOW_DANGEROUS=1") -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) "key='$key' code=$($r.Code) $($r.Out)"
    }
}

# --- read-repo ---
$Repo = Join-Path $TempRoot "repo"
New-Item -ItemType Directory -Path (Join-Path $Repo "sub") -Force | Out-Null
& git -C $Repo init -q 2>$null
& git -C $Repo config user.email t@example.com
& git -C $Repo config user.name t
& git -C $Repo config core.autocrlf false
[IO.File]::WriteAllText((Join-Path $Repo "a.txt"), "hello`n", $Utf8)
[IO.File]::WriteAllText((Join-Path $Repo "sub\b.txt"), "x`n", $Utf8)
& git -C $Repo add -A
& git -C $Repo commit -q -m init

Test-Case "read-repo clean run exits 0 with read-only tools" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and $r.Out -eq "fake response" -and (Get-ArgAfter "--tools") -eq "Read,Glob,Grep" -and (Get-Args) -notcontains "--permission-mode") "code=$($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    Assert-True ($r.Err.Contains("CLAUDE: mode=read-repo")) $r.Err
    Assert-True ((Get-Content -LiteralPath $env:FAKE_CWD -Raw).Trim() -ieq $Repo) "cwd: $(Get-Content -LiteralPath $env:FAKE_CWD -Raw)"
}
Test-Case "read-repo allows attachments" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo, "-Attachment", $png) @{ FAKE_MODE = "success" }
    Assert-True ($r.Code -eq 0 -and (Get-ArgAfter "--add-dir") -and (Get-ArgAfter "--tools") -eq "Read,Glob,Grep") "$($r.Out) $(Get-Args)"
}
Test-Case "read-repo detects a change: body, CHANGED line, exit 5" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo) @{ FAKE_MODE = "mutate-repo" }
    Remove-Item -LiteralPath (Join-Path $Repo "mutated.txt") -Force -ErrorAction SilentlyContinue
    Assert-True ($r.Code -eq 5 -and $r.Out.StartsWith("fake response`n[CLAUDE_REPO_CHANGED]")) "code=$($r.Code) out=[$($r.Out)]"
}
Test-Case "read-repo failure without change keeps its own exit code" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo) @{ FAKE_MODE = "budget" }
    Assert-True ($r.Code -eq 3 -and -not $r.Out.Contains("CLAUDE_REPO_CHANGED")) "code=$($r.Code) $($r.Out)"
}
Test-Case "read-repo requires the toplevel and a repository" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", (Join-Path $Repo "sub"))
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("top level") -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) $r.Out
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $WorkDir)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("[CLAUDE_WRAPPER_ERROR]") -and -not (Test-Path -LiteralPath $env:FAKE_ARGS)) $r.Out
}
Test-Case "read-repo excludes -WorkDir and accept-edits" {
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo, "-WorkDir", $WorkDir)
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("cannot be combined")) $r.Out
    $r = Invoke-Wrapper @("-Prompt", "look", "-ReadRepo", $Repo, "-AgentMode", "accept-edits")
    Assert-True ($r.Code -eq 1 -and $r.Out.Contains("cannot be combined")) $r.Out
}

Write-Host "Passed: $passed; Failed: $failed"
Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -gt 0) { exit 1 }
