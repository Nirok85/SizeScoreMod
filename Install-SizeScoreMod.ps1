param(
    [string]$GameDir = "",
    [switch]$Uninstall,
    [switch]$BuildNative,
    [switch]$NoBuild,
    # -Uninstall only: back up a customised Scripts\config.lua before deleting the
    # mod folder (default). Pass -KeepConfig:$false to discard it explicitly.
    [switch]$KeepConfig = $true
)

$ErrorActionPreference = "Stop"

# UE4SS file-version allowlist. MUST stay in sync with native/SizeScoreHook.cpp
# (kSupportedUe4ssVersions): the native pre-hook refuses to arm on any version
# outside this list, so installing against one would silently do nothing.
$SupportedUe4ssVersions = @("4.0.0.0")

# UE4SS v4 is installed as a DLL loader proxy next to the game executable.
$Ue4ssLoaderProxies = @("dwmapi.dll", "winmm.dll", "xinput1_3.dll")

$GameProcessName = "PenguinHotel-Win64-Shipping"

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
        if (Test-Path -LiteralPath $cand -PathType Container) {
            $modsCand = Join-Path $cand "Chameleon\Binaries\Win64\ue4ss\Mods"
            if (Test-Path -LiteralPath $modsCand -PathType Container) {
                return $cand
            }
            if (-not $foundGameWithoutUe4ss) {
                $foundGameWithoutUe4ss = $cand
            }
        }
    }

    if ($foundGameWithoutUe4ss) {
        # Let the caller emit the precise UE4SS diagnostics (DLL/version/proxy).
        return $foundGameWithoutUe4ss
    }
    throw "Could not auto-detect MECCHA CHAMELEON installation. Pass -GameDir '<path to MECCHA CHAMELEON>'."
}

function Get-NormalizedTextFile {
    param([string]$Path)
    return ([IO.File]::ReadAllText($Path) -replace '\r\n?', [string][char]10)
}

function Get-NormalizedSourceSha256 {
    param([string]$Path)
    $text = Get-NormalizedTextFile -Path $Path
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

# Reads the same VS_FIXEDFILEINFO fields as native/SizeScoreHook.cpp
# (read_ue4ss_version): HIWORD/LOWORD of dwFileVersionMS/LS.
function Get-Ue4ssFileVersion {
    param([string]$Path)
    try {
        $info = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
    } catch {
        return $null
    }
    if ($null -eq $info) {
        return $null
    }
    return ("{0}.{1}.{2}.{3}" -f $info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart)
}

function Get-RunningGameProcesses {
    $running = @(Get-Process -Name $GameProcessName -ErrorAction SilentlyContinue)
    return $running
}

function Assert-GameNotRunning {
    $running = Get-RunningGameProcesses
    if ($running.Count -gt 0) {
        $pids = ($running | ForEach-Object { $_.Id }) -join ", "
        throw ("MECCHA CHAMELEON is running (" + $GameProcessName + ".exe, PID: " + $pids + "). Close the game and re-run: a loaded SizeScoreHook.dll cannot be replaced and runtime\ files stay locked.")
    }
}

function Assert-Ue4ssInstalled {
    param([string]$GameDir)

    $win64Dir = Join-Path $GameDir "Chameleon\Binaries\Win64"
    $ue4ssDir = Join-Path $win64Dir "ue4ss"
    $ue4ssDll = Join-Path $ue4ssDir "UE4SS.dll"
    $modsDir = Join-Path $ue4ssDir "Mods"

    if (-not (Test-Path -LiteralPath $ue4ssDll -PathType Leaf)) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): отсутствует файл '" + $ue4ssDll + "'. Установите UE4SS v4.0.0 (" + ($SupportedUe4ssVersions -join ", ") + ") в игру.")
    }
    $version = Get-Ue4ssFileVersion -Path $ue4ssDll
    if ([string]::IsNullOrWhiteSpace($version)) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): не удалось прочитать FileVersion из '" + $ue4ssDll + "'. Поддерживается только версия " + ($SupportedUe4ssVersions -join ", ") + ".")
    }
    if (-not ($SupportedUe4ssVersions -contains $version)) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): обнаружена версия " + $version + " в '" + $ue4ssDll + "', а нативный пре-хук поддерживает только " + ($SupportedUe4ssVersions -join ", ") + " (тот же белый список, что в native/SizeScoreHook.cpp). Установите UE4SS v4.0.0, иначе мод не включится.")
    }

    $proxy = $null
    foreach ($candidate in $Ue4ssLoaderProxies) {
        $proxyPath = Join-Path $win64Dir $candidate
        if (Test-Path -LiteralPath $proxyPath -PathType Leaf) {
            $proxy = $candidate
            break
        }
    }
    if (-not $proxy) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): в '" + $win64Dir + "' нет прокси-загрузчика UE4SS (" + ($Ue4ssLoaderProxies -join " / ") + "). UE4SS v4 ставится как прокси-DLL рядом с игрой; без него мод не загружается.")
    }

    if (-not (Test-Path -LiteralPath $modsDir -PathType Container)) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): отсутствует каталог Mods '" + $modsDir + "'.")
    }

    return @{
        Ue4ssDir = $ue4ssDir
        ModsDir = $modsDir
        Version = $version
        Proxy = $proxy
    }
}

