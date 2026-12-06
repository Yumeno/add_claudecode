[CmdletBinding()]
param(
    [switch]$Check
)
# Sync canonical scripts\ files into each skill's bundled scripts\ directory.
#   default : copy (byte-identical)
#   -Check  : change nothing; exit 1 if anything is missing/differs/unexpected
$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$SourceDir = Join-Path $RepoRoot "scripts"
$SkillsDir = Join-Path $RepoRoot ".agents\skills"

$Wrapper = @("claude-wrapper.sh", "claude-wrapper.ps1")
$Implement = @("claude-implement.sh", "claude-implement.ps1", "claude-verify.sh", "claude-verify.ps1", "claude-wrapper.sh", "claude-wrapper.ps1", "claude-implement-safety.txt")
$Skills = @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models", "claude-implement")

function Get-BundleFiles([string]$Skill) {
    if ($Skill -eq "claude-implement") { return $Implement }
    return $Wrapper
}

function Test-SameBytes([string]$Left, [string]$Right) {
    $a = [IO.File]::ReadAllBytes($Left)
    $b = [IO.File]::ReadAllBytes($Right)
    if ($a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}

function Write-Problem([string]$Text) { [Console]::Error.WriteLine($Text) }

# A missing canonical source is an error in both modes.
$errors = $false
foreach ($name in $Implement) {
    if (-not (Test-Path -LiteralPath (Join-Path $SourceDir $name) -PathType Leaf)) {
        Write-Problem "missing canonical source: scripts/$name"
        $errors = $true
    }
}
if ($errors) { exit 1 }

$problems = $false
foreach ($skill in $Skills) {
    $skillDir = Join-Path $SkillsDir $skill
    $targetDir = Join-Path $skillDir "scripts"
    $expected = Get-BundleFiles $skill
    if (-not $Check) {
        if (-not (Test-Path -LiteralPath $skillDir -PathType Container)) {
            Write-Problem "missing skill directory: .agents/skills/$skill"
            $problems = $true
            continue
        }
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        foreach ($name in $expected) {
            Copy-Item -LiteralPath (Join-Path $SourceDir $name) -Destination (Join-Path $targetDir $name) -Force
        }
    } else {
        foreach ($name in $expected) {
            $dst = Join-Path $targetDir $name
            if (-not (Test-Path -LiteralPath $dst -PathType Leaf)) {
                Write-Problem "missing: .agents/skills/$skill/scripts/$name"
                $problems = $true
            } elseif (-not (Test-SameBytes (Join-Path $SourceDir $name) $dst)) {
                Write-Problem "differs: .agents/skills/$skill/scripts/$name"
                $problems = $true
            }
        }
    }
    # Unexpected extra files (collect-context.* is skill-local and allowed).
    if (Test-Path -LiteralPath $targetDir -PathType Container) {
        foreach ($existing in Get-ChildItem -LiteralPath $targetDir -Force) {
            if ($expected -contains $existing.Name) { continue }
            if ($existing.Name -like "collect-context.*") { continue }
            Write-Problem "unexpected: .agents/skills/$skill/scripts/$($existing.Name)"
            $problems = $true
        }
    }
}

if ($problems) { exit 1 }
if ($Check) { Write-Output "skill bundled scripts are in sync" } else { Write-Output "skill bundled scripts synced" }
exit 0
