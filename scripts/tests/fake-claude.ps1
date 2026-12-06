# Fake `claude` CLI for wrapper/implement tests (ASCII only; JSON uses \u escapes for non-ASCII).
#   FAKE_ARGS      file receiving argv (one per line)          FAKE_STDIN  file receiving stdin
#   FAKE_CWD       file receiving the working directory        FAKE_ENV    file receiving "CLAUDE_ALLOW_DANGEROUS=present|absent"
#   FAKE_SETTINGS  file receiving a copy of the --settings file as it was at call time
#   FAKE_MODE      success (default) | text-multi | denied-text | denied-empty | budget | hang | garbage
#                  | unicode | result-only | mutate-repo | empty | fail | sleep | edit-env-example
#                  | edit-env-example-and-sample
#   FAKE_WRITE_FILES / FAKE_APPEND_FILES  '|'-separated paths written / appended to in any mode (implement tests)
# With `--output-format text` the fake prints plain text instead of stream-json.
$args | Set-Content -LiteralPath $env:FAKE_ARGS -Encoding UTF8
$stdinStream = [Console]::OpenStandardInput()
$buffer = New-Object byte[] 1048576
$total = New-Object Collections.Generic.List[byte]
while (($read = $stdinStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
    for ($i = 0; $i -lt $read; $i++) { [void]$total.Add($buffer[$i]) }
}
[IO.File]::WriteAllBytes($env:FAKE_STDIN, $total.ToArray())
(Get-Location).Path | Set-Content -LiteralPath $env:FAKE_CWD -NoNewline -Encoding UTF8
if ($env:FAKE_ENV) {
    $state = if ($null -ne [Environment]::GetEnvironmentVariable("CLAUDE_ALLOW_DANGEROUS")) { "present" } else { "absent" }
    Set-Content -LiteralPath $env:FAKE_ENV -Value "CLAUDE_ALLOW_DANGEROUS=$state" -Encoding ASCII
}
$settingsFile = ""
$outputFormat = "stream-json"
for ($i = 0; $i -lt $args.Count - 1; $i++) {
    if ($args[$i] -eq "--settings") { $settingsFile = [string]$args[$i + 1] }
    if ($args[$i] -eq "--output-format") { $outputFormat = [string]$args[$i + 1] }
}
if ($env:FAKE_SETTINGS -and $settingsFile -and (Test-Path -LiteralPath $settingsFile)) {
    Copy-Item -LiteralPath $settingsFile -Destination $env:FAKE_SETTINGS -Force
}

# Generic side effects for implement tests (any mode, run before the scenario): FAKE_WRITE_FILES / FAKE_APPEND_FILES
# are '|'-separated paths (relative to the working directory, or absolute) that are replaced / get a comment line.
$fakeUtf8 = New-Object Text.UTF8Encoding($false)
if ($env:FAKE_MARK_FILE) { [IO.File]::AppendAllText($env:FAKE_MARK_FILE, "CLAUDE-RAN`n", $fakeUtf8) }   # lets a git shim log show what ran after the fake
if ($env:FAKE_WRITE_FILES) {
    foreach ($f in $env:FAKE_WRITE_FILES.Split('|')) {
        $full = [IO.Path]::GetFullPath([IO.Path]::Combine((Get-Location).Path, $f))
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
        [IO.File]::WriteAllText($full, "changed", $fakeUtf8)
    }
}
if ($env:FAKE_DIR_PATHS) {   # '|'-separated paths replaced by an (empty) directory
    foreach ($f in $env:FAKE_DIR_PATHS.Split('|')) {
        $full = [IO.Path]::GetFullPath([IO.Path]::Combine((Get-Location).Path, $f))
        if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
        [IO.Directory]::CreateDirectory($full) | Out-Null
    }
}
if ($env:FAKE_APPEND_FILES) {
    foreach ($f in $env:FAKE_APPEND_FILES.Split('|')) {
        $full = [IO.Path]::GetFullPath([IO.Path]::Combine((Get-Location).Path, $f))
        [IO.File]::AppendAllText($full, "`n# touched by fake`n", $fakeUtf8)
    }
}

function Out-Line { param([string]$Text) [Console]::Out.WriteLine($Text) }
$init = '{"type":"system","subtype":"init","session_id":"fake-session"}'
function Out-Text { param([string]$Text) Out-Line ('{"type":"assistant","message":{"content":[{"type":"text","text":"' + $Text + '"}]}}') }
function Out-Result {
    param([string]$Subtype, [string]$IsError, [string]$Text, [string]$Reason, [string]$Denials)
    Out-Line ('{"type":"result","subtype":"' + $Subtype + '","is_error":' + $IsError + ',"result":"' + $Text + '","permission_denials":' + $Denials + ',"terminal_reason":"' + $Reason + '","session_id":"fake-session","total_cost_usd":0.001,"num_turns":1}')
}
function Set-FakeFile { param([string]$Name) Set-Content -LiteralPath (Join-Path (Get-Location) $Name) -Value "changed" -NoNewline -Encoding ASCII }

# JSON \uXXXX escapes built from a backslash so this file stays ASCII.
$JA = (@(0x30c6, 0x30b9, 0x30c8, 0x56de, 0x7b54) | ForEach-Object { [string][char]92 + 'u' + ('{0:x4}' -f $_) }) -join ''
$mode = if ($env:FAKE_MODE) { $env:FAKE_MODE } else { "success" }
switch ($mode) {
    "empty" { exit 0 }
    "fail" { [Console]::Error.WriteLine("fake failure"); exit 7 }
    "sleep" { Start-Sleep -Seconds 5; exit 0 }
}
if ($outputFormat -eq "text") {
    if ($mode -eq "mutate-repo") { Set-FakeFile "mutated.txt" }
    if ($mode -like "edit-env-example*") { Set-FakeFile ".env.example" }
    Out-Line "fake response"
    exit 0
}

switch ($mode) {
    "success" { Out-Line $init; Out-Text "fake response"; Out-Result "success" "false" "fake response" "completed" "[]" }
    "text-multi" {
        Out-Line $init
        Out-Text "first block"
        Out-Line '{"type":"assistant","message":{"content":[{"type":"text","text":"second block"},{"type":"tool_use","name":"Read","input":{"file_path":"a.txt"}}]}}'
        Out-Line '{"type":"user","message":{"content":[]}}'
        Out-Line '{"type":"rate_limit_event"}'
        Out-Text "third block"
        Out-Result "success" "false" "third block" "completed" "[]"
    }
    "denied-text" {
        Out-Line $init; Out-Text "I could not write it"
        Out-Result "success" "false" "I could not write it" "completed" '[{"tool_name":"Write","tool_input":{"file_path":"x.txt","content":"hi"}},{"tool_name":"Bash","tool_input":{"command":"python t.py"}}]'
    }
    "denied-empty" {
        Out-Line $init
        Out-Result "success" "false" "" "completed" '[{"tool_name":"Write","tool_input":{"file_path":"x.txt"}}]'
    }
    "budget" { Out-Line $init; Out-Result "error_max_budget_usd" "true" "" "budget_exhausted" "[]"; exit 1 }
    "hang" {
        Out-Line $init
        Out-Text "partial answer"
        [Console]::Out.Flush()
        Start-Sleep -Seconds 20
        exit 0
    }
    "garbage" {
        Out-Line $init; Out-Line "this is not json {"; Out-Text "after garbage"
        Out-Result "success" "false" "after garbage" "completed" "[]"
    }
    "unicode" {
        Out-Line $init; Out-Text $JA
        Out-Result "success" "false" $JA "completed" "[]"
    }
    "result-only" { Out-Line $init; Out-Result "success" "false" "from result field" "completed" "[]" }
    "mutate-repo" {
        Set-FakeFile "mutated.txt"
        Out-Line $init; Out-Text "fake response"; Out-Result "success" "false" "fake response" "completed" "[]"
    }
    "edit-env-example" {
        Set-FakeFile ".env.example"
        Out-Line $init; Out-Text "fake response"; Out-Result "success" "false" "fake response" "completed" "[]"
    }
    "edit-env-example-and-sample" {
        Set-FakeFile ".env.example"; Set-FakeFile ".env.sample"
        Out-Line $init; Out-Text "fake response"; Out-Result "success" "false" "fake response" "completed" "[]"
    }
    default { [Console]::Error.WriteLine("unknown FAKE_MODE $mode"); exit 9 }
}
exit 0