# Fail early with an actionable message when the Mods directory is not writable
# (e.g. Steam under "C:\Program Files (x86)" without elevation).
function Assert-ModsDirWritable {
    param([string]$ModsDir)

    $probePath = Join-Path $ModsDir (".SizeScoreMod.writecheck." + [guid]::NewGuid().ToString("N") + ".tmp")
    $writeError = $null
    try {
        [IO.File]::WriteAllText($probePath, "SizeScoreMod write probe")
    } catch {
        $writeError = $_
    } finally {
        if (Test-Path -LiteralPath $probePath) {
            try {
                Remove-Item -LiteralPath $probePath -Force -ErrorAction Stop
            } catch {
                # Best effort: the probe file is harmless and removed by the next run.
            }
        }
    }
    if ($null -ne $writeError) {
        $ex = $writeError.Exception
        $isAccessDenied = ($ex -is [System.UnauthorizedAccessException]) -or ($ex -is [System.Security.SecurityException])
        if (-not $isAccessDenied -and $null -ne $ex.InnerException) {
            $isAccessDenied = ($ex.InnerException -is [System.UnauthorizedAccessException]) -or ($ex.InnerException -is [System.Security.SecurityException])
        }
        if ($isAccessDenied) {
            throw ("Недостаточно прав для записи в '" + $ModsDir + "': запустите PowerShell от администратора или выберите библиотеку, доступную для записи.")
        }
        throw ("Не удалось создать файл в '" + $ModsDir + "': " + $ex.Message + ". Запустите PowerShell от администратора или выберите библиотеку, доступную для записи.")
    }
}

$GameDir = Resolve-SizeScoreGameDir -RequestedDir $GameDir

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceModDir = Join-Path $scriptRoot "Mod\SizeScoreMod"
$buildBat = Join-Path $scriptRoot "native\build.bat"
$nativeCppPath = Join-Path $scriptRoot "native\SizeScoreHook.cpp"
$ue4ssDir = Join-Path $GameDir "Chameleon\Binaries\Win64\ue4ss"
$ue4ssModsDir = Join-Path $ue4ssDir "Mods"
$targetModDir = Join-Path $ue4ssModsDir "SizeScoreMod"

# The game (and its loaded DLLs) must not be running for both install and uninstall.
Assert-GameNotRunning

