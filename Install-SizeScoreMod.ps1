param(
    [string]$GameDir = "",
    [switch]$Uninstall,
    [switch]$BuildNative,
    [switch]$NoBuild
)

$ErrorActionPreference = "Stop"

function Resolve-SizeScoreGameDir {
    param([string]$RequestedDir)

    if (-not [string]::IsNullOrWhiteSpace($RequestedDir)) {
        return $RequestedDir
    }

    $steamRoots = New-Object System.Collections.Generic.List[string]
    foreach ($regPath in @(
        "HKCU:\Software\Valve\Steam",
        "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam",
        "HKLM:\SOFTWARE\Valve\Steam"
    )) {
        if (Test-Path $regPath) {
            try {
                $props = Get-ItemProperty -Path $regPath -ErrorAction Stop
                foreach ($propName in @("SteamPath", "InstallPath")) {
                    $val = $props.$propName
                    if ($val -and (Test-Path $val)) {
                        $steamRoots.Add($val)
                    }
                }
            } catch {
            }
        }
    }

    foreach ($fallbackRoot in @(
        "C:\Program Files (x86)\Steam",
        "C:\Program Files\Steam",
        "D:\SteamLibrary",
        "E:\SteamLibrary"
    )) {
        if (Test-Path $fallbackRoot) {
            $steamRoots.Add($fallbackRoot)
        }
    }

    $libraries = New-Object System.Collections.Generic.List[string]
    $seen = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)

    $addLib = {
        param([string]$p)
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            $norm = $p.TrimEnd('\', '/')
            if ($seen.Add($norm)) {
                $libraries.Add($norm)
            }
        }
    }

    foreach ($root in $steamRoots) {
        & $addLib $root
        $vdf = Join-Path $root "steamapps\libraryfolders.vdf"
        if (Test-Path $vdf) {
            try {
                $content = Get-Content -Path $vdf -Raw -ErrorAction Stop
                $matches = [regex]::Matches($content, '"path"\s+"([^"]+)"')
                foreach ($m in $matches) {
                    $libPath = $m.Groups[1].Value -replace '\\\\', '\'
                    & $addLib $libPath
                }
            } catch {
            }
        }
    }

    $foundGameWithoutUe4ss = $null
    foreach ($lib in $libraries) {
        $cand = Join-Path $lib "steamapps\common\MECCHA CHAMELEON"
        if (Test-Path $cand) {
            $modsCand = Join-Path $cand "Chameleon\Binaries\Win64\ue4ss\Mods"
            if (Test-Path $modsCand) {
                return $cand
            }
            if (-not $foundGameWithoutUe4ss) {
                $foundGameWithoutUe4ss = $cand
            }
        }
    }

    if ($foundGameWithoutUe4ss) {
        throw "Found MECCHA CHAMELEON at '$foundGameWithoutUe4ss', but UE4SS v4 Mods directory was not found. Install UE4SS v4 first or pass -GameDir."
    }
    throw "Could not auto-detect MECCHA CHAMELEON installation. Pass -GameDir '<path to MECCHA CHAMELEON>'."
}

function Get-NormalizedSourceSha256 {
    param([string]$Path)
    $text = [IO.File]::ReadAllText($Path) -replace '\r\n?', [string][char]10
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-RawFileSha256 {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Test-DllEmbeddedSourceSha256 {
    param(
        [string]$DllPath,
        [string]$ExpectedSourceHash
    )
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) { return $false }
    if ([string]::IsNullOrWhiteSpace($ExpectedSourceHash)) { return $false }
    $ascii = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($DllPath))
    $needle = "SIZESCORE_SOURCE_SHA256=" + $ExpectedSourceHash.ToLowerInvariant()
    return $ascii.Contains($needle)
}

function Test-DllManifest {
    param(
        [string]$ManifestPath,
        [string]$DllPath,
        [string]$ExpectedSourceHash
    )
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) { return $false }

    $kv = @{}
    foreach ($line in (Get-Content -Path $ManifestPath -ErrorAction Stop)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^([^=]+)=(.+)$') {
            $kv[$matches[1].Trim()] = $matches[2].Trim().ToLowerInvariant()
        }
    }
    $actualDllHash = Get-RawFileSha256 -Path $DllPath
    if (-not $kv.ContainsKey("dll_sha256") -or $kv["dll_sha256"] -ne $actualDllHash) {
        return $false
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSourceHash)) {
        if (-not $kv.ContainsKey("source_sha256") -or $kv["source_sha256"] -ne $ExpectedSourceHash.ToLowerInvariant()) {
            return $false
        }
    }
    return $true
}

