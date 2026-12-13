param(
    [string]$GameDir = "",
    [switch]$Uninstall,
    [switch]$BuildNative,
    [switch]$NoBuild,
    # -Uninstall only: back up a customised Scripts\config.lua before deleting the
    # mod folder (default). Pass -KeepConfig:$false to discard it explicitly.
    [switch]$KeepConfig = $true
)

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

# Named mutex (HIGH-5): serialises concurrent installer/uninstaller runs in the
# current logon session, so two double-clicks cannot interleave their two-step
# directory swap.
$SizeScoreMutexName = 'Local\SizeScoreMod.Install'

# UE4SS file-version allowlist. MUST stay in sync with native/SizeScoreHook.cpp
# (kSupportedUe4ssVersions): the native pre-hook refuses to arm on any version
# outside this list, so installing against one would silently do nothing.
$SupportedUe4ssVersions = @("4.0.0.0")

# UE4SS v4 is installed as a DLL loader proxy next to the game executable.
$Ue4ssLoaderProxies = @("dwmapi.dll", "winmm.dll", "xinput1_3.dll")

$GameProcessName = "PenguinHotel-Win64-Shipping"
$GameExecutableName = "PenguinHotel-Win64-Shipping.exe"

# Marker file written into the staging tree (HIGH-5). After the swap it proves
# that a target directory was installed by THIS run, so the rollback path is
# allowed to delete it. It is removed after all post-swap checks pass.
$TransactionMarkerName = ".sizescore-transaction"

# Captured here (not inside functions) so the script keeps working when it is
# dot-sourced instead of executed. $PSScriptRoot during dot-sourcing points at
# the CALLER's directory, so prefer the script's own path when available.
$SizeScoreScriptRoot = $PSScriptRoot
if (-not [string]::IsNullOrWhiteSpace($MyInvocation.MyCommand.Path)) {
    $SizeScoreScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}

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
                # NIT-1: do not shadow PowerShell's automatic $matches variable.
                $vdfMatches = [regex]::Matches($content, '"path"\s+"([^"]+)"')
                foreach ($m in $vdfMatches) {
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

# AUDIT-21: ONE normalization contract, shared with native/build.bat and
# tests/run_tests.py: read the file, strip a leading UTF-8 BOM (U+FEFF), decode
# UTF-8, normalize CRLF and lone CR to LF, then encode UTF-8 WITHOUT a BOM and
# hash that. [IO.File]::ReadAllText (used by build.bat) also strips the BOM via
# StreamReader detection, and the Python gate uses utf-8-sig, so all consumers
# produce byte-identical hashes. The BOM strip is explicit here so the contract
# cannot silently drift.
function Get-NormalizedTextFile {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $offset = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $offset = 3
    }
    $text = [Text.Encoding]::UTF8.GetString($bytes, $offset, $bytes.Length - $offset)
    return ($text -replace '\r\n?', [string][char]10)
}

function Get-NormalizedFileSha256 {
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

# Compatibility alias: older call sites refer to the source normalisation by
# this name. Both names must stay the same contract.
function Get-NormalizedSourceSha256 {
    param([string]$Path)
    return (Get-NormalizedFileSha256 -Path $Path)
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

# AUDIT-21: the DLL embeds ASCII fingerprint markers at build time
# (native/build.bat passes -DSIZESCORE_SOURCE_SHA256 /
# -DSIZESCORE_BUILD_SCRIPT_SHA256; native/SizeScoreHook.cpp keeps the marker
# strings alive). Extract the EXACT value (not a loose substring match) so a
# truncated, foreign or stale marker cannot pass.
function Get-DllEmbeddedMarkerValue {
    param(
        [string]$DllPath,
        [string]$MarkerName
    )
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) { return $null }
    if ([string]::IsNullOrWhiteSpace($MarkerName)) { return $null }
    $ascii = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($DllPath))
    $m = [regex]::Match($ascii, [regex]::Escape($MarkerName) + '=([0-9A-Za-z_.\-]+)')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

function Test-DllEmbeddedMarker {
    param(
        [string]$DllPath,
        [string]$MarkerName,
        [string]$ExpectedValue
    )
    if ([string]::IsNullOrWhiteSpace($ExpectedValue)) { return $false }
    $actual = Get-DllEmbeddedMarkerValue -DllPath $DllPath -MarkerName $MarkerName
    if ([string]::IsNullOrWhiteSpace($actual)) {
        Write-Verbose ("DLL marker '" + $MarkerName + "' not found in " + $DllPath)
        return $false
    }
    if ($actual.ToLowerInvariant() -ne $ExpectedValue.ToLowerInvariant()) {
        Write-Verbose ("DLL marker '" + $MarkerName + "' mismatch: embedded='" + $actual + "' expected='" + $ExpectedValue + "' (" + $DllPath + ")")
        return $false
    }
    return $true
}

# AUDIT-21: verify the whole artifact triple (AUDIT text): (a) the DLL bytes
# against dll_sha256, (b) the normalized native C++ source hash against
# source_sha256, (c) the normalized build-script hash against
# build_script_sha256 -- AND require the source/build fingerprints embedded in
# the DLL itself to equal the expected values. A DLL that was not rebuilt after
# build.bat changed fails even when someone only edits the manifest field.
function Test-DllArtifactIntegrity {
    param(
        [string]$ManifestPath,
        [string]$DllPath,
        [string]$ExpectedSourceHash,
        [string]$ExpectedBuildScriptHash
    )
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        Write-Verbose ("DLL manifest not found: " + $ManifestPath)
        return $false
    }
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        Write-Verbose ("DLL not found: " + $DllPath)
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedSourceHash) -or [string]::IsNullOrWhiteSpace($ExpectedBuildScriptHash)) {
        Write-Verbose "DLL artifact verification requires both the normalized source hash and the normalized build-script hash."
        return $false
    }

    $kv = @{}
    # MED-2: -LiteralPath, so a path containing [ ] is not treated as a wildcard.
    foreach ($line in (Get-Content -LiteralPath $ManifestPath -ErrorAction Stop)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^([^=]+)=(.+)$') {
            $kv[$matches[1].Trim()] = $matches[2].Trim().ToLowerInvariant()
        }
    }

    $normalizedSourceHash = $ExpectedSourceHash.ToLowerInvariant()
    $normalizedBuildScriptHash = $ExpectedBuildScriptHash.ToLowerInvariant()

    # (a) raw DLL bytes against the manifest
    $actualDllHash = Get-RawFileSha256 -Path $DllPath
    if (-not $kv.ContainsKey("dll_sha256") -or $kv["dll_sha256"] -ne $actualDllHash) {
        Write-Verbose ("dll_sha256 mismatch: manifest='" + $kv["dll_sha256"] + "' actual='" + $actualDllHash + "' (" + $DllPath + ")")
        return $false
    }

    # (b) normalized C++ source hash against the manifest and the DLL marker
    if (-not $kv.ContainsKey("source_sha256") -or $kv["source_sha256"] -ne $normalizedSourceHash) {
        Write-Verbose ("source_sha256 mismatch: manifest='" + $kv["source_sha256"] + "' expected='" + $normalizedSourceHash + "'")
        return $false
    }
    if (-not (Test-DllEmbeddedMarker -DllPath $DllPath -MarkerName "SIZESCORE_SOURCE_SHA256" -ExpectedValue $normalizedSourceHash)) {
        return $false
    }

    # (c) normalized native/build.bat hash against the manifest and the DLL marker
    if (-not $kv.ContainsKey("build_script_sha256") -or $kv["build_script_sha256"] -ne $normalizedBuildScriptHash) {
        Write-Verbose ("build_script_sha256 mismatch: manifest='" + $kv["build_script_sha256"] + "' expected='" + $normalizedBuildScriptHash + "'")
        return $false
    }
    if (-not (Test-DllEmbeddedMarker -DllPath $DllPath -MarkerName "SIZESCORE_BUILD_SCRIPT_SHA256" -ExpectedValue $normalizedBuildScriptHash)) {
        return $false
    }

    Write-Verbose ("DLL artifact verified '" + $ManifestPath + "': dll_sha256, source_sha256, build_script_sha256 and both DLL-embedded fingerprints.")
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

