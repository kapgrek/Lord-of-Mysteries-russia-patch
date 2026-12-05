# PreToolUse guard for Edit/Write/NotebookEdit: denies any file_path inside the installed game folder,
# except the dev files the agent tunes itself (AGENTS.md section 1, 05.12.2026):
#   <game>\Saved\Mods\lua\absoluteru_dev.lua  and  anything under <game>\Saved\Mods\logs\
# The gameRoot and devAllow patterns must stay in sync with guard-game.ps1.
$ErrorActionPreference = 'Stop'

try {
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
} catch { exit 0 }
$path = [string]$payload.tool_input.file_path
if ([string]::IsNullOrWhiteSpace($path)) { $path = [string]$payload.tool_input.notebook_path }
if ([string]::IsNullOrWhiteSpace($path)) { exit 0 }

$gameRoot = '(?i)(\b[a-z]:[\\/]+games?([\\/]|$)|steamapps|[\\/]Lord of Mysteries([\\/]|$))'
$devAllow = '(?i)[\\/]Saved[\\/]+Mods[\\/]+(lua[\\/]+absoluteru_dev\.lua$|logs[\\/])'

if ($path -match $gameRoot) {
    $full = $path
    try { $full = [System.IO.Path]::GetFullPath($path) } catch { }
    if ($path -notmatch '\.\.' -and $full -match $gameRoot -and $full -match $devAllow) { exit 0 }
    @{ hookSpecificOutput = @{
        hookEventName = 'PreToolUse'
        permissionDecision = 'deny'
        permissionDecisionReason = "AGENTS.md section 1: writing into the game folder is forbidden ($path); only Saved\Mods\lua\absoluteru_dev.lua and Saved\Mods\logs\ are allowed"
    } } | ConvertTo-Json -Depth 4 -Compress
}
exit 0