$GameDir = Resolve-SizeScoreGameDir -RequestedDir $GameDir

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceModDir = Join-Path $scriptRoot "Mod\SizeScoreMod"
$buildBat = Join-Path $scriptRoot "native\build.bat"
$nativeCppPath = Join-Path $scriptRoot "native\SizeScoreHook.cpp"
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

if ($BuildNative -and $NoBuild) {
    throw "-BuildNative and -NoBuild cannot both be specified."
}

$dllPath = Join-Path $sourceModDir "bin\SizeScoreHook.dll"
$manifestPath = Join-Path $sourceModDir "bin\SizeScoreHook.sha256"
$hasNativeSource = Test-Path -LiteralPath $nativeCppPath -PathType Leaf
$expectedSourceHash = ""
if ($hasNativeSource) {
    $expectedSourceHash = Get-NormalizedSourceSha256 -Path $nativeCppPath
}

$dllPresent = Test-Path -LiteralPath $dllPath -PathType Leaf
$dllFresh = $dllPresent -and
    (Test-DllManifest -ManifestPath $manifestPath -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash) -and
    ((-not $hasNativeSource) -or (Test-DllEmbeddedSourceSha256 -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash))

if ($BuildNative -or -not $dllFresh) {
    if ($NoBuild) {
        throw "SizeScoreHook.dll is missing, stale, or failed manifest verification. Rebuild via .\native\build.bat or rerun without -NoBuild."
    }
    if (-not $hasNativeSource -or -not (Test-Path -LiteralPath $buildBat -PathType Leaf)) {
        throw "SizeScoreHook.dll failed freshness/manifest verification and native build source/script is unavailable."
    }
    if (-not $BuildNative) {
        Write-Host "SizeScoreHook.dll is missing or stale; rebuilding from native/SizeScoreHook.cpp..."
    } else {
        Write-Host "Building SizeScoreHook.dll..."
    }
    cmd /c "`"$buildBat`""
    if ($LASTEXITCODE -ne 0) {
        throw "Native DLL build failed with exit code $LASTEXITCODE"
    }
}

# Mandatory post-build / pre-stage freshness & integrity verification
if (-not (Test-Path -LiteralPath $dllPath -PathType Leaf)) {
    throw "Missing native DLL at $dllPath"
}
if ($hasNativeSource -and -not (Test-DllEmbeddedSourceSha256 -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash)) {
    throw "DLL embedded source SHA-256 verification failed for $dllPath (expected $expectedSourceHash)."
}
if (-not (Test-DllManifest -ManifestPath $manifestPath -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash)) {
    throw "DLL manifest verification failed for $manifestPath."
}
try {
    $sig = Get-AuthenticodeSignature -FilePath $dllPath -ErrorAction Stop
    if ($sig.Status -eq "HashMismatch" -or $sig.Status -eq "NotTrusted") {
        throw "DLL Authenticode signature check failed ($($sig.Status)) for $dllPath"
    }
} catch [System.Management.Automation.CommandNotFoundException] {
    # Non-Windows / stripped PowerShell edition without Authenticode cmdlet
}

# Validate all required source mod files before touching target installation
$requiredSourceFiles = @(
    "enabled.txt",
    "Scripts\main.lua",
    "Scripts\size_math.lua",
    "Scripts\config_defaults.lua",
    "Scripts\config.lua",
    "bin\SizeScoreHook.dll",
    "bin\SizeScoreHook.sha256"
)
foreach ($rel in $requiredSourceFiles) {
    $srcFile = Join-Path $sourceModDir $rel
    if (-not (Test-Path -LiteralPath $srcFile -PathType Leaf)) {
        throw "Source mod file missing: $srcFile"
    }
    if ($rel -ne "enabled.txt" -and (Get-Item -LiteralPath $srcFile).Length -le 0) {
        throw "Source mod file is empty: $srcFile"
    }
}

$preservedConfig = $null
$targetConfigPath = Join-Path $targetModDir "Scripts\config.lua"
if (Test-Path -LiteralPath $targetConfigPath -PathType Leaf) {
    $preservedConfig = Join-Path $env:TEMP ("SizeScoreMod_config_" + [guid]::NewGuid().ToString("N") + ".lua")
    Copy-Item -Path $targetConfigPath -Destination $preservedConfig -Force
}

$txGuid = [guid]::NewGuid().ToString("N")
$stagingDir = Join-Path $ue4ssModsDir (".SizeScoreMod.staging." + $txGuid)
$backupDir = Join-Path $ue4ssModsDir (".SizeScoreMod.backup." + $txGuid)
$movedExistingToBackup = $false
$movedStagingToTarget = $false
$expectedDllHash = Get-RawFileSha256 -Path $dllPath

# NOTE on config updates: shipped defaults live in Scripts\config_defaults.lua and
# are always replaced with the new version, so newly added options take effect.
# The user's Scripts\config.lua is only overrides (merged on top of the defaults)
# and is preserved inside the staged tree before swapping into place.
try {
    New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "Scripts") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "bin") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "runtime") -Force | Out-Null

    Copy-Item -Path (Join-Path $sourceModDir "enabled.txt") -Destination (Join-Path $stagingDir "enabled.txt") -Force
    Copy-Item -Path (Join-Path $sourceModDir "Scripts\*") -Destination (Join-Path $stagingDir "Scripts\") -Force
    Copy-Item -Path (Join-Path $sourceModDir "bin\*") -Destination (Join-Path $stagingDir "bin\") -Force

    if ($preservedConfig -and (Test-Path -LiteralPath $preservedConfig -PathType Leaf)) {
        Copy-Item -Path $preservedConfig -Destination (Join-Path $stagingDir "Scripts\config.lua") -Force
        Write-Host "Preserved existing user config in staged installation."
    }

    # Validate staged tree completely before modifying existing installation
    foreach ($rel in $requiredSourceFiles) {
        $stagedFile = Join-Path $stagingDir $rel
        if (-not (Test-Path -LiteralPath $stagedFile -PathType Leaf)) {
            throw "Staged tree missing required file: $rel"
        }
        if ($rel -ne "enabled.txt" -and (Get-Item -LiteralPath $stagedFile).Length -le 0) {
            throw "Staged tree contains empty file: $rel"
        }
    }
    $stagedDll = Join-Path $stagingDir "bin\SizeScoreHook.dll"
    if ((Get-RawFileSha256 -Path $stagedDll) -ne $expectedDllHash) {
        throw "Staged DLL SHA-256 mismatch after copy."
    }
    if ($hasNativeSource -and -not (Test-DllEmbeddedSourceSha256 -DllPath $stagedDll -ExpectedSourceHash $expectedSourceHash)) {
        throw "Staged DLL failed source SHA-256 verification."
    }

    if (Test-Path $targetModDir) {
        Move-Item -Path $targetModDir -Destination $backupDir -Force
        $movedExistingToBackup = $true
    }

    Move-Item -Path $stagingDir -Destination $targetModDir -Force
    $movedStagingToTarget = $true

    foreach ($rel in $requiredSourceFiles) {
        $finalFile = Join-Path $targetModDir $rel
        if (-not (Test-Path -LiteralPath $finalFile -PathType Leaf)) {
            throw "Post-swap validation failed: missing $finalFile"
        }
    }

    if ($movedExistingToBackup -and (Test-Path $backupDir)) {
        Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
catch {
    if ($movedExistingToBackup -and (Test-Path $backupDir)) {
        if ($movedStagingToTarget -and (Test-Path $targetModDir)) {
            Remove-Item -Path $targetModDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path $targetModDir)) {
            Move-Item -Path $backupDir -Destination $targetModDir -Force -ErrorAction SilentlyContinue
        }
    }
    throw
}
finally {
    if ($preservedConfig -and (Test-Path $preservedConfig)) {
        Remove-Item -Path $preservedConfig -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $stagingDir) {
        Remove-Item -Path $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Installed SizeScoreMod successfully to $targetModDir"