# Normalizes a path for case-insensitive prefix comparisons. Resolve-Path is
# tried first so provider-relative inputs resolve exactly like the rest of this
# script; [IO.Path]::GetFullPath is the fallback for not-yet-existing paths.
function Get-NormalizedWindowsPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $resolved = $Path
    try {
        $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    } catch {
        $resolved = $Path
    }
    try {
        $full = [IO.Path]::GetFullPath($resolved)
    } catch {
        return $null
    }
    return $full.TrimEnd([char]'\', [char]'/')
}

function Test-PathIsInsideDirectory {
    param(
        [string]$ChildPath,
        [string]$ParentPath
    )
    if ([string]::IsNullOrWhiteSpace($ChildPath) -or [string]::IsNullOrWhiteSpace($ParentPath)) { return $false }
    $child = Get-NormalizedWindowsPath -Path $ChildPath
    $parent = Get-NormalizedWindowsPath -Path $ParentPath
    if ($null -eq $child -or $null -eq $parent) { return $false }
    if ([string]::Equals($child, $parent, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    foreach ($sep in @([string][IO.Path]::DirectorySeparatorChar, "/")) {
        if ($child.StartsWith($parent + $sep, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# The "game is running" guard is scoped to the TARGET installation: the game
# process name alone says nothing about WHICH installation is running, and a
# same-named game from a different directory must not block installing into (or
# uninstalling from) another GameDir. The comparison uses the process image
# path. If the image path cannot be read the guard FAILS CLOSED: the process
# might be the target installation and replacing a loaded DLL is unsafe.
function Assert-GameNotRunning {
    param([string]$GameDir)

    $running = @(Get-RunningGameProcesses)
    if ($running.Count -eq 0) { return }

    $targetRoot = Get-NormalizedWindowsPath -Path $GameDir
    $blocking = New-Object System.Collections.Generic.List[string]
    $ignored = New-Object System.Collections.Generic.List[string]
    foreach ($gameProcess in $running) {
        $processIdText = "?"
        try { $processIdText = [string]$gameProcess.Id } catch { }
        $imagePath = $null
        try {
            $imagePath = $gameProcess.Path
        } catch {
            $imagePath = $null
        }
        if ([string]::IsNullOrWhiteSpace($imagePath)) {
            [void]$blocking.Add("PID " + $processIdText + ": image path unavailable (fail closed: cannot prove it is not the target installation)")
            continue
        }
        if ($null -eq $targetRoot) {
            [void]$blocking.Add("PID " + $processIdText + " (" + $imagePath + "): the target game directory could not be normalized, so this process cannot be ruled out")
            continue
        }
        if (Test-PathIsInsideDirectory -ChildPath $imagePath -ParentPath $targetRoot) {
            [void]$blocking.Add("PID " + $processIdText + " (" + $imagePath + ")")
        } else {
            [void]$ignored.Add("PID " + $processIdText + " (" + $imagePath + ")")
        }
    }
    if ($ignored.Count -gt 0) {
        Write-Host ("A running " + $GameProcessName + ".exe from a DIFFERENT installation does not block this operation: " + ($ignored -join "; ") + ".")
    }
    if ($blocking.Count -gt 0) {
        throw ("MECCHA CHAMELEON is running from the target installation (" + $GameProcessName + ".exe: " + ($blocking -join "; ") + "; target game dir: '" + $GameDir + "'). Close the game and re-run: a loaded SizeScoreHook.dll cannot be replaced and runtime\ files stay locked.")
    }
}

# AUDIT-22: a loader proxy must be a real PE image, not just a file with the
# right name. This is an offline header check only (MZ + e_lfanew + PE\0\0);
# whether the proxy loads inside the game can only be observed at runtime.
function Test-IsPeImage {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
    } catch {
        return $false
    }
    if ($bytes.Length -lt 64) { return $false }
    if ($bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { return $false }   # 'MZ'
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset -lt 64 -or ($peOffset + 4) -ge $bytes.Length) { return $false }
    if ($bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45 -or
        $bytes[$peOffset + 2] -ne 0x00 -or $bytes[$peOffset + 3] -ne 0x00) { return $false }   # 'PE\0\0'
    return $true
}

function Assert-Ue4ssInstalled {
    param([string]$GameDir)

    # AUDIT-22: game identity first. A loader can only work when the real game
    # executable is present next to the UE4SS layout; do not accept a directory
    # that merely contains a UE4SS.dll.
    $resolvedGameDir = $null
    try {
        $resolvedGameDir = (Resolve-Path -LiteralPath $GameDir -ErrorAction Stop).ProviderPath
    } catch {
        throw ("Game directory not found: '" + $GameDir + "'. Check -GameDir.")
    }
    if (-not (Test-Path -LiteralPath $resolvedGameDir -PathType Container)) {
        throw ("Game directory not found: '" + $resolvedGameDir + "'. Check -GameDir.")
    }

    $win64Dir = Join-Path $resolvedGameDir "Chameleon\Binaries\Win64"
    $gameExe = Join-Path $win64Dir $GameExecutableName
    $ue4ssDir = Join-Path $win64Dir "ue4ss"
    $ue4ssDll = Join-Path $ue4ssDir "UE4SS.dll"
    $modsDir = Join-Path $ue4ssDir "Mods"

    if (-not (Test-Path -LiteralPath $win64Dir -PathType Container)) {
        throw ("'" + $resolvedGameDir + "' does not look like a MECCHA CHAMELEON installation: missing directory '" + $win64Dir + "'.")
    }
    if (-not (Test-Path -LiteralPath $gameExe -PathType Leaf)) {
        throw ("'" + $resolvedGameDir + "' does not look like a MECCHA CHAMELEON installation: the game executable '" + $gameExe + "' is missing. Pass -GameDir '<path to MECCHA CHAMELEON>' (the folder that contains Chameleon\Binaries\Win64\" + $GameExecutableName + ").")
    }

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
    $proxyPath = $null
    foreach ($candidate in $Ue4ssLoaderProxies) {
        $candidatePath = Join-Path $win64Dir $candidate
        if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
            $proxy = $candidate
            $proxyPath = $candidatePath
            break
        }
    }
    if (-not $proxy) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): в '" + $win64Dir + "' нет прокси-загрузчика UE4SS (" + ($Ue4ssLoaderProxies -join " / ") + "). UE4SS v4 ставится как прокси-DLL рядом с игрой; без него мод не загружается.")
    }
    # AUDIT-22: the proxy file must be a PE image; a text file with a proxy name
    # is never a working loader.
    if (-not (Test-IsPeImage -Path $proxyPath)) {
        throw ("The UE4SS loader proxy '" + $proxyPath + "' is not a valid PE image (it must be an MZ/PE DLL). A file with the proxy name such as a text file is not a working loader; reinstall UE4SS v4.0.0 correctly.")
    }

    if (-not (Test-Path -LiteralPath $modsDir -PathType Container)) {
        throw ("UE4SS v4.0.0 не найден (UE4SS v4.0.0 not found): отсутствует каталог Mods '" + $modsDir + "'.")
    }

    return @{
        GameDir = $resolvedGameDir
        Win64Dir = $win64Dir
        Ue4ssDir = $ue4ssDir
        ModsDir = $modsDir
        Version = $version
        Proxy = $proxy
        ProxyPath = $proxyPath
        GameExePath = $gameExe
    }
}

# HIGH-6: -Uninstall deletes files, so it validates the game directory exactly
# like an install would. Any path that cannot be resolved or does not have the
# MECCHA CHAMELEON / UE4SS shape is refused BEFORE anything is deleted.
function Assert-GameDirIdentity {
    param([string]$RequestedGameDir)

    if ([string]::IsNullOrWhiteSpace($RequestedGameDir)) {
        throw "No game directory to uninstall from: -GameDir was empty and auto-detection failed. Nothing was deleted."
    }

    $resolvedGameDir = $null
    try {
        $resolvedGameDir = (Resolve-Path -LiteralPath $RequestedGameDir -ErrorAction Stop).ProviderPath
    } catch {
        throw ("Game directory not found: '" + $RequestedGameDir + "'. Check -GameDir. Nothing was deleted.")
    }
    if (-not (Test-Path -LiteralPath $resolvedGameDir -PathType Container)) {
        throw ("Game directory not found: '" + $resolvedGameDir + "'. Check -GameDir. Nothing was deleted.")
    }

    $win64Dir = Join-Path $resolvedGameDir "Chameleon\Binaries\Win64"
    $ue4ssDir = Join-Path $win64Dir "ue4ss"
    $ue4ssDll = Join-Path $ue4ssDir "UE4SS.dll"
    $gameExe = Join-Path $win64Dir $GameExecutableName

    $hasWin64 = Test-Path -LiteralPath $win64Dir -PathType Container
    $hasGameExe = Test-Path -LiteralPath $gameExe -PathType Leaf
    $hasUe4ss = Test-Path -LiteralPath $ue4ssDll -PathType Leaf
    if (-not $hasWin64 -or (-not $hasGameExe -and -not $hasUe4ss)) {
        throw ("'" + $resolvedGameDir + "' does not look like a MECCHA CHAMELEON installation: '" + $win64Dir + "' must exist and contain either '" + $GameExecutableName + "' or 'ue4ss\UE4SS.dll'. Nothing was deleted.")
    }

    return @{
        GameDir = $resolvedGameDir
        Win64Dir = $win64Dir
        Ue4ssDir = $ue4ssDir
        ModsDir = (Join-Path $ue4ssDir "Mods")
    }
}

# Fail early with an actionable message when the Mods directory is not writable
# (e.g. Steam under "C:\Program Files (x86)" without elevation).
# AUDIT-01: the permission write-probe must NEVER rename/move the live installed
# tree (an interrupted probe used to leave the only copy in a
# .SizeScoreMod.renamecheck.* directory that a later uninstall then deleted).
# A disposable temporary directory proves create + rename + delete rights on the
# same parent volume without touching any installed file.
function Assert-ModsDirWritable {
    param([string]$ModsDir)

    $probeName = ".SizeScoreMod.probe." + [guid]::NewGuid().ToString("N")
    $probeDir = Join-Path $ModsDir $probeName
    $renamedProbeDir = $probeDir + ".renamed"
    $writeError = $null
    try {
        [IO.Directory]::CreateDirectory($probeDir) | Out-Null
        [IO.File]::WriteAllText((Join-Path $probeDir "probe.txt"), "SizeScoreMod write probe")
        # Renaming an ENTRY INSIDE the disposable probe directory (never the
        # live installation) proves the swap's rename rights.
        [IO.Directory]::CreateDirectory((Join-Path $probeDir "swap-source")) | Out-Null
        [IO.Directory]::Move((Join-Path $probeDir "swap-source"), $renamedProbeDir)
        [IO.Directory]::Move($renamedProbeDir, (Join-Path $probeDir "swap-source"))
    } catch {
        $writeError = $_
    } finally {
        foreach ($cleanupPath in @($renamedProbeDir, $probeDir)) {
            if (Test-Path -LiteralPath $cleanupPath -PathType Container) {
                try {
                    Remove-Item -LiteralPath $cleanupPath -Recurse -Force -ErrorAction Stop
                } catch {
                    # Best effort: a disposable probe directory is removed by the next run.
                }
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
        throw ("Не удалось создать/переименовать/удалить пробный каталог в '" + $ModsDir + "': " + $ex.Message + ". Запустите PowerShell от администратора или выберите библиотеку, доступную для записи.")
    }
}

function Get-TransactionDirectories {
    param(
        [string]$ModsDir,
        [string]$NameLike
    )
    return @(Get-ChildItem -LiteralPath $ModsDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like $NameLike } |
        Sort-Object LastWriteTime -Descending)
}

# AUDIT-03: the file markers that prove a directory is a SizeScoreMod
# installation. config.lua (user settings) and runtime\*.txt (documented
# diagnostics) are user-owned content, NOT ownership markers.
function Get-SizeScoreInstallMarkers {
    return @(
        "Scripts\main.lua",
        "Scripts\size_math.lua",
        "Scripts\config_defaults.lua",
        "bin\SizeScoreHook.dll",
        "bin\SizeScoreHook.sha256"
    )
}

function Get-MissingSizeScoreMarkers {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @("(directory missing)") }
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($rel in @(Get-SizeScoreInstallMarkers)) {
        if (-not (Test-Path -LiteralPath (Join-Path $Path $rel) -PathType Leaf)) {
            [void]$missing.Add($rel)
        }
    }
    return $missing.ToArray()
}

function Test-IsSizeScoreInstallTree {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    return ((Get-MissingSizeScoreMarkers -Path $Path).Count -eq 0)
}

# AUDIT-03: validate ownership of an existing SizeScoreMod tree BEFORE any
# probe, move or delete. An unrecognised directory is left byte-for-byte
# unchanged and the operation fails with a clear error.
function Assert-SizeScoreTreeOwnership {
    param(
        [string]$Path,
        [string]$Operation
    )
    if ([string]::IsNullOrWhiteSpace($Operation)) { $Operation = "modify" }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    $missing = @(Get-MissingSizeScoreMarkers -Path $Path)
    if ($missing.Count -eq 0) { return }
    throw ("Refusing to " + $Operation + " '" + $Path + "': it does not look like a SizeScoreMod installation (missing marker file(s): " + ($missing -join ", ") + "). The existing directory and its files were left unchanged. Move that folder out of the UE4SS Mods directory, or delete it yourself if it is leftover junk.")
}

# AUDIT-29: the named mutex above is scoped to one Windows logon session. Two
# sessions (or a build/packaging script) can still target the same Mods tree at
# the same time, so coordinate writers with a lock file opened with
# FileShare.None and a bounded retry. The lock file is intentionally left in
# place (it only holds pid/timestamp): deleting it would race a waiter.
function Enter-SizeScoreCrossSessionLock {
    param(
        [string]$ModsDir,
        [int]$TimeoutSeconds = 10
    )
    $lockPath = Join-Path $ModsDir ".SizeScoreMod.install.lock"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $stream = $null
    while ($null -eq $stream) {
        try {
            $stream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch {
            # PowerShell wraps .NET constructor/static-method failures in
            # MethodInvocationException; unwrap to classify the real error.
            $inner = $_.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            $isAccessFailure = ($inner -is [System.UnauthorizedAccessException]) -or ($inner -is [System.Security.SecurityException])
            if ($isAccessFailure) {
                Write-Warning ("Cannot create the cross-session lock file '" + $lockPath + "' (read-only location or insufficient rights). Falling back to the per-session mutex only; an operation from another Windows session is NOT coordinated.")
                return @{ Locked = $false; Path = $lockPath; Stream = $null }
            }
            if ((Get-Date) -ge $deadline) {
                throw ("Another SizeScoreMod operation is already running: the cross-session lock '" + $lockPath + "' is held by another process (possibly another Windows session or a build/packaging run). Wait for it to finish and retry.")
            }
            Start-Sleep -Milliseconds 250
        }
    }
    try {
        $info = [Text.Encoding]::UTF8.GetBytes("pid=" + $PID + " started=" + (Get-Date).ToString("o") + "`n")
        $stream.SetLength(0)
        $stream.Write($info, 0, $info.Length)
        $stream.Flush()
    } catch {
        # Informational only; the exclusive open already serialised the writers.
    }
    return @{ Locked = $true; Path = $lockPath; Stream = $stream }
}

function Exit-SizeScoreCrossSessionLock {
    param($Lock)
    if ($null -eq $Lock) { return }
    if ($null -ne $Lock.Stream) {
        try { $Lock.Stream.Dispose() } catch { }
    }
    # Keep the lock file: it contains only pid/timestamp and removing it would
    # race a process that is about to open it.
}

# AUDIT-01/AUDIT-02: recover state left by an interrupted swap or by an old
# interrupted write probe, without destroying independent user data.
#  - Exactly one complete installation copy -> restore it to the target.
#  - Exactly one leftover Scripts\config.lua -> expose it for the caller to
#    preserve (install: as the user config; uninstall: as the .config.lua.bak).
#  - Anything ambiguous -> abort BEFORE any deletion and print exact paths.
# Recovery directories are NEVER deleted here: leftovers that may hold user data
# are preserved and their exact paths are printed.
function Resolve-SizeScoreInterruptedState {
    param(
        [string]$ModsDir,
        [string]$TargetModDir
    )
    $result = @{
        RestoredFrom = $null
        ConfigSource = $null
        ConfigSourceDir = $null
        PreservedPaths = New-Object System.Collections.Generic.List[string]
    }

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($dir in @(Get-TransactionDirectories -ModsDir $ModsDir -NameLike ".SizeScoreMod.backup.*")) {
        [void]$candidates.Add(@{ Dir = $dir; Kind = "transaction backup" })
    }
    foreach ($dir in @(Get-TransactionDirectories -ModsDir $ModsDir -NameLike ".SizeScoreMod.renamecheck.*")) {
        [void]$candidates.Add(@{ Dir = $dir; Kind = "write-probe recovery directory" })
    }
    if ($candidates.Count -eq 0) { return $result }

    $targetExists = Test-Path -LiteralPath $TargetModDir -PathType Container
    $complete = New-Object System.Collections.Generic.List[object]
    foreach ($candidate in $candidates) {
        if (Test-IsSizeScoreInstallTree -Path $candidate.Dir.FullName) {
            [void]$complete.Add($candidate)
        }
    }

    if ($targetExists) {
        # A live installation exists; every leftover is an independent copy that
        # may hold user data. Preserve it and report the exact path.
        foreach ($candidate in $candidates) {
            [void]$result.PreservedPaths.Add($candidate.Kind + ": " + $candidate.Dir.FullName)
        }
        return $result
    }

    if ($complete.Count -gt 1) {
        $paths = (@($complete | ForEach-Object { $_.Dir.FullName })) -join "`n  "
        throw ("SizeScoreMod is not installed at '" + $TargetModDir + "', and " + $complete.Count + " complete installation copies were found. Refusing to guess which one to restore; nothing was deleted. The only copy of a user config.lua may be in any of them. Recovery paths:`n  " + $paths)
    }

    if ($complete.Count -eq 1) {
        $sourceDir = $complete[0].Dir.FullName
        Write-Host ("WARNING: SizeScoreMod target is missing; found a " + $complete[0].Kind + ": '" + $sourceDir + "'")
        try {
            # AUDIT-14: literal path on every transaction/reservation move.
            Move-Item -LiteralPath $sourceDir -Destination $TargetModDir -Force -ErrorAction Stop
        } catch {
            throw ("Could not restore the previous installation from '" + $sourceDir + "' to '" + $TargetModDir + "': " + $_.Exception.Message + ". Nothing else was deleted; the copy is preserved.")
        }
        Write-Host ("Restored previous installation from interrupted update: '" + $sourceDir + "'")
        $result.RestoredFrom = $sourceDir
        foreach ($candidate in $candidates) {
            if ($candidate.Dir.FullName -eq $sourceDir) { continue }
            [void]$result.PreservedPaths.Add($candidate.Kind + ": " + $candidate.Dir.FullName)
        }
        return $result
    }

    # No complete installation: the best recoverable user data is a config.lua.
    $configCandidates = New-Object System.Collections.Generic.List[object]
    foreach ($candidate in $candidates) {
        $configPath = Join-Path $candidate.Dir.FullName "Scripts\config.lua"
        if (Test-Path -LiteralPath $configPath -PathType Leaf) {
            [void]$configCandidates.Add(@{ Dir = $candidate.Dir; Config = $configPath; Kind = $candidate.Kind })
        }
    }
    if ($configCandidates.Count -gt 1) {
        $paths = (@($configCandidates | ForEach-Object { $_.Dir.FullName })) -join "`n  "
        throw ("SizeScoreMod is not installed at '" + $TargetModDir + "', and " + $configCandidates.Count + " leftover recovery directories contain a Scripts\config.lua. Refusing to choose which user settings to keep; nothing was deleted. Recovery paths:`n  " + $paths)
    }
    if ($configCandidates.Count -eq 1) {
        $result.ConfigSource = $configCandidates[0].Config
        $result.ConfigSourceDir = $configCandidates[0].Dir.FullName
        Write-Host ("WARNING: Recovered user config.lua from interrupted update: '" + $configCandidates[0].Dir.FullName + "' (" + $configCandidates[0].Kind + ")")
    }
    foreach ($candidate in $candidates) {
        [void]$result.PreservedPaths.Add($candidate.Kind + ": " + $candidate.Dir.FullName)
    }
    return $result
}

function Remove-TransactionDirectory {
    param([string]$Path)
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        Write-Host ("Removed leftover transaction directory: " + $Path)
        return $true
    } catch {
        Write-Warning ("Could not remove leftover transaction directory '" + $Path + "': " + $_.Exception.Message + ". Delete it manually.")
        return $false
    }
}

# NIT-5: never overwrite a previously preserved user config - rotate it.
function Get-RotatedBackupPath {
    param([string]$Path)
    $stamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    $candidate = $Path + "." + $stamp
    $suffix = 1
    while (Test-Path -LiteralPath $candidate) {
        $candidate = $Path + "." + $stamp + "." + $suffix
        $suffix++
    }
    return $candidate
}

# Copies a user config.lua into the .config.lua.bak next to the Mods directory,
# rotating any previous backup first. Returns @{ Saved = <bool>; Error = <string> }.
function Save-SizeScoreUserConfigBackup {
    param(
        [string]$ConfigSourcePath,
        [string]$ConfigBackupPath,
        [string]$Description
    )
    if (Test-Path -LiteralPath $ConfigBackupPath -PathType Leaf) {
        $rotatedPath = Get-RotatedBackupPath -Path $ConfigBackupPath
        try {
            Move-Item -LiteralPath $ConfigBackupPath -Destination $rotatedPath -Force -ErrorAction Stop
            Write-Host ("Rotated previous config backup to: " + $rotatedPath)
        } catch {
            return @{ Saved = $false; Error = ("Could not rotate the previous config backup '" + $ConfigBackupPath + "' to '" + $rotatedPath + "': " + $_.Exception.Message) }
        }
    }
    try {
        Copy-Item -LiteralPath $ConfigSourcePath -Destination $ConfigBackupPath -Force -ErrorAction Stop
    } catch {
        return @{ Saved = $false; Error = ("Could not back up the " + $Description + " '" + $ConfigSourcePath + "' to '" + $ConfigBackupPath + "': " + $_.Exception.Message) }
    }
    Write-Host ("Backed up " + $Description + " to: " + $ConfigBackupPath)
    return @{ Saved = $true; Error = $null }
}

# ---------------------------------------------------------------------------
# -Uninstall
# ---------------------------------------------------------------------------

function Invoke-SizeScoreUninstallOperation {
    param(
        [string]$RequestedGameDir,
        [bool]$WantKeepConfig
    )

    # HIGH-6: resolve the game directory and prove it is a MECCHA CHAMELEON
    # installation BEFORE any Delete.
    $gameInfo = Assert-GameDirIdentity -RequestedGameDir $RequestedGameDir
    $ue4ssModsDir = $gameInfo.ModsDir
    $targetModDir = Join-Path $ue4ssModsDir "SizeScoreMod"

    # Scoped to the resolved target installation (a same-named game from a
    # different directory does not block this uninstall).
    Assert-GameNotRunning -GameDir $gameInfo.GameDir

    if (-not (Test-Path -LiteralPath $ue4ssModsDir -PathType Container)) {
        Write-Host "UE4SS Mods directory not found: $ue4ssModsDir"
        Write-Host "SizeScoreMod is not installed (nothing to uninstall)."
        return 0
    }

    $configBackupPath = Join-Path $ue4ssModsDir "SizeScoreMod.config.lua.bak"
    $createdConfigBackup = $null
    $runtimeFileCount = 0
    $runtimeDir = Join-Path $targetModDir "runtime"

    # AUDIT-01/AUDIT-02: a leftover .SizeScoreMod.backup.* tree can be the only
    # copy of an installation, and a legacy .SizeScoreMod.renamecheck.* tree can
    # hold the only user config.lua after an interrupted write probe. An
    # unambiguous installation is restored; an ambiguous one aborts with exact
    # paths BEFORE any deletion; every leftover is preserved and reported.
    $recovery = Resolve-SizeScoreInterruptedState -ModsDir $ue4ssModsDir -TargetModDir $targetModDir
    foreach ($preservedPath in $recovery.PreservedPaths) {
        Write-Host ("Preserved leftover recovery data (may contain user settings): " + $preservedPath)
    }

    if (-not (Test-Path -LiteralPath $targetModDir -PathType Container)) {
        # AUDIT-01: even without an installation, a recovered custom config.lua
        # must stay available to the user.
        if ($null -ne $recovery.ConfigSource) {
            if (-not $WantKeepConfig) {
                Write-Host "WARNING: -KeepConfig:`$false specified; discarding the recovered user Scripts\config.lua WITHOUT a backup."
            } else {
                $saveResult = Save-SizeScoreUserConfigBackup -ConfigSourcePath $recovery.ConfigSource -ConfigBackupPath $configBackupPath -Description "recovered user config"
                if (-not $saveResult.Saved) {
                    throw ($saveResult.Error + ". Nothing was deleted.")
                }
                $createdConfigBackup = $configBackupPath
            }
        }
        Write-Host "SizeScoreMod is not installed at $targetModDir"
    } else {
        # AUDIT-03: validate ownership BEFORE deleting anything. A folder that
        # merely has the right name is never removed.
        Assert-SizeScoreTreeOwnership -Path $targetModDir -Operation "uninstall"

        $targetConfigPath = Join-Path $targetModDir "Scripts\config.lua"
        if (Test-Path -LiteralPath $targetConfigPath -PathType Leaf) {
            $shippedTemplatePath = Join-Path $SizeScoreScriptRoot "Mod\SizeScoreMod\Scripts\config.lua"
            $configIsCustom = $true
            if (Test-Path -LiteralPath $shippedTemplatePath -PathType Leaf) {
                $configIsCustom = ((Get-NormalizedTextFile -Path $targetConfigPath) -cne (Get-NormalizedTextFile -Path $shippedTemplatePath))
            }
            if (-not $WantKeepConfig) {
                Write-Host "WARNING: -KeepConfig:`$false specified; deleting the user Scripts\config.lua WITHOUT a backup."
            } elseif ($configIsCustom) {
                $saveResult = Save-SizeScoreUserConfigBackup -ConfigSourcePath $targetConfigPath -ConfigBackupPath $configBackupPath -Description "user config"
                if (-not $saveResult.Saved) {
                    throw ($saveResult.Error + ". The mod folder was NOT removed.")
                }
                $createdConfigBackup = $configBackupPath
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
    }

    # .staging.* / .probe.* trees are disposable and may be removed. A
    # .backup.* or .renamecheck.* tree might hold the only copy of user data:
    # AUDIT-01/AUDIT-02 forbid deleting them automatically; they are preserved
    # and reported instead.
    $leftoverFailures = @()
    foreach ($stagingLeftover in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.staging.*")) {
        if (-not (Remove-TransactionDirectory -Path $stagingLeftover.FullName)) {
            $leftoverFailures += $stagingLeftover.FullName
        }
    }
    foreach ($probeLeftover in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.probe.*")) {
        if (-not (Remove-TransactionDirectory -Path $probeLeftover.FullName)) {
            $leftoverFailures += $probeLeftover.FullName
        }
    }
    foreach ($staleProbe in @(Get-ChildItem -LiteralPath $ue4ssModsDir -File -Force -Filter ".SizeScoreMod.writecheck.*" -ErrorAction SilentlyContinue)) {
        try { Remove-Item -LiteralPath $staleProbe.FullName -Force -ErrorAction Stop } catch { }
    }
    foreach ($leftoverBackup in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.backup.*")) {
        Write-Host ("Preserved transaction backup (may contain user data; delete it manually when no longer needed): " + $leftoverBackup.FullName)
    }
    foreach ($leftoverRename in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.renamecheck.*")) {
        Write-Host ("Preserved write-probe recovery directory (may contain user data; delete it manually when no longer needed): " + $leftoverRename.FullName)
    }

    if ($leftoverFailures.Count -gt 0) {
        throw ("Uninstall finished, but leftover transaction directories could not be removed. Delete them manually:`n" + ($leftoverFailures -join "`n"))
    }
    return 0
}

# ---------------------------------------------------------------------------
# Install / upgrade
# ---------------------------------------------------------------------------

function Invoke-SizeScoreInstallOperation {
    param(
        [string]$RequestedGameDir,
        [bool]$WantBuildNative,
        [bool]$WantNoBuild
    )

    # Scoped to the requested target installation: the process NAME alone does
    # not identify which installation is running.
    Assert-GameNotRunning -GameDir $RequestedGameDir

    # L13/AUDIT-22: verify game identity (real game EXE + expected layout) and
    # real UE4SS v4 (DLL + exact allowlisted FileVersion + PE loader proxy +
    # Mods dir) before building, staging, or writing anything.
    $ue4ssInfo = Assert-Ue4ssInstalled -GameDir $RequestedGameDir
    $ue4ssModsDir = $ue4ssInfo.ModsDir
    $targetModDir = Join-Path $ue4ssModsDir "SizeScoreMod"

    # AUDIT-03: validate ownership of an existing SizeScoreMod tree BEFORE any
    # probe, move or delete. An unrecognised folder is never touched.
    Assert-SizeScoreTreeOwnership -Path $targetModDir -Operation "upgrade"

    # AUDIT-01: disposable-directory writability probe (never a rename/move of
    # the live installation).
    Assert-ModsDirWritable -ModsDir $ue4ssModsDir

    $sourceModDir = Join-Path $SizeScoreScriptRoot "Mod\SizeScoreMod"
    $buildBat = Join-Path $SizeScoreScriptRoot "native\build.bat"
    $nativeCppPath = Join-Path $SizeScoreScriptRoot "native\SizeScoreHook.cpp"

    # --- AUDIT-01/AUDIT-02: interrupted-update / legacy-probe recovery -------
    # An interrupted swap leaves the only copy of the previous installation in a
    # .SizeScoreMod.backup.* tree; an interrupted write probe (older installer)
    # could leave it (or the only config.lua) in a .SizeScoreMod.renamecheck.*
    # tree. Restore the unambiguous installation, abort on ambiguity, and
    # preserve everything that may hold user data while printing exact paths.
    foreach ($stagingLeftover in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.staging.*")) {
        [void](Remove-TransactionDirectory -Path $stagingLeftover.FullName)
    }
    # AUDIT-01: .probe.* (.SizeScoreMod.probe.*) and the legacy .writecheck.*
    # files are disposable permission probes, never user data.
    foreach ($probeLeftover in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.probe.*")) {
        [void](Remove-TransactionDirectory -Path $probeLeftover.FullName)
    }
    foreach ($staleProbe in @(Get-ChildItem -LiteralPath $ue4ssModsDir -File -Force -Filter ".SizeScoreMod.writecheck.*" -ErrorAction SilentlyContinue)) {
        try { Remove-Item -LiteralPath $staleProbe.FullName -Force -ErrorAction Stop } catch { }
    }
    $recovery = Resolve-SizeScoreInterruptedState -ModsDir $ue4ssModsDir -TargetModDir $targetModDir
    foreach ($preservedPath in $recovery.PreservedPaths) {
        Write-Host ("Preserved leftover recovery data (may contain user settings): " + $preservedPath)
    }
    $recoveredConfigPath = $null
    if ($null -ne $recovery.ConfigSource) {
        $recoveredConfigPath = Join-Path ([IO.Path]::GetTempPath()) ("SizeScoreMod_recovered_config_" + [guid]::NewGuid().ToString("N") + ".lua")
        Copy-Item -LiteralPath $recovery.ConfigSource -Destination $recoveredConfigPath -Force -ErrorAction Stop
    }
    if (Test-Path -LiteralPath $targetModDir -PathType Container) {
        # A restored (or still present) installation must be owned by the mod.
        Assert-SizeScoreTreeOwnership -Path $targetModDir -Operation "upgrade"
    }

    $dllPath = Join-Path $sourceModDir "bin\SizeScoreHook.dll"
    $manifestPath = Join-Path $sourceModDir "bin\SizeScoreHook.sha256"
    $hasNativeSource = Test-Path -LiteralPath $nativeCppPath -PathType Leaf
    $hasBuildScript = Test-Path -LiteralPath $buildBat -PathType Leaf
    if (-not $hasNativeSource -or -not $hasBuildScript) {
        throw ("Cannot verify the native artifacts: '" + $nativeCppPath + "' and/or '" + $buildBat + "' are missing next to this installer. The DLL hash, the normalized C++ source hash and the normalized build-script hash must all be verifiable before installing.")
    }
    $expectedSourceHash = Get-NormalizedSourceSha256 -Path $nativeCppPath
    $expectedBuildScriptHash = Get-NormalizedSourceSha256 -Path $buildBat

    $dllPresent = Test-Path -LiteralPath $dllPath -PathType Leaf
    $dllFresh = $false
    if ($dllPresent) {
        # AUDIT-21: (a) DLL hash, (b) normalized C++ source hash and (c)
        # normalized build.bat hash against the manifest, AND the source /
        # build-script fingerprints embedded in the DLL itself.
        $dllFresh = Test-DllArtifactIntegrity -ManifestPath $manifestPath -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash -ExpectedBuildScriptHash $expectedBuildScriptHash
    }

    if ($WantBuildNative -or -not $dllFresh) {
        if ($WantNoBuild) {
            throw "SizeScoreHook.dll is missing, stale, or failed artifact verification (dll_sha256, normalized source_sha256, normalized build_script_sha256 and the DLL-embedded source/build fingerprints are all checked). Rebuild via .\native\build.bat or rerun without -NoBuild."
        }
        if (-not $WantBuildNative) {
            Write-Host "SizeScoreHook.dll is missing or stale; rebuilding from native/SizeScoreHook.cpp..."
        } else {
            Write-Host "Building SizeScoreHook.dll..."
        }
        # MED-3: invoke the batch file directly; cmd /c re-parses the path and
        # executes the part after '&', '|' or '^' as a separate command.
        # Pipe stdout to the host so the compiler log is shown to the user but
        # does not leak into this function's return value (the main body returns
        # an exit code to its caller).
        & $buildBat | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "Native DLL build failed with exit code $LASTEXITCODE"
        }
        # The build rewrote the artifacts: recompute the expected fingerprints.
        $expectedSourceHash = Get-NormalizedSourceSha256 -Path $nativeCppPath
        $expectedBuildScriptHash = Get-NormalizedSourceSha256 -Path $buildBat
    }

    # Mandatory post-build / pre-stage integrity verification (AUDIT-21).
    if (-not (Test-Path -LiteralPath $dllPath -PathType Leaf)) {
        throw "Missing native DLL at $dllPath"
    }
    if (-not (Test-DllArtifactIntegrity -ManifestPath $manifestPath -DllPath $dllPath -ExpectedSourceHash $expectedSourceHash -ExpectedBuildScriptHash $expectedBuildScriptHash)) {
        throw ("DLL artifact verification failed for '" + $dllPath + "': dll_sha256, the normalized native source_sha256, the normalized build_script_sha256 and both DLL-embedded fingerprints are required and must match.")
    }
    Write-Host ("DLL artifact verified: dll_sha256, normalized source_sha256 (" + $nativeCppPath + "), normalized build_script_sha256 (" + $buildBat + ") and both DLL-embedded fingerprints.")

    # LOW-16: no Authenticode check. The release DLL is not code-signed, so
    # Get-AuthenticodeSignature could only report NotSigned; integrity is proven
    # by the SHA-256 manifests above. A note for -Verbose runs:
    Write-Verbose "Authenticode signature check intentionally skipped: the release DLL is unsigned and integrity is covered by the SHA-256 manifest."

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

    # Preserve the user's Scripts\config.lua (from the live installation, or
    # recovered from an interrupted update above).
    $targetConfigPath = Join-Path $targetModDir "Scripts\config.lua"
    $preservedConfigSource = $null
    if (Test-Path -LiteralPath $targetConfigPath -PathType Leaf) {
        $preservedConfigSource = $targetConfigPath
    } elseif ($null -ne $recoveredConfigPath -and (Test-Path -LiteralPath $recoveredConfigPath -PathType Leaf)) {
        $preservedConfigSource = $recoveredConfigPath
    }
    $preservedConfig = $null
    $preservedConfigText = $null
    if ($null -ne $preservedConfigSource) {
        $preservedConfig = Join-Path ([IO.Path]::GetTempPath()) ("SizeScoreMod_config_" + [guid]::NewGuid().ToString("N") + ".lua")
        # MED-2: -LiteralPath; then prove the copy exists before reading it back.
        Copy-Item -LiteralPath $preservedConfigSource -Destination $preservedConfig -Force -ErrorAction Stop
        if (-not (Test-Path -LiteralPath $preservedConfig -PathType Leaf)) {
            throw ("Could not create a temporary copy of the preserved user config from '" + $preservedConfigSource + "'.")
        }
        $preservedConfigText = Get-NormalizedTextFile -Path $preservedConfig
    }

    $txGuid = [guid]::NewGuid().ToString("N")
    $stagingDir = Join-Path $ue4ssModsDir (".SizeScoreMod.staging." + $txGuid)
    $backupDir = Join-Path $ue4ssModsDir (".SizeScoreMod.backup." + $txGuid)
    $movedExistingToBackup = $false
    $movedStagingToTarget = $false
    # AUDIT-29: capture the verified DLL bytes/hashes NOW; the staging copy must
    # match this snapshot byte-for-byte before the swap is committed.
    $expectedDllHash = Get-RawFileSha256 -Path $dllPath
    $stagedFileHashes = @{}
    $installFailureMessage = $null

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
        [void](New-Item -ItemType Directory -Path (Join-Path $stagingDir "Scripts") -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $stagingDir "bin") -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $stagingDir "runtime") -Force)
        [IO.File]::WriteAllText((Join-Path $stagingDir $TransactionMarkerName), $txGuid)

        Copy-Item -LiteralPath (Join-Path $sourceModDir "enabled.txt") -Destination (Join-Path $stagingDir "enabled.txt") -Force
        # AUDIT-15: copy ONLY the explicitly supported distributable scripts. Iterating
        # every file in Scripts shipped hidden files, .bak backups and local experiments
        # (for example debug.lua or config.lua.bak) into the game folder. The
        # Thunderstore build already uses a strict whitelist; the installer must match it.
        # The user's own config.lua is not taken from here: it is preserved separately
        # from the live installation below and substituted into staging afterwards.
        $sourceScriptsDir = Join-Path $sourceModDir "Scripts"
        $distributableScripts = @(
            "main.lua",
            "size_math.lua",
            "config_defaults.lua",
            "config.lua"
        )
        foreach ($scriptName in $distributableScripts) {
            $sourceScriptFile = Join-Path $sourceScriptsDir $scriptName
            if (-not (Test-Path -LiteralPath $sourceScriptFile -PathType Leaf)) {
                throw "Source mod file missing: $sourceScriptFile"
            }
            Copy-Item -LiteralPath $sourceScriptFile -Destination (Join-Path (Join-Path $stagingDir "Scripts") $scriptName) -Force -ErrorAction Stop
        }
        Write-Verbose ("Staged only the supported scripts: " + ($distributableScripts -join ", "))
        # Copy only the shipped native artifacts (never debug leftovers such as
        # .ilk/.pdb that an MSVC build may leave in Mod\SizeScoreMod\bin).
        foreach ($rel in @("bin\SizeScoreHook.dll", "bin\SizeScoreHook.sha256")) {
            Copy-Item -LiteralPath (Join-Path $sourceModDir $rel) -Destination (Join-Path $stagingDir $rel) -Force
        }

        # Validate the staged template BEFORE substituting the preserved user
        # config: an empty user config.lua is legal (MED-25), so emptiness of
        # Scripts\config.lua is checked on the shipped template only.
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
        # AUDIT-29: the staging tree is the immutable per-operation snapshot of
        # the verified inputs. Re-verify it here; a concurrent build/package run
        # that changed bin\ between verification and the copy fails at this point
        # with the previous installation completely untouched.
        if ((Get-RawFileSha256 -Path $stagedDll) -ne $expectedDllHash) {
            throw "The verified SizeScoreHook.dll changed while it was being copied into staging (concurrent build/package run?). Nothing was installed; retry after the other operation finishes."
        }
        if (-not (Test-DllArtifactIntegrity -ManifestPath (Join-Path $stagingDir "bin\SizeScoreHook.sha256") -DllPath $stagedDll -ExpectedSourceHash $expectedSourceHash -ExpectedBuildScriptHash $expectedBuildScriptHash)) {
            throw "The staged native artifacts failed verification (a concurrent build/package run changed the native sources, the DLL or its manifest during the copy). Nothing was installed; retry after the other operation finishes."
        }

        # Preserve diagnostics from legacy and per-process runtimes. IPC inputs
        # and temporary writes belong to the old process and are never copied.
        $preservedRuntimeCount = 0
        $oldRuntimeDir = Join-Path $targetModDir "runtime"
        if (Test-Path -LiteralPath $oldRuntimeDir -PathType Container) {
            $diagnosticDirs = @((Get-Item -LiteralPath $oldRuntimeDir -Force -ErrorAction Stop))
            if (-not ($diagnosticDirs[0].Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $diagnosticDirs += @(Get-ChildItem -LiteralPath $oldRuntimeDir -Directory -Force -ErrorAction Stop |
                    Where-Object { $_.Name -match '^i_[0-9a-f]{8}$' })
            }
            foreach ($diagnosticDir in $diagnosticDirs) {
                if ($diagnosticDir.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                $relativeDir = "runtime"
                if ($diagnosticDir.FullName -ne $oldRuntimeDir) {
                    $relativeDir = Join-Path $relativeDir $diagnosticDir.Name
                }
                $destination = Join-Path $stagingDir $relativeDir
                foreach ($runtimeName in @("stats.txt", "stats.txt.prev", "status.txt", "status.txt.bak", "status.stage", "trail.txt", "trail.prev.txt")) {
                    $runtimeSource = Join-Path $diagnosticDir.FullName $runtimeName
                    if (-not (Test-Path -LiteralPath $runtimeSource -PathType Leaf)) { continue }
                    $diagnostic = Get-Item -LiteralPath $runtimeSource -Force -ErrorAction Stop
                    if ($diagnostic.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                    New-Item -ItemType Directory -Path $destination -Force -ErrorAction Stop | Out-Null
                    Copy-Item -LiteralPath $diagnostic.FullName -Destination (Join-Path $destination $runtimeName) -Force -ErrorAction Stop
                    $preservedRuntimeCount++
                }
            }
        }
        Write-Host ("Preserved runtime diagnostics: {0} file(s)" -f $preservedRuntimeCount)

        if ($null -ne $preservedConfig) {
            if (-not (Test-Path -LiteralPath $preservedConfig -PathType Leaf)) {
                throw ("Preserved user config copy is missing: '" + $preservedConfig + "'.")
            }
            Copy-Item -LiteralPath $preservedConfig -Destination (Join-Path $stagingDir "Scripts\config.lua") -Force
            if ((Get-NormalizedTextFile -Path (Join-Path $stagingDir "Scripts\config.lua")) -cne $preservedConfigText) {
                throw "Staged copy of the preserved user config.lua does not match the original."
            }
            Write-Host "Preserved existing user config in staged installation."
        }

        # AUDIT-29: freeze the exact bytes of the staged snapshot before the
        # swap; the post-swap checks compare the installed tree against THESE
        # hashes, never against the live repo (which other operations may edit).
        $stagedFileHashes = @{}
        foreach ($rel in $requiredSourceFiles) {
            $stagedFile = Join-Path $stagingDir $rel
            if (-not (Test-Path -LiteralPath $stagedFile -PathType Leaf)) {
                throw "Staged tree missing required file: $rel"
            }
            $stagedFileHashes[$rel] = Get-RawFileSha256 -Path $stagedFile
        }

        # --- swap; exactly two Move-Item calls (tests/run_tests.py counts them)
        # AUDIT-14: EVERY transaction/reservation move uses -LiteralPath so a
        # path containing literal [ ] (or spaces) is never treated as a wildcard.
        if (Test-Path -LiteralPath $targetModDir) {
            Move-Item -LiteralPath $targetModDir -Destination $backupDir -Force -ErrorAction Stop
            $movedExistingToBackup = $true
        }
        if (Test-Path -LiteralPath $targetModDir) {
            throw ("Swap precondition failed: '" + $targetModDir + "' still exists after moving the previous installation to '" + $backupDir + "'.")
        }
        Move-Item -LiteralPath $stagingDir -Destination $targetModDir -Force -ErrorAction Stop
        $movedStagingToTarget = $true

        # --- post-swap checks BEFORE deleting the previous installation -----
        $targetMarkerPath = Join-Path $targetModDir $TransactionMarkerName
        $nestedStagingDirs = @(Get-ChildItem -LiteralPath $targetModDir -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like ".SizeScoreMod.staging.*" })
        if ($nestedStagingDirs.Count -gt 0) {
            # Move-Item into an EXISTING directory nests the source (HIGH-5).
            throw ("Post-swap validation failed: the installed tree contains a nested staging directory (" + (($nestedStagingDirs | ForEach-Object { $_.Name }) -join ", ") + "). The staging tree was moved INSIDE an existing target; refusing to report success.")
        }
        if (-not (Test-Path -LiteralPath $targetMarkerPath -PathType Leaf)) {
            throw "Post-swap validation failed: the transaction marker is missing from the installed tree; refusing to report success."
        }
        $targetMarkerText = ""
        try { $targetMarkerText = (Get-NormalizedTextFile -Path $targetMarkerPath).Trim() } catch { }
        if ($targetMarkerText -cne $txGuid) {
            throw "Post-swap validation failed: the transaction marker does not belong to this installation run; refusing to report success."
        }

        foreach ($rel in $requiredSourceFiles) {
            $finalFile = Join-Path $targetModDir $rel
            if (-not (Test-Path -LiteralPath $finalFile -PathType Leaf)) {
                throw "Post-swap validation failed: missing $finalFile"
            }
            if ($rel -eq "Scripts\config.lua" -and $null -ne $preservedConfig) {
                # The preserved user config replaces the shipped template; it is
                # verified below against the preserved text, not the template hash.
                continue
            }
            if ($null -ne $stagedFileHashes[$rel] -and (Get-RawFileSha256 -Path $finalFile) -ne $stagedFileHashes[$rel]) {
                throw ("Post-swap validation failed: '$rel' does not match the verified staging snapshot (concurrent modification?).")
            }
        }
        $finalDll = Join-Path $targetModDir "bin\SizeScoreHook.dll"
        if ((Get-RawFileSha256 -Path $finalDll) -ne $expectedDllHash) {
            throw "Post-swap validation failed: target DLL SHA-256 does not match the verified source DLL."
        }
        if (-not (Test-DllArtifactIntegrity -ManifestPath (Join-Path $targetModDir "bin\SizeScoreHook.sha256") -DllPath $finalDll -ExpectedSourceHash $expectedSourceHash -ExpectedBuildScriptHash $expectedBuildScriptHash)) {
            throw "Post-swap validation failed: target DLL artifact verification failed."
        }
        # MED-25: gate on the preserved copy existing, not on the truthiness of
        # its text (an empty/whitespace config.lua is still verified); compare
        # case-sensitively so whitespace-only differences are caught.
        if ($null -ne $preservedConfig) {
            if (-not (Test-Path -LiteralPath $targetConfigPath -PathType Leaf)) {
                throw "Post-swap validation failed: the preserved user config.lua is missing from the installed tree."
            }
            if ((Get-NormalizedTextFile -Path $targetConfigPath) -cne $preservedConfigText) {
                throw "Post-swap validation failed: preserved user config.lua was not installed correctly."
            }
        }

        try {
            Remove-Item -LiteralPath $targetMarkerPath -Force -ErrorAction Stop
        } catch {
            Write-Warning ("Installed successfully, but the transaction marker could not be removed: '" + $targetMarkerPath + "'. Delete it manually. Reason: " + $_.Exception.Message)
        }

        # AUDIT-02: retire ONLY the verified backup of this successful
        # transaction (the previous installation was validated by AUDIT-03
        # ownership checks before the swap). Independent / older
        # .SizeScoreMod.backup.* trees may hold user data and are PRESERVED with
        # their exact paths printed; they are never purged automatically.
        if ($movedExistingToBackup -and (Test-Path -LiteralPath $backupDir)) {
            if (Test-IsSizeScoreInstallTree -Path $backupDir) {
                try {
                    Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction Stop
                } catch {
                    Write-Warning ("Installation succeeded, but this transaction's previous-version backup could not be removed: '" + $backupDir + "'. Delete it manually. Reason: " + $_.Exception.Message)
                }
            } else {
                Write-Host ("Preserved the previous transaction backup because it is not a complete installation tree: '" + $backupDir + "'")
            }
        }
        foreach ($leftoverBackup in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.backup.*")) {
            if ($leftoverBackup.FullName -eq $backupDir) { continue }
            Write-Host ("Preserved independent backup (may contain user data; delete it manually when no longer needed): " + $leftoverBackup.FullName)
        }
        foreach ($leftoverRename in @(Get-TransactionDirectories -ModsDir $ue4ssModsDir -NameLike ".SizeScoreMod.renamecheck.*")) {
            Write-Host ("Preserved write-probe recovery directory (may contain user data; delete it manually when no longer needed): " + $leftoverRename.FullName)
        }
    } catch {
        $installError = $_
        $rollbackNotes = @()
        $targetRemovable = $false

        if ($movedStagingToTarget -and (Test-Path -LiteralPath $targetModDir -PathType Container)) {
            # HIGH-5: never delete a target that this run did not install.
            $targetMarkerPath = Join-Path $targetModDir $TransactionMarkerName
            $rollbackMarkerText = ""
            if (Test-Path -LiteralPath $targetMarkerPath -PathType Leaf) {
                try { $rollbackMarkerText = (Get-NormalizedTextFile -Path $targetMarkerPath).Trim() } catch { }
            }
            if ($rollbackMarkerText -ceq $txGuid) {
                $targetRemovable = $true
            }
            if ($targetRemovable) {
                try {
                    Remove-Item -LiteralPath $targetModDir -Recurse -Force -ErrorAction Stop
                } catch {
                    $rollbackNotes += ("could not remove the partial installation '" + $targetModDir + "': " + $_.Exception.Message)
                }
            } else {
                $rollbackNotes += ("refusing to delete '" + $targetModDir + "': it does not carry this installer's transaction marker, so it was not installed by this run")
            }
        }

        if ($movedExistingToBackup -and (Test-Path -LiteralPath $backupDir)) {
            if (-not (Test-Path -LiteralPath $targetModDir)) {
                try {
                    Move-Item -LiteralPath $backupDir -Destination $targetModDir -Force -ErrorAction Stop
                } catch {
                    $rollbackNotes += ("could not restore the previous installation from '" + $backupDir + "' to '" + $targetModDir + "': " + $_.Exception.Message)
                }
            } else {
                $rollbackNotes += ("partial installation at '" + $targetModDir + "' is still present; the complete previous installation is preserved at '" + $backupDir + "'")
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

        if ($movedExistingToBackup) {
            Write-Host ("Rollback complete: previous installation restored to '" + $targetModDir + "'.")
        } else {
            Write-Host "Rollback complete: partial installation removed."
        }
        $installFailureMessage = "Installation failed: " + $installError.Exception.Message
    } finally {
        foreach ($tempConfigPath in @($preservedConfig, $recoveredConfigPath)) {
            if (-not [string]::IsNullOrWhiteSpace($tempConfigPath) -and (Test-Path -LiteralPath $tempConfigPath -PathType Leaf)) {
                try {
                    Remove-Item -LiteralPath $tempConfigPath -Force -ErrorAction Stop
                } catch {
                    Write-Warning ("Could not remove temporary config copy '" + $tempConfigPath + "': " + $_.Exception.Message)
                }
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

    if ($null -ne $installFailureMessage) {
        throw $installFailureMessage
    }

    Write-Host "Installed SizeScoreMod successfully to $targetModDir"
    # AUDIT-22: report EXACTLY what was verified offline and never claim that
    # UE4SS/the proxy is "verified" or proven to load.
    Write-Host ("Game identity checked: '" + $ue4ssInfo.GameExePath + "' is present in the expected UE4SS layout.")
    Write-Host ("UE4SS offline checks passed: FileVersion " + $ue4ssInfo.Version + " is in the allowlist (" + ($SupportedUe4ssVersions -join ", ") + "), loader proxy '" + $ue4ssInfo.Proxy + "' is a PE image ('" + $ue4ssInfo.ProxyPath + "'), and the Mods directory exists.")
    Write-Host "NOTE: the game layout, the UE4SS FileVersion and the proxy PE header were checked OFFLINE. Actual in-game registration and loading of UE4SS/the proxy were NOT tested by the installer and can only be observed at runtime."
    return 0
}

# ---------------------------------------------------------------------------
# Entry point (NIT-6): the body is a function returning an exit code, so
# dot-sourcing the file does not kill the host. When executed normally, the
# wrapper below exits with that code (-File / -Command "& ..." both keep it).
# ---------------------------------------------------------------------------

function Invoke-SizeScoreInstaller {
    param(
        [string]$RequestedGameDir = "",
        [bool]$WantUninstall = $false,
        [bool]$WantBuildNative = $false,
        [bool]$WantNoBuild = $false,
        [bool]$WantKeepConfig = $true
    )

    $ErrorActionPreference = "Stop"

    try {
        # NIT-2: the incompatibility check must run BEFORE the -Uninstall early exit.
        if ($WantBuildNative -and $WantNoBuild) {
            throw "-BuildNative and -NoBuild cannot both be specified."
        }

        $resolvedGameDir = Resolve-SizeScoreGameDir -RequestedDir $RequestedGameDir

        # HIGH-5: one installer/uninstaller at a time per logon session.
        $mutex = New-Object -TypeName System.Threading.Mutex -ArgumentList $false, $SizeScoreMutexName
        $mutexAcquired = $false
        try {
            try {
                $mutexAcquired = $mutex.WaitOne(0)
            } catch [System.Threading.AbandonedMutexException] {
                # The previous process died while holding the mutex; we now own it.
                $mutexAcquired = $true
            }
            if (-not $mutexAcquired) {
                throw ("Another SizeScoreMod installer operation is already running (mutex '" + $SizeScoreMutexName + "'). Wait for it to finish and retry.")
            }

            # AUDIT-29: the named mutex is scoped to this logon session. Also
            # coordinate writers that target the same Mods tree from another
            # Windows session (or a helper process) with a lock file opened with
            # FileShare.None and a bounded retry.
            $crossSessionModsDir = Join-Path $resolvedGameDir "Chameleon\Binaries\Win64\ue4ss\Mods"
            $crossSessionLock = $null
            try {
                if (Test-Path -LiteralPath $crossSessionModsDir -PathType Container) {
                    $crossSessionLock = Enter-SizeScoreCrossSessionLock -ModsDir $crossSessionModsDir
                }
                if ($WantUninstall) {
                    return (Invoke-SizeScoreUninstallOperation -RequestedGameDir $resolvedGameDir -WantKeepConfig $WantKeepConfig)
                }
                return (Invoke-SizeScoreInstallOperation -RequestedGameDir $resolvedGameDir -WantBuildNative $WantBuildNative -WantNoBuild $WantNoBuild)
            } finally {
                Exit-SizeScoreCrossSessionLock -Lock $crossSessionLock
            }
        } finally {
            if ($mutexAcquired) {
                try { $mutex.ReleaseMutex() } catch { }
            }
            try { $mutex.Dispose() } catch { }
        }
    } catch {
        # NIT-6: dot-sourced callers get the reason + exit code instead of the
        # script killing their host; the CLI wrapper below keeps the same output.
        Write-Host ("ERROR: " + $_.Exception.Message)
        return 1
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $sizeScoreExitCode = 0
    try {
        $sizeScoreExitCode = Invoke-SizeScoreInstaller -RequestedGameDir $GameDir `
            -WantUninstall ([bool]$Uninstall) `
            -WantBuildNative ([bool]$BuildNative) `
            -WantNoBuild ([bool]$NoBuild) `
            -WantKeepConfig ([bool]$KeepConfig)
    } catch {
        Write-Host ("ERROR: " + $_.Exception.Message)
        $sizeScoreExitCode = 1
    }
    if ($sizeScoreExitCode -ne 0) {
        # Exit codes do NOT propagate through the call operator: a wrapper script
        # doing `& Install-SizeScoreMod.ps1 ...` would keep going and exit 0.
        # A terminating error does propagate, so callers/tests see a non-zero
        # exit while the actionable reason is already on stdout (above).
        throw ("SizeScoreMod installer failed with exit code " + $sizeScoreExitCode + " (see the message above).")
    }
    exit 0
}
