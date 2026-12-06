[CmdletBinding()]
param(
    [string]$DestinationRoot = (Join-Path $env:USERPROFILE ".gemini\antigravity-cli")
)
$ErrorActionPreference = "Stop"
$Source = Join-Path (Split-Path $PSScriptRoot -Parent) ".agents\skills"
$Names = @("ask-claude", "ask-claude-with-context", "set-claude-model", "list-claude-models", "claude-implement")
# Japanese message kept as base64(UTF-8) so this file stays ASCII-only.
$MessageB64 = "QW50aWdyYXZpdHkgQ0xJ55SoU2tpbGzjgpLjgqTjg7Pjgrnjg4jjg7zjg6vjgZfjgb7jgZfjgZ86IA=="

# Validate every source skill before touching anything.
foreach ($name in $Names) {
    $skill = Join-Path $Source $name
    if (-not (Test-Path -LiteralPath $skill -PathType Container) -or -not (Test-Path -LiteralPath (Join-Path $skill "SKILL.md") -PathType Leaf)) {
        throw "Missing source skill: $name"
    }
}
New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
$Stage = Join-Path $DestinationRoot (".add-claudecode-stage-" + [guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path (Join-Path $Stage "skills") -Force | Out-Null
    $SkillsRoot = Join-Path $DestinationRoot "skills"
    New-Item -ItemType Directory -Path $SkillsRoot -Force | Out-Null
    foreach ($name in $Names) {
        Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $Stage "skills\$name") -Recurse -Force
    }
    foreach ($name in $Names) {
        $final = Join-Path $SkillsRoot $name
        $new = "$final.new"
        $old = "$final.old"
        Remove-Item -LiteralPath $new -Recurse -Force -ErrorAction SilentlyContinue
        try { Move-Item -LiteralPath (Join-Path $Stage "skills\$name") -Destination $new -ErrorAction Stop }
        catch { throw "Failed to stage new skill: $name" }
        if (Test-Path -LiteralPath $final) {
            Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction SilentlyContinue
            try { Move-Item -LiteralPath $final -Destination $old -ErrorAction Stop }
            catch { throw "Failed to retire current skill: $name" }
        }
        try { Move-Item -LiteralPath $new -Destination $final -ErrorAction Stop }
        catch {
            if (Test-Path -LiteralPath $old) {
                try { Move-Item -LiteralPath $old -Destination $final -ErrorAction Stop }
                catch { [Console]::Error.WriteLine("Rollback also failed for ${name} (leftover: $old): $_") }
            }
            throw "Failed to promote new skill: $name"
        }
        Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction SilentlyContinue
    }
    $message = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($MessageB64))
    Write-Output ($message + $DestinationRoot)
} finally {
    Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
}
