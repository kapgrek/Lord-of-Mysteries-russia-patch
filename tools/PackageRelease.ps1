param (
    [string]$Version = "v3.1.14-RU",
    [switch]$Publish,          # Upload build artifacts as GitHub Release assets (gh CLI)
    [switch]$WhatIfPublish,    # Only look the release up and print the gh commands -Publish would run (no build, no upload)
    [string]$NotesFile = '',   # Release notes for a newly created release
    [switch]$DataOnly,         # Only validate and build lom-russian-patch-data.zip (no installer, no release.json)
    [string]$BuildDir = '',    # Output folder (default: build/)
    [switch]$OverwritePublished  # Allow -Publish to replace assets of an already published (non-draft) release
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression.FileSystem

$projectRoot = Split-Path $PSScriptRoot -Parent
$buildDir = if ($BuildDir) { [System.IO.Path]::GetFullPath($BuildDir) } else { "$projectRoot\build" }
$repo = "kapgrek/Lord-of-Mysteries-russia-patch"

# Release ids with this tag, drafts included (releases/tags/<tag> does not see drafts).
# gh writes to stderr for missing objects; under 'Stop' that is a terminating NativeCommandError in PowerShell 5.1.
# The tag is compared here, not in jq: PowerShell 5.1 drops inner double quotes of native arguments.
function Find-Releases([string]$Tag) {
    $ErrorActionPreference = 'Continue'
    $out = & gh api --paginate "repos/$repo/releases?per_page=100" --jq '.[] | [.id, .tag_name, .draft, .published_at] | @tsv'
    if ($LASTEXITCODE -ne 0) { throw "gh api releases failed with exit code $LASTEXITCODE" }
    $found = @()
    foreach ($line in @($out)) {
        $cols = "$line".Split("`t")
        if ($cols.Count -ge 3 -and $cols[1] -ceq $Tag) {
            $found += [pscustomobject]@{ Id = $cols[0]; Draft = ($cols[2] -eq 'true'); PublishedAt = $(if ($cols.Count -ge 4) { $cols[3] } else { '' }) }
        }
    }
    return ,$found
}

# TASK-041: a published release must not be overwritten silently. Players compare only version numbers
# (installer/Ui/MainWindow.cs UpdateAvailable, SelfUpdate.IsNewer), so new assets under an old tag never reach
# those who already installed it, and the tag keeps pointing at the old commit. Bump the version instead.
function Assert-NotPublished([string]$Tag) {
    # Assign first: Find-Releases returns ,@() and an empty array piped directly arrives as one object.
    $all = Find-Releases $Tag
    $published = @($all | Where-Object { -not $_.Draft })
    if ($published.Count -eq 0) { return }
    $when = $published[0].PublishedAt
    if ($OverwritePublished) {
        Write-Warning "Release $Tag is already published ($when): its assets will be replaced (-OverwritePublished)."
        return
    }
    throw ("Release $Tag is already published ($when). Its players will not see new assets under the same version. " +
        "Bump the version (Init.lua VERSION, installer/AppInfo.cs, installer/AssemblyInfo.cs, -Version) or pass -OverwritePublished. Nothing was built or uploaded.")
}

function Invoke-Gh([string[]]$GhArgs, [switch]$DryRun) {
    Write-Host ("  gh " + ($GhArgs -join ' '))
    if ($DryRun) { return }
    $ErrorActionPreference = 'Continue'
    & gh @GhArgs
    if ($LASTEXITCODE -ne 0) { throw "gh $($GhArgs[0]) $($GhArgs[1]) failed with exit code $LASTEXITCODE" }
}

# Draft first, then upload (repeatable: a rerun finds the draft and re-uploads), then publish as latest.
function Publish-Release([string]$Tag, [string[]]$Assets, [switch]$DryRun) {
    Write-Host "`n[Publish] GitHub Release $Tag$(if ($DryRun) { ' (WhatIf: nothing is changed)' })" -ForegroundColor Cyan
    $releases = Find-Releases $Tag
    $ids = @($releases | ForEach-Object { $_.Id })
    if ($ids.Count -gt 1) { throw "Several releases have tag ${Tag}: $($ids -join ', '). Remove the extra drafts manually; nothing was changed." }
    Assert-NotPublished $Tag
    if ($ids.Count -eq 0) {
        Write-Host "  Release $Tag not found: a draft will be created."
        $createArgs = @('release', 'create', $Tag, '-R', $repo, '--draft', '--target', 'main', '--title', $Tag)
        # '--notes=' and not '--notes','': PowerShell 5.1 drops empty native arguments.
        if ($NotesFile) { $createArgs += @('--notes-file', $NotesFile) } else { $createArgs += '--notes=' }
        Invoke-Gh $createArgs -DryRun:$DryRun
    } else {
        Write-Host "  Release $Tag found: id $($ids[0])$(if ($releases[0].Draft) { ' (draft)' } else { ' (published)' })."
    }
    Invoke-Gh (@('release', 'upload', $Tag, '-R', $repo, '--clobber') + $Assets) -DryRun:$DryRun
    Invoke-Gh @('release', 'edit', $Tag, '-R', $repo, '--draft=false', '--latest') -DryRun:$DryRun
    if (-not $DryRun) { Write-Host "Release assets published." -ForegroundColor Green }
}

if ($WhatIfPublish) {
    $names = @('lom-russian-patch-data.zip', 'release.json', 'Lord-of-Mysteries-Russian-Patch.exe', "Lord-of-Mysteries-Russian-Patch-$Version.zip")
    Publish-Release -Tag $Version -Assets ($names | ForEach-Object { Join-Path $buildDir $_ }) -DryRun
    return
}

Write-Host "=== Lord of the Mysteries: Package Release ($Version) ===" -ForegroundColor Cyan

# Fail before a long build if -Publish would hit an already published release.
if ($Publish) { Assert-NotPublished $Version }

# 1. Patch validation
Write-Host "`n[1/5] Validating patch components..." -ForegroundColor Cyan
$payloadDir = Join-Path $projectRoot ("temp\native-" + [Guid]::NewGuid().ToString("N"))
& "$PSScriptRoot\VerifyPatch.ps1" -Root "$projectRoot" -NativeStage $payloadDir

# 2. Compile GUI installer (into build/, binaries are not stored in git)
if (-not (Test-Path $buildDir)) { New-Item -ItemType Directory -Path $buildDir -Force | Out-Null }
if (-not $DataOnly) {
    Write-Host "`n[2/5] Compiling GUI installer..." -ForegroundColor Cyan
    & "$projectRoot\installer\build_installer.ps1" -OutDir $buildDir
}

# 3. Create release archive
Write-Host "`n[3/5] Creating payload zip archive..." -ForegroundColor Cyan

$zipPath = "$buildDir\lom-russian-patch-data.zip"
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }

if (-not (Test-Path $payloadDir)) { throw "Missing native stage" }
$supportedPath = "$projectRoot\installer\supported_game.json"
$supported = [System.IO.File]::ReadAllText($supportedPath) | ConvertFrom-Json
# Format 2 (TASK-038): base_launch_block instead of launch_block, so installers before 3.1.1 refuse this data.
if ($supported.format -ne 2 -or -not $supported.base_launch_block -or $supported.launch_block -or -not $supported.min_installer_version) {
    throw "installer/supported_game.json must be format 2: base_launch_block (no launch_block) and min_installer_version"
}
# TASK-046: base_launch_block.payload (default = the CPDD base-pak bridge of older data).
$basePayload = if ($supported.base_launch_block.payload) { $supported.base_launch_block.payload } else { 'bridge/LaunchInstance.native-bridge.padded.oodle' }
$bridgeSha = (Get-FileHash (Join-Path $payloadDir ($basePayload -replace '/', '\')) -Algorithm SHA256).Hash.ToLower()
if ($bridgeSha -ne $supported.base_launch_block.installed_sha256) {
    throw "Bridge block sha256 $bridgeSha does not match installer/supported_game.json installed_sha256"
}
if ($supported.cache_launch) {
    $cacheSha = (Get-FileHash (Join-Path $payloadDir $supported.cache_launch.payload) -Algorithm SHA256).Hash.ToLower()
    if ($cacheSha -ne $supported.cache_launch.installed_sha256) {
        throw "Cache bridge block sha256 $cacheSha does not match installer/supported_game.json cache_launch.installed_sha256"
    }
}

# Owned files: everything the installer copies into the game (Binaries/, Saved/). The installer checks them
# before installing, removes files of the previous version that are gone, and uninstalls only these files.
$ownedFiles = foreach ($top in 'Binaries', 'Saved') {
    Get-ChildItem -Path (Join-Path $payloadDir $top) -Recurse -File | Sort-Object FullName | ForEach-Object {
        [ordered]@{
            path = $_.FullName.Substring($payloadDir.Length + 1).Replace('\', '/')
            sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower()
            size = $_.Length
        }
    }
}
$ownedJson = [ordered]@{ format = 1; files = @($ownedFiles) } | ConvertTo-Json -Depth 4 -Compress

[System.IO.Compression.ZipFile]::CreateFromDirectory($payloadDir, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false, [System.Text.Encoding]::UTF8)
$zip = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $supportedPath, 'supported_game.json') | Out-Null
    $entry = $zip.CreateEntry('owned_files.json')
    $writer = New-Object System.IO.StreamWriter($entry.Open(), (New-Object System.Text.UTF8Encoding $false))
    $writer.Write($ownedJson)
    $writer.Dispose()
} finally {
    $zip.Dispose()
}
Write-Host "Owned files: $(@($ownedFiles).Count), supported game build $($supported.game_build)"

$zipItem = Get-Item $zipPath
$zipHash = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLower()
Write-Host "Archive created: $zipPath" -ForegroundColor Green
Write-Host "  Size:   $([math]::Round($zipItem.Length / 1MB, 2)) MB ($($zipItem.Length) bytes)"
Write-Host "  SHA256: $zipHash"

if ($DataOnly) {
    Write-Host "`nData-only build finished: $zipPath" -ForegroundColor Green
    return
}

# 4. Generate release.json
Write-Host "`n[4/5] Generating release.json..." -ForegroundColor Cyan
$exePath = "$buildDir\Lord-of-Mysteries-Russian-Patch.exe"
$exeItem = Get-Item $exePath
$exeHash = (Get-FileHash $exePath -Algorithm SHA256).Hash.ToLower()

$releaseInfo = @{
    release_version = $Version
    release_tag = $Version
    format_version = 2
    patcher_asset = @{
        name = "Lord-of-Mysteries-Russian-Patch.exe"
        sha256 = $exeHash
        size = $exeItem.Length
    }
    payload = @{
        name = "lom-russian-patch-data.zip"
        sha256 = $zipHash
        size = $zipItem.Length
    }
    min_installer_version = $supported.min_installer_version
    game_build = $supported.game_build
    supported_base_paks = @($supported.supported_base_paks)
    base_launch_block = $supported.base_launch_block
    cache_launch = $supported.cache_launch
    owned_files = @($ownedFiles)
}

$releaseJsonPath = "$buildDir\release.json"
[System.IO.File]::WriteAllText($releaseJsonPath, (($releaseInfo | ConvertTo-Json -Depth 6) -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding $false))
Write-Host "Release manifest written to $releaseJsonPath" -ForegroundColor Green

# 5. Create all-in-one bundle zip
Write-Host "`n[5/5] Creating all-in-one zip bundle..." -ForegroundColor Cyan
$bundleZip = "$buildDir\Lord-of-Mysteries-Russian-Patch-$Version.zip"
if (Test-Path $bundleZip) { Remove-Item $bundleZip -Force }

$tempBundleDir = "$projectRoot\temp\bundle_$Version"
if (Test-Path $tempBundleDir) { Remove-Item $tempBundleDir -Recurse -Force }
New-Item -ItemType Directory -Path $tempBundleDir -Force | Out-Null

$localCmd = Join-Path $buildDir 'install-local-build.cmd'
$command = 'start "" "%~dp0Lord-of-Mysteries-Russian-Patch.exe" --payload "%~dp0lom-russian-patch-data.zip"'
[IO.File]::WriteAllText($localCmd, "@echo off`r`n$command`r`n", [Text.Encoding]::ASCII)
Copy-Item $localCmd -Destination $tempBundleDir
Copy-Item $exePath -Destination $tempBundleDir
Copy-Item $zipPath -Destination $tempBundleDir
if (Test-Path "$projectRoot\README.txt") {
    Copy-Item "$projectRoot\README.txt" -Destination $tempBundleDir
}

[System.IO.Compression.ZipFile]::CreateFromDirectory($tempBundleDir, $bundleZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
Remove-Item $tempBundleDir -Recurse -Force

$bundleItem = Get-Item $bundleZip
Write-Host "All-in-one bundle created: $bundleZip ($([math]::Round($bundleItem.Length / 1MB, 2)) MB)" -ForegroundColor Green

# Optional: publish as GitHub Release assets (the installer downloads release.json and the payload from there)
if ($Publish) {
    Publish-Release -Tag $Version -Assets @($zipPath, $releaseJsonPath, $exePath, $bundleZip)
}

Write-Host "`nRelease packaging completed successfully!" -ForegroundColor Green
