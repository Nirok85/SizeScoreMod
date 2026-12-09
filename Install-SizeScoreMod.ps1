param(
    [string]$GameDir = "D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON",
    [switch]$Uninstall,
    [switch]$BuildNative
)

$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceModDir = Join-Path $scriptRoot "Mod\SizeScoreMod"
$buildBat = Join-Path $scriptRoot "native\build.bat"
$ue4ssModsDir = Join-Path $GameDir "Chameleon\Binaries\Win64\ue4ss\Mods"
$targetModDir = Join-Path $ue4ssModsDir "SizeScoreMod"

if (-not (Test-Path $ue4ssModsDir)) {
    throw "UE4SS Mods directory not found: $ue4ssModsDir. Ensure UE4SS v4 is installed in $GameDir."
}

if ($Uninstall) {
    if (Test-Path $targetModDir) {
        Remove-Item -Path $targetModDir -Recurse -Force
        Write-Host "Removed SizeScoreMod from $targetModDir"
    } else {
        Write-Host "SizeScoreMod is not installed at $targetModDir"
    }
    exit 0
}

if ($BuildNative -or -not (Test-Path (Join-Path $sourceModDir "bin\SizeScoreHook.dll"))) {
    if (-not (Test-Path $buildBat)) {
        throw "Native build script not found: $buildBat"
    }
    Write-Host "Building SizeScoreHook.dll..."
    cmd /c "`"$buildBat`""
    if ($LASTEXITCODE -ne 0) {
        throw "Native DLL build failed with exit code $LASTEXITCODE"
    }
}

if (-not (Test-Path (Join-Path $sourceModDir "Scripts\main.lua"))) {
    throw "Source mod files missing under $sourceModDir"
}

$preservedConfig = $null
$targetConfigPath = Join-Path $targetModDir "Scripts\config.lua"
if (Test-Path $targetConfigPath) {
    $preservedConfig = Join-Path $env:TEMP ("SizeScoreMod_config_" + [guid]::NewGuid().ToString("N") + ".lua")
    Copy-Item -Path $targetConfigPath -Destination $preservedConfig -Force
}

# NOTE on config updates: shipped defaults live in Scripts\config_defaults.lua and
# are always replaced with the new version, so newly added options take effect.
# The user's Scripts\config.lua is only overrides (merged on top of the defaults)
# and is preserved here.
try {
    if (Test-Path $targetModDir) {
        Remove-Item -Path $targetModDir -Recurse -Force
    }

    New-Item -ItemType Directory -Path $targetModDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $targetModDir "Scripts") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $targetModDir "bin") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $targetModDir "runtime") -Force | Out-Null

    Copy-Item -Path (Join-Path $sourceModDir "enabled.txt") -Destination (Join-Path $targetModDir "enabled.txt") -Force
    Copy-Item -Path (Join-Path $sourceModDir "Scripts\*") -Destination (Join-Path $targetModDir "Scripts\") -Force
    Copy-Item -Path (Join-Path $sourceModDir "bin\*") -Destination (Join-Path $targetModDir "bin\") -Force

    if ($preservedConfig -and (Test-Path $preservedConfig)) {
        Copy-Item -Path $preservedConfig -Destination $targetConfigPath -Force
        Write-Host "Preserved existing user config at $targetConfigPath"
    }
}
finally {
    if ($preservedConfig -and (Test-Path $preservedConfig)) {
        # If the install failed before restoring the user config, put it back now.
        if (-not (Test-Path $targetConfigPath)) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $targetConfigPath) -Force | Out-Null
            Copy-Item -Path $preservedConfig -Destination $targetConfigPath -Force
            Write-Host "Restored user config after a failed update: $targetConfigPath"
        }
        Remove-Item -Path $preservedConfig -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Installed SizeScoreMod successfully to $targetModDir"