if ($Uninstall) {
    if (-not (Test-Path -LiteralPath $ue4ssModsDir -PathType Container)) {
        Write-Host "UE4SS Mods directory not found: $ue4ssModsDir"
        Write-Host "SizeScoreMod is not installed (nothing to uninstall)."
        exit 0
    }

    # Path is always printed when a backup is created (<mod>\..\ = the Mods dir,
    # so the backup survives the removal of the mod folder).
    $configBackupPath = Join-Path $ue4ssModsDir "SizeScoreMod.config.lua.bak"
    $createdConfigBackup = $null
    $runtimeFileCount = 0
    $runtimeDir = Join-Path $targetModDir "runtime"

    if (Test-Path -LiteralPath $targetModDir -PathType Container) {
        $targetConfigPath = Join-Path $targetModDir "Scripts\config.lua"
        if (Test-Path -LiteralPath $targetConfigPath -PathType Leaf) {
            $shippedTemplatePath = Join-Path $sourceModDir "Scripts\config.lua"
            $configIsCustom = $true
            if (Test-Path -LiteralPath $shippedTemplatePath -PathType Leaf) {
                $configIsCustom = ((Get-NormalizedTextFile -Path $targetConfigPath) -ne (Get-NormalizedTextFile -Path $shippedTemplatePath))
            }
            if (-not $KeepConfig) {
                Write-Host "WARNING: -KeepConfig:`$false specified; deleting the user Scripts\config.lua WITHOUT a backup."
            } elseif ($configIsCustom) {
                try {
                    Copy-Item -LiteralPath $targetConfigPath -Destination $configBackupPath -Force -ErrorAction Stop
                } catch {
                    throw ("Could not back up the user config '" + $targetConfigPath + "' to '" + $configBackupPath + "': " + $_.Exception.Message + ". The mod folder was NOT removed.")
                }
                $createdConfigBackup = $configBackupPath
                Write-Host "Backed up user config to: $createdConfigBackup"
            } else {
                Write-Host "Scripts\config.lua matches the shipped template; no backup needed."
            }
        }

        if (Test-Path -LiteralPath $runtimeDir -PathType Container) {
            $runtimeFileCount = @(Get-ChildItem -LiteralPath $runtimeDir -Recurse -File -Force -ErrorAction SilentlyContinue).Count
        }

        try {
            Remove-Item -LiteralPath $targetModDir -Recurse -Force -ErrorAction Stop
        } catch {
            throw ("Could not remove '" + $targetModDir + "': " + $_.Exception.Message + ". Close the game and check file permissions (administrator), then re-run -Uninstall.")
        }
        if (Test-Path -LiteralPath $targetModDir) {
            throw ("Uninstall failed: '" + $targetModDir + "' still exists after removal. Close the game, then re-run -Uninstall.")
        }
        Write-Host "Removed SizeScoreMod from $targetModDir"
        if ($runtimeFileCount -gt 0) {
            Write-Host "Removed runtime artifacts: $runtimeFileCount file(s) from '$runtimeDir' (stats.txt / config.cfg / multipliers.cfg - diagnostic data only)."
        }
        if ($createdConfigBackup) {
            Write-Host "Your settings are preserved at: $createdConfigBackup"
            Write-Host "After reinstalling, restore them with: Copy-Item '$createdConfigBackup' '<mod>\Scripts\config.lua' -Force"
        }
    } else {
        Write-Host "SizeScoreMod is not installed at $targetModDir"
    }

    # Clean up transaction directories left behind by an interrupted install/uninstall.
    $leftoverDirs = @(Get-ChildItem -LiteralPath $ue4ssModsDir -Directory -Force -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like ".SizeScoreMod.backup.*" -or $_.Name -like ".SizeScoreMod.staging.*"
    })
    $leftoverFailures = @()
    foreach ($leftover in $leftoverDirs) {
        try {
            Remove-Item -LiteralPath $leftover.FullName -Recurse -Force -ErrorAction Stop
            Write-Host "Removed leftover transaction directory: $($leftover.FullName)"
        } catch {
            $leftoverFailures += ($leftover.FullName + " (" + $_.Exception.Message + ")")
        }
    }
    foreach ($staleProbe in @(Get-ChildItem -LiteralPath $ue4ssModsDir -File -Force -Filter ".SizeScoreMod.writecheck.*" -ErrorAction SilentlyContinue)) {
        try {
            Remove-Item -LiteralPath $staleProbe.FullName -Force -ErrorAction Stop
        } catch {
            # Best effort: probe files do not affect the mod.
        }
    }
    if ($leftoverFailures.Count -gt 0) {
        throw ("Uninstall finished, but leftover transaction directories could not be removed. Delete them manually:`n" + ($leftoverFailures -join "`n"))
    }
    exit 0
}

if ($BuildNative -and $NoBuild) {
    throw "-BuildNative and -NoBuild cannot both be specified."
}

# L13: verify real UE4SS v4 (DLL + exact allowlisted FileVersion + loader proxy +
# Mods dir) before building, staging, or writing anything into the target tree.
$ue4ssInfo = Assert-Ue4ssInstalled -GameDir $GameDir
$ue4ssModsDir = $ue4ssInfo.ModsDir
$targetModDir = Join-Path $ue4ssModsDir "SizeScoreMod"

Assert-ModsDirWritable -ModsDir $ue4ssModsDir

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
$preservedConfigText = $null
if ($preservedConfig) {
    $preservedConfigText = Get-NormalizedTextFile -Path $preservedConfig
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
    try {
        New-Item -ItemType Directory -Path $stagingDir -Force -ErrorAction Stop | Out-Null
    } catch {
        $ex = $_.Exception
        $isAccessDenied = ($ex -is [System.UnauthorizedAccessException]) -or ($ex -is [System.Security.SecurityException])
        if ($isAccessDenied) {
            throw ("Недостаточно прав для создания каталога '" + $stagingDir + "': запустите PowerShell от администратора или выберите библиотеку, доступную для записи.")
        }
        throw ("Could not create staging directory '" + $stagingDir + "': " + $ex.Message)
    }
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "Scripts") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "bin") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $stagingDir "runtime") -Force | Out-Null

    Copy-Item -Path (Join-Path $sourceModDir "enabled.txt") -Destination (Join-Path $stagingDir "enabled.txt") -Force
    Copy-Item -Path (Join-Path $sourceModDir "Scripts\*") -Destination (Join-Path $stagingDir "Scripts\") -Force
    # Copy only the shipped native artifacts (never debug leftovers such as .ilk/.pdb
    # that an MSVC build may leave in Mod\SizeScoreMod\bin).
    foreach ($rel in @("bin\SizeScoreHook.dll", "bin\SizeScoreHook.sha256")) {
        Copy-Item -LiteralPath (Join-Path $sourceModDir $rel) -Destination (Join-Path $stagingDir $rel) -Force
    }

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

    if (Test-Path -LiteralPath $targetModDir) {
        Move-Item -Path $targetModDir -Destination $backupDir -Force
        $movedExistingToBackup = $true
    }

    Move-Item -Path $stagingDir -Destination $targetModDir -Force
    $movedStagingToTarget = $true

    # Verify the swap fully succeeded BEFORE deleting the previous installation.
    foreach ($rel in $requiredSourceFiles) {
        $finalFile = Join-Path $targetModDir $rel
        if (-not (Test-Path -LiteralPath $finalFile -PathType Leaf)) {
            throw "Post-swap validation failed: missing $finalFile"
        }
    }
    $finalDll = Join-Path $targetModDir "bin\SizeScoreHook.dll"
    if ((Get-RawFileSha256 -Path $finalDll) -ne $expectedDllHash) {
        throw "Post-swap validation failed: target DLL SHA-256 does not match the verified source DLL."
    }
    if (-not (Test-DllManifest -ManifestPath (Join-Path $targetModDir "bin\SizeScoreHook.sha256") -DllPath $finalDll -ExpectedSourceHash $expectedSourceHash)) {
        throw "Post-swap validation failed: target DLL manifest verification failed."
    }
    if ($preservedConfigText -and (Test-Path -LiteralPath $targetConfigPath -PathType Leaf)) {
        if ((Get-NormalizedTextFile -Path $targetConfigPath) -ne $preservedConfigText) {
            throw "Post-swap validation failed: preserved user config.lua was not installed correctly."
        }
    }

    if ($movedExistingToBackup -and (Test-Path -LiteralPath $backupDir)) {
        try {
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction Stop
        } catch {
            Write-Warning ("Installation succeeded, but the previous-version backup could not be removed: '" + $backupDir + "'. Delete it manually. Reason: " + $_.Exception.Message)
        }
    }
}
catch {
    $installError = $_
    $rollbackNotes = @()
    if ($movedExistingToBackup -and (Test-Path -LiteralPath $backupDir)) {
        if ($movedStagingToTarget -and (Test-Path -LiteralPath $targetModDir)) {
            try {
                Remove-Item -LiteralPath $targetModDir -Recurse -Force -ErrorAction Stop
            } catch {
                $rollbackNotes += ("could not remove the partial installation '" + $targetModDir + "': " + $_.Exception.Message)
            }
        }
        if (-not (Test-Path -LiteralPath $targetModDir)) {
            try {
                Move-Item -LiteralPath $backupDir -Destination $targetModDir -Force -ErrorAction Stop
            } catch {
                $rollbackNotes += ("could not restore the previous installation from '" + $backupDir + "' to '" + $targetModDir + "': " + $_.Exception.Message)
            }
        } else {
            $rollbackNotes += ("partial installation at '" + $targetModDir + "' is still present; the complete previous installation is preserved at '" + $backupDir + "'")
        }
    } elseif ($movedStagingToTarget -and (Test-Path -LiteralPath $targetModDir)) {
        try {
            Remove-Item -LiteralPath $targetModDir -Recurse -Force -ErrorAction Stop
        } catch {
            $rollbackNotes += ("could not remove the partial fresh installation '" + $targetModDir + "': " + $_.Exception.Message)
        }
    }

    if ($rollbackNotes.Count -gt 0) {
        $rollbackMessage = "Installation failed: " + $installError.Exception.Message + "`nROLLBACK INCOMPLETE. Manual cleanup required. Leftover paths:"
        if (Test-Path -LiteralPath $stagingDir) {
            $rollbackMessage += "`n  staging: " + $stagingDir
        }
        if (Test-Path -LiteralPath $backupDir) {
            $rollbackMessage += "`n  backup:  " + $backupDir
        }
        $rollbackMessage += "`n" + ($rollbackNotes -join "`n")
        throw $rollbackMessage
    }
    throw
}
finally {
    if ($preservedConfig -and (Test-Path -LiteralPath $preservedConfig)) {
        try {
            Remove-Item -LiteralPath $preservedConfig -Force -ErrorAction Stop
        } catch {
            Write-Warning ("Could not remove temporary config copy '" + $preservedConfig + "': " + $_.Exception.Message)
        }
    }
    if (Test-Path -LiteralPath $stagingDir) {
        try {
            Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction Stop
        } catch {
            Write-Warning ("Could not remove staging directory '" + $stagingDir + "': " + $_.Exception.Message + ". Delete it manually.")
        }
    }
}

Write-Host "Installed SizeScoreMod successfully to $targetModDir"
Write-Host "UE4SS verified: v$($ue4ssInfo.Version) (loader proxy: $($ue4ssInfo.Proxy))."
