<#
.SYNOPSIS
    Builds, validates and publishes SizeScoreMod to Thunderstore.

.DESCRIPTION
    Modes (choose at most one):
      (default)     local checks + account check + build + upload validated ZIP
      -Check        LOCAL ONLY: TOML schema, icon, package README, version set,
                    native 3-hash + embedded-marker freshness, whitelist staging,
                    real tcli build in a temporary folder, exact ZIP inventory
                    validation. No token, no network, no upload, no repository
                    writes or deletions.
      -Build        Same local checks; keeps the validated ZIP in
                    thunderstore/build/ (this is the documented local build).
      -CheckAccount Account only (network): validates the token and team.

    Security: the service-account token is NEVER placed on a command line by
    default. It is resolved in this order and only ever printed as "where it came
    from", never as a value:
      1. $env:SIZESCORE_TSTORE_TOKEN
      2. $env:THUNDERSTORE_TOKEN
      3. $env:TCLI_AUTH_TOKEN
      4. user environment variable THUNDERSTORE_TOKEN (registry)
      5. machine environment variable THUNDERSTORE_TOKEN
      6. -PromptForToken (hidden Read-Host prompt, never in argv/history)
    The token is handed to tcli through the TCLI_AUTH_TOKEN environment variable
    of the child process. -Token exists only for the legacy insecure fallback and
    is refused unless -AllowTokenArgv is passed explicitly.

    Release package (findings 19/20): the package is built from an explicit
    staged release whitelist, never from the whole Mod/SizeScoreMod tree. The
    template Scripts/config.lua is required; runtime/ diagnostics, local scripts,
    build byproducts and any other file cannot enter the ZIP. The final ZIP
    inventory is compared byte-for-byte against the whitelist and the tcli
    manifest.json is validated before anything is uploaded.

    Freshness (finding 21): dll_sha256, source_sha256 and build_script_sha256 in
    Mod/SizeScoreMod/bin/SizeScoreHook.sha256 are compared against the raw DLL,
    the normalized native source and the normalized build script, AND both hash
    markers embedded in the DLL plus the embedded SIZESCORE_MOD_VERSION are
    compared with the expected values. Normalization contract (shared with the
    installer and build.bat): strip a leading U+FEFF BOM, fold CRLF/CR to LF,
    encode UTF-8 without BOM, SHA-256 as lowercase hex.

    Version (finding 33): native/build.bat SIZESCORE_MOD_VERSION is the single
    source of truth and must equal thunderstore.toml versionNumber, size_math.lua
    M.VERSION, the newest CHANGELOG.md release heading (mandatory - a missing
    heading is an error), tests/run_tests.py EXPECTED_VERSION and the
    SIZESCORE_MOD_VERSION marker embedded in the DLL.

    Concurrency (finding 29): the package build (and publish) holds
    native/build/.sizescore-build.lock with FileShare.None and a bounded retry
    (SIZESCORE_LOCK_TIMEOUT_SEC, default 120), so a concurrent native build
    cannot change the release pair mid-copy. All build inputs are copied into an
    immutable temporary staging folder before hashing/building.

    Usage:
      .\thunderstore\publish.ps1 -Check              # verify locally, publish nothing
      .\thunderstore\publish.ps1 -Build              # local build, keep validated ZIP
      .\thunderstore\publish.ps1 -CheckAccount       # token/team check only
      .\thunderstore\publish.ps1                     # full publish
      .\thunderstore\publish.ps1 -PromptForToken     # ask for the token securely
#>
param(
    [string]$Token,
    [switch]$AllowTokenArgv,
    [switch]$PromptForToken,
    [switch]$Check,
    [switch]$Build,
    [switch]$CheckAccount
)

$ErrorActionPreference = 'Stop'

# Captured at script level so dot-sourcing works from any directory.
$PublishScriptRoot = $PSScriptRoot
if (-not [string]::IsNullOrWhiteSpace($MyInvocation.MyCommand.Path)) {
    $PublishScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}

# ---------------------------------------------------------------------------
# Release contract constants (findings 19/20/21/33).
# ---------------------------------------------------------------------------
$script:ReleasePayloadRelativePaths = @(
    'enabled.txt',
    'Scripts\config.lua',
    'Scripts\config_defaults.lua',
    'Scripts\main.lua',
    'Scripts\size_math.lua',
    'bin\SizeScoreHook.dll',
    'bin\SizeScoreHook.sha256'
)
$script:PackageSupportFilePlan = @(
    @{ Relative = 'thunderstore\icon.png'; Target = 'icon.png' },
    @{ Relative = 'thunderstore\README.md'; Target = 'README.md' }
)
$script:BuildLockRelativePath = 'native\build\.sizescore-build.lock'
$script:RequiredDependency = 'Thunderstore-MecchaChameleon_UE4SS'
$script:NormalizationContract = 'strip leading U+FEFF, CRLF/CR -> LF, UTF-8 without BOM, SHA-256 lowercase hex'

# ---------------------------------------------------------------------------
# Hashing helpers. The normalization contract must stay byte-identical to
# native/build.bat and Install-SizeScoreMod.ps1.
# ---------------------------------------------------------------------------
function Get-NormalizedTextFile {
    param([string]$Path)
    $text = [IO.File]::ReadAllText($Path)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) {
        $text = $text.Substring(1)
    }
    return ($text -replace '\r\n?', [string][char]10)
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
    return (Get-BytesSha256 -Bytes $bytes)
}

function Get-BytesSha256 {
    param([byte[]]$Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Tolerant TOML readers (the file is small; tcli's schema is checked explicitly).
# ---------------------------------------------------------------------------
function Get-TomlScalarValue {
    param(
        [string]$Toml,
        [string]$Key
    )
    $pattern = '(?m)^\s*' + [regex]::Escape($Key) + '\s*=\s*([^\r\n#]*)'
    $m = [regex]::Match($Toml, $pattern)
    if (-not $m.Success) { return $null }
    $value = $m.Groups[1].Value.Trim()
    if ($value.Length -ge 2) {
        $startsWithDouble = $value.StartsWith('"')
        $endsWithDouble = $value.EndsWith('"')
        $startsWithSingle = $value.StartsWith("'")
        $endsWithSingle = $value.EndsWith("'")
        if (($startsWithDouble -and $endsWithDouble) -or ($startsWithSingle -and $endsWithSingle)) {
            $value = $value.Substring(1, $value.Length - 2)
        }
    }
    return $value.Trim()
}

function Get-TomlArrayValues {
    param(
        [string]$Toml,
        [string]$Key
    )
    $pattern = '(?s)(?m)^\s*' + [regex]::Escape($Key) + '\s*=\s*\[(.*?)\]'
    $m = [regex]::Match($Toml, $pattern)
    if (-not $m.Success) { return @() }
    $values = @()
    foreach ($quoted in [regex]::Matches($m.Groups[1].Value, '"([^"]*)"')) {
        $values += $quoted.Groups[1].Value
    }
    if ($values.Count -eq 0) {
        foreach ($part in ($m.Groups[1].Value -split ',')) {
            $trimmed = $part.Trim()
            if ($trimmed) { $values += $trimmed.Trim("'").Trim('"') }
        }
    }
    return $values
}

function Get-TomlSectionBody {
    param(
        [string]$Toml,
        [string]$Header
    )
    $pattern = '(?ms)^\s*\[' + [regex]::Escape($Header) + '\]\s*\r?\n(.*?)(?=^\s*\[|\z)'
    $m = [regex]::Match($Toml, $pattern)
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

function Get-TomlTableArrayBodies {
    param(
        [string]$Toml,
        [string]$Header
    )
    $pattern = '(?ms)^\s*\[\[' + [regex]::Escape($Header) + '\]\]\s*\r?\n(.*?)(?=^\s*\[|\z)'
    $bodies = @()
    foreach ($m in [regex]::Matches($Toml, $pattern)) {
        $bodies += $m.Groups[1].Value
    }
    return $bodies
}

function ConvertTo-TomlQuotedString {
    param([string]$Value)
    if ($null -eq $Value) { throw 'Internal error: TOML string value is null.' }
    if ($Value -match '[\r\n]') { throw ('TOML value contains a newline: ' + $Value) }
    return ('"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"')
}

# ---------------------------------------------------------------------------
# Native artifact freshness (finding 21): all three hashes AND all three
# markers embedded in the DLL must match the current files and the version.
# ---------------------------------------------------------------------------
function Read-ManifestFields {
    param([string]$ManifestPath)
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        throw ("Missing DLL manifest '" + $ManifestPath + "'. Run native\build.bat to produce the release pair.")
    }
    $kv = @{}
    foreach ($line in (Get-Content -LiteralPath $ManifestPath -ErrorAction Stop)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^([^=]+)=(.+)$') {
            $kv[$matches[1].Trim()] = $matches[2].Trim().ToLowerInvariant()
        }
    }
    foreach ($key in @('dll_sha256', 'source_sha256', 'build_script_sha256')) {
        if (-not $kv.ContainsKey($key)) {
            throw ("DLL manifest '" + $ManifestPath + "' has no " + $key + " field. Run native\build.bat.")
        }
        if ($kv[$key] -notmatch '^[0-9a-f]{64}$') {
            throw ("DLL manifest '" + $ManifestPath + "' has an invalid " + $key + " value '" + $kv[$key] + "'.")
        }
    }
    return $kv
}

function Test-DllEmbeddedMarker {
    param(
        [string]$DllAscii,
        [string]$Marker
    )
    return $DllAscii.Contains($Marker)
}

function Assert-NativeArtifactsFresh {
    param([string]$RepoRoot)

    $modRoot = Join-Path $RepoRoot 'Mod\SizeScoreMod'
    $dllPath = Join-Path $modRoot 'bin\SizeScoreHook.dll'
    $manifestPath = Join-Path $modRoot 'bin\SizeScoreHook.sha256'
    $sourcePath = Join-Path $RepoRoot 'native\SizeScoreHook.cpp'
    $buildScriptPath = Join-Path $RepoRoot 'native\build.bat'

    foreach ($required in @($dllPath, $manifestPath, $sourcePath, $buildScriptPath)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw ("Missing release input '" + $required + "'. Run native\build.bat to produce the DLL and its manifest, then retry.")
        }
    }

    $kv = Read-ManifestFields -ManifestPath $manifestPath

    $actualDllHash = Get-RawFileSha256 -Path $dllPath
    if ($kv['dll_sha256'] -ne $actualDllHash) {
        throw ("Stale native artifacts: dll_sha256 in '" + $manifestPath + "' does not match '" + $dllPath + "' (manifest='" + $kv['dll_sha256'] + "', actual='" + $actualDllHash + "'). Run native\build.bat to rebuild the DLL and manifest, then retry.")
    }

    $actualSourceHash = Get-NormalizedSourceSha256 -Path $sourcePath
    if ($kv['source_sha256'] -ne $actualSourceHash) {
        throw ("Stale native artifacts: source_sha256 in '" + $manifestPath + "' does not match native\SizeScoreHook.cpp (manifest='" + $kv['source_sha256'] + "', actual='" + $actualSourceHash + "'). Run native\build.bat, do not publish a stale binary.")
    }

    $actualBuildScriptHash = Get-NormalizedSourceSha256 -Path $buildScriptPath
    if ($kv['build_script_sha256'] -ne $actualBuildScriptHash) {
        throw ("Stale native artifacts: build_script_sha256 in '" + $manifestPath + "' does not match native\build.bat (manifest='" + $kv['build_script_sha256'] + "', actual='" + $actualBuildScriptHash + "'). The DLL was produced by a different build script; run native\build.bat, do not publish a stale binary.")
    }

    $dllAscii = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($dllPath))
    if (-not (Test-DllEmbeddedMarker -DllAscii $dllAscii -Marker ("SIZESCORE_SOURCE_SHA256=" + $actualSourceHash))) {
        throw ("The DLL does not embed the current native source hash (SIZESCORE_SOURCE_SHA256=" + $actualSourceHash + "). Run native\build.bat to rebuild it, then retry.")
    }
    if (-not (Test-DllEmbeddedMarker -DllAscii $dllAscii -Marker ("SIZESCORE_BUILD_SCRIPT_SHA256=" + $actualBuildScriptHash))) {
        throw ("The DLL does not embed the current build-script hash (SIZESCORE_BUILD_SCRIPT_SHA256=" + $actualBuildScriptHash + "). The DLL was produced by a different native\build.bat; run native\build.bat to rebuild the pair, then retry.")
    }

    $version = Get-BuildScriptVersion -RepoRoot $RepoRoot
    if (-not (Test-DllEmbeddedMarker -DllAscii $dllAscii -Marker ("SIZESCORE_MOD_VERSION=" + $version))) {
        throw ("The DLL does not embed the current release version marker (SIZESCORE_MOD_VERSION=" + $version + "). Run native\build.bat to rebuild it, then retry.")
    }

    Write-Host ("Native artifacts fresh: dll_sha256, source_sha256, build_script_sha256 and the embedded SIZESCORE_SOURCE_SHA256 / SIZESCORE_BUILD_SCRIPT_SHA256 / SIZESCORE_MOD_VERSION markers all match.")
}

# ---------------------------------------------------------------------------
# Version set (finding 33): build.bat is the single source of truth.
# ---------------------------------------------------------------------------
function Get-BuildScriptVersion {
    param([string]$RepoRoot)
    $buildBatPath = Join-Path $RepoRoot 'native\build.bat'
    if (-not (Test-Path -LiteralPath $buildBatPath -PathType Leaf)) {
        throw ("Missing '" + $buildBatPath + "'; it must define SIZESCORE_MOD_VERSION as the single release-version source.")
    }
    $text = Get-NormalizedTextFile -Path $buildBatPath
    $match = [regex]::Match($text, '(?m)^\s*set\s+"?SIZESCORE_MOD_VERSION=([0-9][0-9A-Za-z.\-]*)"?\s*$')
    if (-not $match.Success) {
        throw ("native\build.bat does not define SIZESCORE_MOD_VERSION (expected: set `"SIZESCORE_MOD_VERSION=x.y.z`"). It is the single source of truth for the release version; a missing marker is a hard error.")
    }
    return $match.Groups[1].Value
}

function Get-LuaModVersion {
    param([string]$RepoRoot)
    $sizeMathPath = Join-Path $RepoRoot 'Mod\SizeScoreMod\Scripts\size_math.lua'
    if (-not (Test-Path -LiteralPath $sizeMathPath -PathType Leaf)) {
        throw ("Missing '" + $sizeMathPath + "'; cannot verify M.VERSION.")
    }
    $sizeMath = Get-NormalizedTextFile -Path $sizeMathPath
    $match = [regex]::Match($sizeMath, 'M\.VERSION\s*=\s*"([^"]+)"')
    if (-not $match.Success) {
        throw ("Mod\SizeScoreMod\Scripts\size_math.lua does not define M.VERSION; every release-version mirror is mandatory.")
    }
    return $match.Groups[1].Value
}

function Get-ChangelogVersion {
    param([string]$RepoRoot)
    $changelogPath = Join-Path $RepoRoot 'CHANGELOG.md'
    if (-not (Test-Path -LiteralPath $changelogPath -PathType Leaf)) {
        throw ("Missing '" + $changelogPath + "'. A CHANGELOG.md release heading is mandatory: add '## [x.y.z] - date' before releasing.")
    }
    $changelog = Get-NormalizedTextFile -Path $changelogPath
    $match = [regex]::Match($changelog, '(?m)^##\s*\[([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.\-+]*)?)\]')
    if (-not $match.Success) {
        throw ("CHANGELOG.md has no '## [x.y.z]' release heading; the changelog version mirror is mandatory for a release.")
    }
    return $match.Groups[1].Value
}

function Get-TestsExpectedVersion {
    param([string]$RepoRoot)
    $testsPath = Join-Path $RepoRoot 'tests\run_tests.py'
    if (-not (Test-Path -LiteralPath $testsPath -PathType Leaf)) {
        throw ("Missing '" + $testsPath + "'; tests/run_tests.py EXPECTED_VERSION is a mandatory release-version mirror.")
    }
    $tests = Get-NormalizedTextFile -Path $testsPath
    $match = [regex]::Match($tests, '(?m)^EXPECTED_VERSION\s*=\s*"([^"]+)"')
    if (-not $match.Success) {
        throw ("tests/run_tests.py does not define EXPECTED_VERSION; it is a mandatory release-version mirror.")
    }
    return $match.Groups[1].Value
}

function Assert-ReleaseVersionConsistent {
    param(
        [string]$RepoRoot,
        [string]$TomlVersion
    )

    $problems = New-Object System.Collections.Generic.List[string]
    $sourceVersion = $null
    try {
        $sourceVersion = Get-BuildScriptVersion -RepoRoot $RepoRoot
    } catch {
        $problems.Add($_.Exception.Message)
    }

    $mirrors = @(
        @{ Name = 'thunderstore.toml versionNumber'; Value = $TomlVersion },
        @{ Name = 'size_math.lua M.VERSION'; Value = (Get-LuaModVersion -RepoRoot $RepoRoot) },
        @{ Name = 'CHANGELOG.md newest release heading'; Value = (Get-ChangelogVersion -RepoRoot $RepoRoot) },
        @{ Name = 'tests/run_tests.py EXPECTED_VERSION'; Value = (Get-TestsExpectedVersion -RepoRoot $RepoRoot) }
    )

    if ($null -ne $sourceVersion) {
        foreach ($mirror in $mirrors) {
            if ([string]::IsNullOrWhiteSpace($mirror.Value)) {
                $problems.Add($mirror.Name + ' is missing.')
            } elseif ($mirror.Value -ne $sourceVersion) {
                $problems.Add("Version mismatch: native\build.bat SIZESCORE_MOD_VERSION='" + $sourceVersion + "' but " + $mirror.Name + "='" + $mirror.Value + "'.")
            }
        }
    }

    if ($problems.Count -gt 0) {
        throw ("Release version set is inconsistent:`n  " + (($problems | ForEach-Object { $_.ToString() }) -join "`n  ") + "`nAlign every mirror with native\build.bat SIZESCORE_MOD_VERSION (" + $script:NormalizationContract + " is the hash contract; the version set is independent).")
    }

    Write-Host ("Version consistent (" + $sourceVersion + "): native\build.bat SIZESCORE_MOD_VERSION = thunderstore.toml = size_math.M.VERSION = CHANGELOG.md newest heading = tests/run_tests.py EXPECTED_VERSION.")
    return $sourceVersion
}

# ---------------------------------------------------------------------------
# Package definition (thunderstore.toml) schema validation.
# ---------------------------------------------------------------------------
function Read-PackageToml {
    param([string]$RepoRoot)

    $tomlPath = Join-Path $RepoRoot 'thunderstore.toml'
    if (-not (Test-Path -LiteralPath $tomlPath -PathType Leaf)) {
        throw ("Missing package definition: '" + $tomlPath + "'.")
    }
    $toml = Get-NormalizedTextFile -Path $tomlPath

    $schemaVersion = Get-TomlScalarValue -Toml $toml -Key 'schemaVersion'
    if ([string]::IsNullOrWhiteSpace($schemaVersion)) {
        throw ("thunderstore.toml has no [config] schemaVersion. Fix the file and retry.")
    }
    if ($schemaVersion -ne '0.0.1') {
        throw ("thunderstore.toml schemaVersion='" + $schemaVersion + "' is not the supported '0.0.1'. Fix the file and retry.")
    }

    $namespace = Get-TomlScalarValue -Toml $toml -Key 'namespace'
    $name = Get-TomlScalarValue -Toml $toml -Key 'name'
    $version = Get-TomlScalarValue -Toml $toml -Key 'versionNumber'
    $description = Get-TomlScalarValue -Toml $toml -Key 'description'
    $websiteUrl = Get-TomlScalarValue -Toml $toml -Key 'websiteUrl'
    $containsNsfw = Get-TomlScalarValue -Toml $toml -Key 'containsNsfwContent'
    foreach ($required in @(
        @{ Key = 'namespace'; Value = $namespace },
        @{ Key = 'name'; Value = $name },
        @{ Key = 'versionNumber'; Value = $version },
        @{ Key = 'description'; Value = $description },
        @{ Key = 'websiteUrl'; Value = $websiteUrl },
        @{ Key = 'containsNsfwContent'; Value = $containsNsfw }
    )) {
        if ([string]::IsNullOrWhiteSpace($required.Value)) {
            throw ("thunderstore.toml [package] has no " + $required.Key + ". The full package schema is mandatory for a release.")
        }
    }
    if ($containsNsfw -notmatch '^(true|false)$') {
        throw ("thunderstore.toml containsNsfwContent='" + $containsNsfw + "' is not true/false.")
    }

    $dependencies = @{}
    $dependenciesBody = Get-TomlSectionBody -Toml $toml -Header 'package.dependencies'
    if ([string]::IsNullOrWhiteSpace($dependenciesBody)) {
        throw ("thunderstore.toml has no [package.dependencies] table; the UE4SS dependency is required for a release.")
    }
    foreach ($line in ($dependenciesBody -split "`n")) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '' -or $trimmed.StartsWith('#')) { continue }
        $m = [regex]::Match($trimmed, '^"?([A-Za-z0-9_\-]+)"?\s*=\s*"([^"]*)"')
        if (-not $m.Success) {
            throw ("thunderstore.toml [package.dependencies] line cannot be parsed: '" + $trimmed + "'.")
        }
        $dependencies[$m.Groups[1].Value] = $m.Groups[2].Value
    }
    if ($dependencies.Count -eq 0) {
        throw ("thunderstore.toml [package.dependencies] is empty; at least the mandatory UE4SS dependency is required.")
    }
    if (-not $dependencies.ContainsKey($script:RequiredDependency)) {
        throw ("thunderstore.toml [package.dependencies] is missing the mandatory '" + $script:RequiredDependency + "' dependency.")
    }

    $iconRelative = Get-TomlScalarValue -Toml $toml -Key 'icon'
    $readmeRelative = Get-TomlScalarValue -Toml $toml -Key 'readme'
    $outdirRelative = Get-TomlScalarValue -Toml $toml -Key 'outdir'
    foreach ($required in @(
        @{ Key = 'icon'; Value = $iconRelative },
        @{ Key = 'readme'; Value = $readmeRelative },
        @{ Key = 'outdir'; Value = $outdirRelative }
    )) {
        if ([string]::IsNullOrWhiteSpace($required.Value)) {
            throw ("thunderstore.toml [build] has no " + $required.Key + ". The full package schema is mandatory for a release.")
        }
    }

    $copySource = $null
    $copyTarget = $null
    $copyBodies = @(Get-TomlTableArrayBodies -Toml $toml -Header 'build.copy')
    if ($copyBodies.Count -eq 0) {
        throw ("thunderstore.toml has no [[build.copy]] table. Fix the file and retry.")
    }
    foreach ($body in $copyBodies) {
        $aSource = [regex]::Match($body, '(?m)^\s*source\s*=\s*"([^"]*)"')
        $aTarget = [regex]::Match($body, '(?m)^\s*target\s*=\s*"([^"]*)"')
        if (-not $aSource.Success -or -not $aTarget.Success) {
            throw ("thunderstore.toml [[build.copy]] needs both source and target.")
        }
        if ($null -eq $copySource) {
            $copySource = $aSource.Groups[1].Value
            $copyTarget = $aTarget.Groups[1].Value
        }
    }
    if ($copyTarget -ne 'mod') {
        throw ("thunderstore.toml [[build.copy]] target='" + $copyTarget + "' must be 'mod' (Thunderstore MECCHA CHAMELEON install layout).")
    }
    # Finding 19: the package definition must never copy the whole mod tree.
    if ($copySource -match '(^|[\\/])Mod[\\/]SizeScoreMod($|[\\/])' -or $copySource -match '^\.?[\\/]?Mod[\\/]SizeScoreMod$') {
        throw ("thunderstore.toml [[build.copy]] source='" + $copySource + "' copies the whole mod tree. The release must be built from the staged whitelist; point it at the reserved staging path and use thunderstore\publish.ps1 -Build.")
    }

    $publishRepository = Get-TomlScalarValue -Toml $toml -Key 'repository'
    $communities = @(Get-TomlArrayValues -Toml $toml -Key 'communities')
    if ([string]::IsNullOrWhiteSpace($publishRepository)) {
        throw ("thunderstore.toml [publish] has no repository.")
    }
    if ($communities.Count -eq 0) {
        throw ("thunderstore.toml [publish] communities is empty.")
    }

    $categories = @{}
    $categoriesBody = Get-TomlSectionBody -Toml $toml -Header 'publish.categories'
    if (-not [string]::IsNullOrWhiteSpace($categoriesBody)) {
        foreach ($line in ($categoriesBody -split "`n")) {
            $trimmed = $line.Trim()
            if ($trimmed -eq '' -or $trimmed.StartsWith('#')) { continue }
            $m = [regex]::Match($trimmed, '^"?([A-Za-z0-9_\-]+)"?\s*=\s*\[(.*)\]')
            if ($m.Success) {
                $categories[$m.Groups[1].Value] = @(Get-TomlArrayValues -Toml ('x = [' + $m.Groups[2].Value + ']') -Key 'x')
            }
        }
    }
    foreach ($community in $communities) {
        if (-not $categories.ContainsKey($community) -or @($categories[$community]).Count -eq 0) {
            throw ("thunderstore.toml [publish.categories] has no categories for community '" + $community + "'; at least one category is required.")
        }
    }

    return [pscustomobject]@{
        RepoRoot = $RepoRoot
        TomlPath = $tomlPath
        SchemaVersion = $schemaVersion
        Namespace = $namespace
        Name = $name
        Version = $version
        Description = $description
        WebsiteUrl = $websiteUrl
        ContainsNsfwContent = ($containsNsfw -eq 'true')
        Dependencies = $dependencies
        IconRelative = $iconRelative
        ReadmeRelative = $readmeRelative
        OutdirRelative = $outdirRelative
        CopySource = $copySource
        CopyTarget = $copyTarget
        PublishRepository = $publishRepository
        Communities = $communities
        Categories = $categories
    }
}

function Resolve-RepoRelativePath {
    param(
        [string]$RepoRoot,
        [string]$RelativePath
    )
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $null }
    return ([IO.Path]::GetFullPath((Join-Path $RepoRoot $RelativePath)))
}

# ---------------------------------------------------------------------------
# Package support files: icon (exactly 256x256 PNG) and package README.
# ---------------------------------------------------------------------------
function Test-PngIcon256 {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 24) { return $false }
    $signature = @(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    for ($i = 0; $i -lt $signature.Count; $i++) {
        if ($bytes[$i] -ne $signature[$i]) { return $false }
    }
    $width = ([uint32]$bytes[16] -shl 24) -bor ([uint32]$bytes[17] -shl 16) -bor ([uint32]$bytes[18] -shl 8) -bor [uint32]$bytes[19]
    $height = ([uint32]$bytes[20] -shl 24) -bor ([uint32]$bytes[21] -shl 16) -bor ([uint32]$bytes[22] -shl 8) -bor [uint32]$bytes[23]
    if ($width -ne 256 -or $height -ne 256) { return $false }
    return $true
}

function Assert-PackageSupportFiles {
    param([pscustomobject]$Package)
    $iconPath = Resolve-RepoRelativePath -RepoRoot $Package.RepoRoot -RelativePath $Package.IconRelative
    if (-not (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
        throw ("Missing Thunderstore package icon '" + $iconPath + "'. thunderstore.toml [build] icon points at it; every package needs the 256x256 icon before publishing.")
    }
    if (-not (Test-PngIcon256 -Path $iconPath)) {
        throw ("Invalid Thunderstore package icon '" + $iconPath + "': it must be a PNG with exactly 256x256 pixels (see thunderstore/make_icon.py).")
    }
    $readmePath = Resolve-RepoRelativePath -RepoRoot $Package.RepoRoot -RelativePath $Package.ReadmeRelative
    if (-not (Test-Path -LiteralPath $readmePath -PathType Leaf)) {
        throw ("Missing package README '" + $readmePath + "'. thunderstore.toml [build] readme points at it; every package needs a README.")
    }
    if ((Get-Item -LiteralPath $readmePath).Length -le 0) {
        throw ("Package README '" + $readmePath + "' is empty.")
    }
    Write-Host ("Package support files OK: icon 256x256 PNG ('" + [IO.Path]::GetFileName($iconPath) + "'), README ('" + [IO.Path]::GetFileName($readmePath) + "').")
}

# ---------------------------------------------------------------------------
# Finding 19: the shipped Scripts/config.lua must be the distributable template,
# not a maintainer's local overrides. The template has only comments and an empty
# return table; any active assignment makes it a local override file.
# ---------------------------------------------------------------------------
function Assert-TemplateConfigLua {
    param([string]$RepoRoot)
    $configPath = Join-Path $RepoRoot 'Mod\SizeScoreMod\Scripts\config.lua'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        throw ("Missing distributable template '" + $configPath + "'. The package must include the user-override template config.lua.")
    }
    $text = Get-NormalizedTextFile -Path $configPath
    if (-not $text.Contains('-- SizeScoreMod user overrides.')) {
        throw ("'" + $configPath + "' is not the distributable template config.lua (the '-- SizeScoreMod user overrides.' header is missing).")
    }
    $active = @()
    foreach ($line in ($text -split "`n")) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '' -or $trimmed.StartsWith('--')) { continue }
        $active += $trimmed
    }
    $activeText = (($active -join '') -replace '\s', '')
    if ($activeText -ne 'return{}') {
        throw ("'" + $configPath + "' is not the distributable template: it contains active settings (" + $activeText + "). Restore the empty 'return { }' template so local overrides cannot ship in the package.")
    }
    Write-Host ("Distributable template config.lua OK ('" + $configPath + "').")
}

# ---------------------------------------------------------------------------
# Finding 19: read-only hygiene report. Nothing is deleted in any mode; files
# outside the release whitelist simply cannot enter the package.
# ---------------------------------------------------------------------------
function Write-PackageTreeWarnings {
    param([string]$RepoRoot)
    $modRoot = Join-Path $RepoRoot 'Mod\SizeScoreMod'
    $allowed = @{}
    foreach ($relative in $script:ReleasePayloadRelativePaths) {
        $allowed[($relative -replace '\\', '/')] = $true
    }
    $extras = @()
    if (Test-Path -LiteralPath $modRoot -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $modRoot -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            $relative = $file.FullName.Substring($modRoot.Length).TrimStart('\', '/')
            $relative = $relative -replace '\\', '/'
            if (-not $allowed.ContainsKey($relative)) {
                $extras += $relative
            }
        }
    }
    if ($extras.Count -gt 0) {
        $shown = @($extras | Select-Object -First 8)
        Write-Host ("NOTE: " + $extras.Count + " file(s) under Mod\SizeScoreMod are outside the release whitelist and will NOT be packaged: " + ($shown -join ', ') + $(if ($extras.Count -gt $shown.Count) { ', ...' } else { '' }))
    }
    $runtimeDir = Join-Path $modRoot 'runtime'
    if (Test-Path -LiteralPath $runtimeDir -PathType Container) {
        $runtimeCount = @(Get-ChildItem -LiteralPath $runtimeDir -Recurse -File -Force -ErrorAction SilentlyContinue).Count
        if ($runtimeCount -gt 0) {
            Write-Host ("NOTE: " + $runtimeCount + " runtime diagnostic file(s) in '" + $runtimeDir + "' are user data and will NOT be packaged.")
        }
    }
}

# ---------------------------------------------------------------------------
# Finding 20: immutable staged build + exact ZIP inventory validation.
# ---------------------------------------------------------------------------
function Get-ReleasePackagePlan {
    param([pscustomobject]$Package)
    $plan = @()
    $modRoot = Join-Path $Package.RepoRoot 'Mod\SizeScoreMod'
    foreach ($relative in $script:ReleasePayloadRelativePaths) {
        $source = Join-Path $modRoot $relative
        $target = 'mod/' + ($relative -replace '\\', '/')
        $plan += [pscustomobject]@{ Source = $source; Target = $target; Relative = $relative }
    }
    foreach ($support in $script:PackageSupportFilePlan) {
        $source = Join-Path $Package.RepoRoot $support.Relative
        $plan += [pscustomobject]@{ Source = $source; Target = $support.Target; Relative = $support.Relative }
    }
    return $plan
}

function New-ReleaseStage {
    param([pscustomobject]$Package)

    $plan = Get-ReleasePackagePlan -Package $Package
    foreach ($item in $plan) {
        if (-not (Test-Path -LiteralPath $item.Source -PathType Leaf)) {
            throw ("Missing release file '" + $item.Source + "' required by the staged package whitelist.")
        }
    }

    $stageRoot = Join-Path ([IO.Path]::GetTempPath()) ('sizescore_release_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null
    $modStage = Join-Path $stageRoot 'mod'
    New-Item -ItemType Directory -Path $modStage -Force | Out-Null
    $outDir = Join-Path $stageRoot 'out'
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null

    $snapshot = @()
    foreach ($item in $plan) {
        $destination = Join-Path $stageRoot ($item.Target -replace '/', '\')
        $parent = Split-Path -Parent $destination
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        $sourceHash = Get-RawFileSha256 -Path $item.Source
        Copy-Item -LiteralPath $item.Source -Destination $destination -Force
        $stagedHash = Get-RawFileSha256 -Path $destination
        if ($sourceHash -ne $stagedHash) {
            throw ("Immutable staging copy verification failed for '" + $item.Source + "' (source=" + $sourceHash + ", staged=" + $stagedHash + ").")
        }
        $snapshot += [pscustomobject]@{ Target = $item.Target; Source = $item.Source; Sha256 = $sourceHash }
    }

    # Generated package definition points tcli at the immutable stage only.
    $generatedToml = New-Object System.Collections.Generic.List[string]
    $generatedToml.Add('# Generated by thunderstore/publish.ps1 from the release whitelist. Do not edit.')
    $generatedToml.Add('[config]')
    $generatedToml.Add('schemaVersion = ' + (ConvertTo-TomlQuotedString $Package.SchemaVersion))
    $generatedToml.Add('')
    $generatedToml.Add('[package]')
    $generatedToml.Add('namespace = ' + (ConvertTo-TomlQuotedString $Package.Namespace))
    $generatedToml.Add('name = ' + (ConvertTo-TomlQuotedString $Package.Name))
    $generatedToml.Add('versionNumber = ' + (ConvertTo-TomlQuotedString $Package.Version))
    $generatedToml.Add('description = ' + (ConvertTo-TomlQuotedString $Package.Description))
    $generatedToml.Add('websiteUrl = ' + (ConvertTo-TomlQuotedString $Package.WebsiteUrl))
    $generatedToml.Add('containsNsfwContent = ' + $(if ($Package.ContainsNsfwContent) { 'true' } else { 'false' }))
    $generatedToml.Add('')
    $generatedToml.Add('[package.dependencies]')
    foreach ($key in ($Package.Dependencies.Keys | Sort-Object)) {
        $generatedToml.Add((ConvertTo-TomlQuotedString $key) + ' = ' + (ConvertTo-TomlQuotedString $Package.Dependencies[$key]))
    }
    $generatedToml.Add('')
    $generatedToml.Add('[build]')
    $generatedToml.Add('icon = "./icon.png"')
    $generatedToml.Add('readme = "./README.md"')
    $generatedToml.Add('outdir = "./out"')
    $generatedToml.Add('')
    $generatedToml.Add('[[build.copy]]')
    $generatedToml.Add('source = "./mod"')
    $generatedToml.Add('target = "mod"')
    $generatedToml.Add('')
    $generatedToml.Add('[publish]')
    $generatedToml.Add('repository = ' + (ConvertTo-TomlQuotedString $Package.PublishRepository))
    $generatedToml.Add('communities = [' + (@($Package.Communities | ForEach-Object { ConvertTo-TomlQuotedString $_ }) -join ', ') + ']')
    $generatedToml.Add('')
    $generatedToml.Add('[publish.categories]')
    foreach ($community in $Package.Communities) {
        $categoryValues = @($Package.Categories[$community] | ForEach-Object { ConvertTo-TomlQuotedString $_ })
        $generatedToml.Add($community + ' = [' + ($categoryValues -join ', ') + ']')
    }
    $tomlPath = Join-Path $stageRoot 'thunderstore.toml'
    [IO.File]::WriteAllText($tomlPath, (($generatedToml -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))

    return [pscustomobject]@{
        Root = $stageRoot
        TomlPath = $tomlPath
        OutDir = $outDir
        ZipPath = $null
        Snapshot = $snapshot
    }
}

function Remove-ReleaseStage {
    param([pscustomobject]$Stage)
    if ($null -eq $Stage) { return }
    if (-not [string]::IsNullOrWhiteSpace($Stage.Root) -and (Test-Path -LiteralPath $Stage.Root -PathType Container)) {
        Remove-Item -LiteralPath $Stage.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Find-TcliCommand {
    $command = Get-Command tcli -ErrorAction SilentlyContinue
    if ($command) {
        if (-not [string]::IsNullOrWhiteSpace($command.Source)) { return $command.Source }
        if (-not [string]::IsNullOrWhiteSpace($command.Path)) { return $command.Path }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        foreach ($candidate in @(
            (Join-Path $env:USERPROFILE '.dotnet\tools\tcli.exe'),
            (Join-Path $env:USERPROFILE '.dotnet\tools\tcli')
        )) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
    }
    return $null
}

function Invoke-PackageBuild {
    param([pscustomobject]$Stage)

    $tcli = Find-TcliCommand
    if ($null -eq $tcli) {
        throw ("Thunderstore CLI (tcli) not found. Install it with: dotnet tool install --global tcli (the local package build and -Check require it).")
    }
    $buildLog = @()
    Push-Location $Stage.Root
    try {
        $buildLog = @(& $tcli build --config-path $Stage.TomlPath 2>&1 | ForEach-Object { [string]$_ })
        $buildExitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    foreach ($line in $buildLog) {
        if (-not [string]::IsNullOrWhiteSpace($line)) { Write-Host ('  tcli: ' + $line.Trim()) }
    }
    if ($buildExitCode -ne 0) {
        throw ("tcli build failed with exit code " + $buildExitCode + ". Local package build aborted; nothing was uploaded.")
    }
    $zips = @(Get-ChildItem -LiteralPath $Stage.OutDir -File -Filter '*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($zips.Count -eq 0) {
        throw ("tcli build reported success but produced no ZIP in '" + $Stage.OutDir + "'.")
    }
    if ($zips.Count -gt 1) {
        throw ("tcli build produced " + $zips.Count + " ZIPs in '" + $Stage.OutDir + "'; expected exactly one.")
    }
    return $zips[0].FullName
}

function Get-ZipEntryBytes {
    param(
        [System.IO.Compression.ZipArchive]$Archive,
        [string]$EntryName
    )
    $entry = $Archive.GetEntry($EntryName)
    if ($null -eq $entry) { return $null }
    $stream = $entry.Open()
    $buffer = New-Object System.IO.MemoryStream
    try {
        $stream.CopyTo($buffer)
        return $buffer.ToArray()
    } finally {
        $stream.Dispose()
        $buffer.Dispose()
    }
}

function Assert-PackageZip {
    param(
        [pscustomobject]$Package,
        [pscustomobject]$Stage,
        [string]$ZipPath
    )

    if (-not ('System.IO.Compression.ZipFile' -as [type])) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
    }

    # The release whitelist plus the manifest.json tcli always generates.
    $expected = @(@($Stage.Snapshot | ForEach-Object { $_.Target }) + @('manifest.json') | Sort-Object -CaseSensitive)
    $expectedHashes = @{}
    foreach ($item in $Stage.Snapshot) { $expectedHashes[$item.Target] = $item.Sha256 }

    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $actual = @($archive.Entries | ForEach-Object { $_.FullName } | Sort-Object -CaseSensitive)
        if ($expected.Count -ne $actual.Count) {
            throw ("Package ZIP inventory mismatch: expected " + $expected.Count + " entries, found " + $actual.Count + ".`n  expected: " + ($expected -join ', ') + "`n  actual:   " + ($actual -join ', ') + "`nThe package must contain exactly the release whitelist.")
        }
        for ($i = 0; $i -lt $expected.Count; $i++) {
            if (-not [string]::Equals([string]$expected[$i], [string]$actual[$i], [System.StringComparison]::Ordinal)) {
                throw ("Package ZIP inventory mismatch: unexpected entry '" + $actual[$i] + "' (expected '" + $expected[$i] + "'). The package must contain exactly the release whitelist.")
            }
        }
        foreach ($name in $expected) {
            $bytes = Get-ZipEntryBytes -Archive $archive -EntryName $name
            if ($null -eq $bytes) {
                throw ("Package ZIP is missing required entry '" + $name + "'.")
            }
            if ($expectedHashes.ContainsKey($name)) {
                $actualHash = Get-BytesSha256 -Bytes $bytes
                if ($actualHash -ne $expectedHashes[$name]) {
                    throw ("Package ZIP entry '" + $name + "' content hash mismatch (expected=" + $expectedHashes[$name] + ", actual=" + $actualHash + ").")
                }
            }
        }

        $manifestBytes = Get-ZipEntryBytes -Archive $archive -EntryName 'manifest.json'
        if ($null -eq $manifestBytes) {
            throw ("Package ZIP has no manifest.json; tcli always writes it, so the package is malformed.")
        }
        $manifestText = [Text.Encoding]::UTF8.GetString($manifestBytes)
        try {
            $manifest = $manifestText | ConvertFrom-Json
        } catch {
            throw ("Package ZIP manifest.json is not valid JSON: " + $_.Exception.Message)
        }
        foreach ($field in @('namespace', 'name', 'description', 'version_number', 'website_url', 'dependencies')) {
            if ($null -eq $manifest.$field -or [string]::IsNullOrWhiteSpace([string]$manifest.$field)) {
                throw ("Package ZIP manifest.json has no '" + $field + "' field.")
            }
        }
        if ($manifest.namespace -ne $Package.Namespace -or $manifest.name -ne $Package.Name) {
            throw ("Package ZIP manifest.json identity '" + $manifest.namespace + "/" + $manifest.name + "' does not match thunderstore.toml '" + $Package.Namespace + "/" + $Package.Name + "'.")
        }
        if ($manifest.version_number -ne $Package.Version) {
            throw ("Package ZIP manifest.json version_number='" + $manifest.version_number + "' does not match the release version '" + $Package.Version + "'.")
        }
        $expectedDependencies = @($Package.Dependencies.Keys | ForEach-Object { $_ + '-' + $Package.Dependencies[$_] } | Sort-Object -CaseSensitive)
        $actualDependencies = @($manifest.dependencies | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive)
        if (($expectedDependencies -join "`n") -ne ($actualDependencies -join "`n")) {
            throw ("Package ZIP manifest.json dependencies [" + ($actualDependencies -join ', ') + "] do not match thunderstore.toml [" + ($expectedDependencies -join ', ') + "].")
        }
        if ($manifest.PSObject.Properties['FullName'] -and -not [string]::IsNullOrWhiteSpace([string]$manifest.FullName)) {
            $expectedFullName = $Package.Namespace + '-' + $Package.Name
            if ($manifest.FullName -ne $expectedFullName) {
                throw ("Package ZIP manifest.json FullName='" + $manifest.FullName + "' does not match '" + $expectedFullName + "'.")
            }
        }

        $templateBytes = Get-ZipEntryBytes -Archive $archive -EntryName 'mod/Scripts/config.lua'
        if ($null -eq $templateBytes) {
            throw ("Package ZIP has no mod/Scripts/config.lua; the distributable template config is mandatory.")
        }
        $templateText = [Text.Encoding]::UTF8.GetString($templateBytes) -replace '\r\n?', [string][char]10
        if ($templateText.Length -gt 0 -and $templateText[0] -eq [char]0xFEFF) { $templateText = $templateText.Substring(1) }
        $active = @()
        foreach ($line in ($templateText -split "`n")) {
            $trimmed = $line.Trim()
            if ($trimmed -eq '' -or $trimmed.StartsWith('--')) { continue }
            $active += $trimmed
        }
        if ((-not $templateText.Contains('-- SizeScoreMod user overrides.')) -or ((($active -join '') -replace '\s', '') -ne 'return{}')) {
            throw ("Package ZIP config.lua is not the distributable template (local overrides leaked into the package).")
        }
    } finally {
        $archive.Dispose()
    }

    Write-Host ("Package ZIP validated: " + $expected.Count + " entries, exact release whitelist, manifest.json and template config.lua correct (" + [IO.Path]::GetFileName($ZipPath) + ").")
}

function Invoke-LocalPackageBuild {
    param(
        [pscustomobject]$Package,
        [scriptblock]$OnValidated
    )

    $stage = New-ReleaseStage -Package $Package
    try {
        foreach ($item in $stage.Snapshot) {
            Write-Host ("  staged " + $item.Target + " sha256=" + $item.Sha256)
        }
        $zipPath = Invoke-PackageBuild -Stage $stage
        $stage.ZipPath = $zipPath
        Assert-PackageZip -Package $Package -Stage $stage -ZipPath $zipPath
        if ($null -ne $OnValidated) {
            & $OnValidated $zipPath $stage
        }
    } finally {
        Remove-ReleaseStage -Stage $stage
    }
}

# ---------------------------------------------------------------------------
# Cross-session lock (finding 29) shared with native/build.bat.
# ---------------------------------------------------------------------------
function Get-BuildLockTimeoutSeconds {
    $value = $env:SIZESCORE_LOCK_TIMEOUT_SEC
    if ([string]::IsNullOrWhiteSpace($value) -or $value -notmatch '^[0-9]+$') { return 120 }
    $parsed = [int]$value
    if ($parsed -le 0) { return 120 }
    return $parsed
}

function Enter-ReleaseBuildLock {
    param([string]$RepoRoot)

    $lockDir = Join-Path $RepoRoot 'native\build'
    if (-not (Test-Path -LiteralPath $lockDir -PathType Container)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    $lockPath = Join-Path $RepoRoot $script:BuildLockRelativePath
    $timeoutSeconds = Get-BuildLockTimeoutSeconds
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ($true) {
        try {
            return [pscustomobject]@{
                Path = $lockPath
                Stream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            }
        } catch {
            if ((Get-Date) -ge $deadline) {
                throw ("Could not acquire the release build lock '" + $lockPath + "' within " + $timeoutSeconds + "s (override with SIZESCORE_LOCK_TIMEOUT_SEC). Another native build or package operation is running; retry after it finishes.")
            }
            Start-Sleep -Milliseconds 200
        }
    }
}

function Exit-ReleaseBuildLock {
    param([pscustomobject]$Lock)
    if ($null -eq $Lock) { return }
    if ($null -ne $Lock.Stream) {
        try { $Lock.Stream.Dispose() } catch { }
    }
    try {
        if (Test-Path -LiteralPath $Lock.Path -PathType Leaf) {
            Remove-Item -LiteralPath $Lock.Path -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

# ---------------------------------------------------------------------------
# Account verification (network) is deliberately a separate step from local
# artifact verification and can be mocked by dot-sourcing + overriding
# Invoke-RestMethod.
# ---------------------------------------------------------------------------
function Assert-ThunderstoreAccount {
    param(
        [string]$Token,
        [string]$Namespace
    )
    if ([string]::IsNullOrWhiteSpace($Token)) {
        throw 'Thunderstore token is required for the account check.'
    }
    $headers = @{ Authorization = "Bearer $Token" }
    try {
        $user = Invoke-RestMethod -Uri 'https://thunderstore.io/api/experimental/current-user/' `
            -Headers $headers -Method Get -TimeoutSec 30
    } catch {
        throw ("Thunderstore rejected the token or the API is unreachable: " + $_.Exception.Message)
    }
    $teams = @($user.teams)
    if ($teams.Count -eq 0) {
        throw ("The Thunderstore account behind this token belongs to no team; it cannot publish as '" + $Namespace + "'. Create a service account in the '" + $Namespace + "' team.")
    }
    if ($teams -notcontains $Namespace) {
        throw ("The token belongs to team(s) [" + ($teams -join ', ') + "], but thunderstore.toml publishes as '" + $Namespace + "'. Update the namespace or use a token from the right team.")
    }
    return [pscustomobject]@{ Username = $user.username; Teams = $teams; Namespace = $Namespace }
}

# ---------------------------------------------------------------------------
# Token resolution (HIGH-7: never on a command line by default).
# ---------------------------------------------------------------------------
function Resolve-ThunderstoreToken {
    param(
        [string]$Explicit,
        [bool]$Prompt
    )
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        return @{ Token = $Explicit.Trim(); Source = 'parameter' }
    }
    foreach ($name in @('SIZESCORE_TSTORE_TOKEN', 'THUNDERSTORE_TOKEN', 'TCLI_AUTH_TOKEN')) {
        $value = [Environment]::GetEnvironmentVariable($name, 'Process')
        if ($value) { return @{ Token = ([string]$value).Trim(); Source = ('env:' + $name) } }
    }
    foreach ($name in @('THUNDERSTORE_TOKEN', 'SIZESCORE_TSTORE_TOKEN')) {
        foreach ($scope in @('User', 'Machine')) {
            $value = [Environment]::GetEnvironmentVariable($name, $scope)
            if ($value) { return @{ Token = ([string]$value).Trim(); Source = ('registry:' + $scope + ' ' + $name) } }
        }
    }
    if ($Prompt) {
        $secure = Read-Host -AsSecureString 'Thunderstore service-account token (input hidden)'
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try {
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        if (-not [string]::IsNullOrWhiteSpace($plain)) {
            return @{ Token = $plain.Trim(); Source = 'secure-prompt' }
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# tcli upload of the already validated ZIP (default publish mode).
# ---------------------------------------------------------------------------
function Invoke-TcliPublishFile {
    param(
        [pscustomobject]$Package,
        [string]$ZipPath,
        [string]$PublishToken,
        [bool]$TokenOnArgv
    )
    $tcli = Find-TcliCommand
    if ($null -eq $tcli) {
        throw ("Thunderstore CLI (tcli) not found. Install it with: dotnet tool install --global tcli.")
    }
    Push-Location $Package.RepoRoot
    try {
        $previousAuthToken = [Environment]::GetEnvironmentVariable('TCLI_AUTH_TOKEN', 'Process')
        try {
            if ($TokenOnArgv) {
                Write-Warning "SECURITY: publishing with the token on tcli's command line (-AllowTokenArgv)."
                & $tcli publish --file $ZipPath --token $PublishToken | Out-Host
                $publishExitCode = $LASTEXITCODE
            } else {
                [Environment]::SetEnvironmentVariable('TCLI_AUTH_TOKEN', $PublishToken, 'Process')
                & $tcli publish --file $ZipPath | Out-Host
                $publishExitCode = $LASTEXITCODE
            }
        } finally {
            [Environment]::SetEnvironmentVariable('TCLI_AUTH_TOKEN', $previousAuthToken, 'Process')
        }
    } finally {
        Pop-Location
    }
    if ($publishExitCode -ne 0) {
        throw ("tcli publish failed with exit code " + $publishExitCode + ".")
    }
}

# ---------------------------------------------------------------------------
# Main entry point.
# ---------------------------------------------------------------------------
function Invoke-ThunderstorePublish {
    param(
        [string]$ExplicitToken,
        [bool]$AllowTokenArgv,
        [bool]$PromptForToken,
        [bool]$CheckOnly,
        [bool]$BuildOnly,
        [bool]$AccountCheckOnly
    )

    $ErrorActionPreference = 'Stop'

    if (-not [string]::IsNullOrWhiteSpace($ExplicitToken) -and -not $AllowTokenArgv) {
        throw ("Refusing -Token: a token passed as a script parameter ends up on tcli's command line, where other local processes and process-audit logs can read it. Set the THUNDERSTORE_TOKEN / SIZESCORE_TSTORE_TOKEN environment variable (see thunderstore/PUBLISHING.md) or use -PromptForToken. The insecure fallback requires -AllowTokenArgv explicitly.")
    }
    if (-not [string]::IsNullOrWhiteSpace($ExplicitToken) -and $AllowTokenArgv) {
        Write-Warning "SECURITY: -AllowTokenArgv is set; the token will be passed to tcli via --token and is visible in the process command line / audit logs."
    }

    $modeCount = 0
    if ($CheckOnly) { $modeCount++ }
    if ($BuildOnly) { $modeCount++ }
    if ($AccountCheckOnly) { $modeCount++ }
    if ($modeCount -gt 1) {
        throw 'Choose at most one of -Check, -Build and -CheckAccount.'
    }

    $repoRoot = Split-Path -Parent $PublishScriptRoot
    $dotnetTools = Join-Path $env:USERPROFILE '.dotnet\tools'
    if ($env:PATH -notlike "*$dotnetTools*") {
        $env:PATH = "$env:PATH;$dotnetTools"
    }

    if ($AccountCheckOnly) {
        $package = Read-PackageToml -RepoRoot $repoRoot
        $tokenInfo = Resolve-ThunderstoreToken -Explicit $ExplicitToken -Prompt $PromptForToken
        if ($null -eq $tokenInfo) {
            throw ("Thunderstore token not found. Set the user environment variable THUNDERSTORE_TOKEN (see thunderstore/PUBLISHING.md), use -PromptForToken, or pass -Token with -AllowTokenArgv (insecure).")
        }
        $account = Assert-ThunderstoreAccount -Token $tokenInfo.Token -Namespace $package.Namespace
        Write-Host ("Token OK: " + $account.Username + "; team(s): " + ($account.Teams -join ', ') + " (" + $tokenInfo.Source + ', value never printed).')
        Write-Host 'Account check complete: token and namespace are valid; no local artifact check and no upload were performed.'
        return 0
    }

    # --- local artifact verification (findings 19/20/21/29/33) --------------
    $package = Read-PackageToml -RepoRoot $repoRoot
    Write-Host ("Package: {0}-{1} {2}; community(ies): {3}" -f $package.Namespace, $package.Name, $package.Version, ($package.Communities -join ', '))
    Assert-PackageSupportFiles -Package $package

    $lock = $null
    try {
        # The lock makes the version/freshness checks, the staging snapshot and
        # the package build one consistent view (finding 29). A concurrent
        # native\build.bat cannot replace the DLL/manifest pair mid-copy.
        $lock = Enter-ReleaseBuildLock -RepoRoot $repoRoot
        Write-Host ("Release build lock acquired: " + $lock.Path + ' (normalization: ' + $script:NormalizationContract + ').')

        $version = Assert-ReleaseVersionConsistent -RepoRoot $repoRoot -TomlVersion $package.Version
        Assert-TemplateConfigLua -RepoRoot $repoRoot
        Assert-NativeArtifactsFresh -RepoRoot $repoRoot
        Write-PackageTreeWarnings -RepoRoot $repoRoot

        if ($CheckOnly) {
            Invoke-LocalPackageBuild -Package $package -OnValidated {
                param($zipPath, $stage)
                Write-Host ("PACKAGE CHECK PASSED: " + [IO.Path]::GetFileName($zipPath) + " built from the release whitelist and validated; nothing was uploaded and no repository file was changed or deleted.")
            }
            Write-Host 'Check complete: local package build, version set and native freshness are valid; the account step was not performed and nothing was published.'
            return 0
        }

        if ($BuildOnly) {
            Invoke-LocalPackageBuild -Package $package -OnValidated {
                param($zipPath, $stage)
                $buildDir = Join-Path $repoRoot 'thunderstore\build'
                if (-not (Test-Path -LiteralPath $buildDir -PathType Container)) {
                    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
                }
                $destination = Join-Path $buildDir ([IO.Path]::GetFileName($zipPath))
                Copy-Item -LiteralPath $zipPath -Destination $destination -Force
                if ((Get-RawFileSha256 -Path $destination) -ne (Get-RawFileSha256 -Path $zipPath)) {
                    throw ("Could not copy the validated package ZIP to '" + $destination + "'.")
                }
                Write-Host ("PACKAGE BUILD PASSED: validated ZIP kept at '" + $destination + "'; nothing was uploaded.")
            }
            return 0
        }

        # --- default: local build first, then account check, then upload ----
        $tokenInfo = Resolve-ThunderstoreToken -Explicit $ExplicitToken -Prompt $PromptForToken
        if ($null -eq $tokenInfo) {
            throw ("Thunderstore token not found. Set the user environment variable THUNDERSTORE_TOKEN (see thunderstore/PUBLISHING.md), use -PromptForToken, or pass -Token with -AllowTokenArgv (insecure).")
        }
        Write-Host ("Token source: " + $tokenInfo.Source + ' (the value is never printed).')
        $account = Assert-ThunderstoreAccount -Token $tokenInfo.Token -Namespace $package.Namespace
        Write-Host ("Token OK: " + $account.Username + "; team(s): " + ($account.Teams -join ', ') + ".")

        Invoke-LocalPackageBuild -Package $package -OnValidated {
            param($zipPath, $stage)
            Invoke-TcliPublishFile -Package $package -ZipPath $zipPath -PublishToken $tokenInfo.Token -TokenOnArgv ($AllowTokenArgv -and -not [string]::IsNullOrWhiteSpace($ExplicitToken))
        }
        Write-Host ("Published: https://thunderstore.io/c/{0}/p/{1}/{2}/" -f $package.Communities[0], $package.Namespace, $package.Name)
        return 0
    } finally {
        Exit-ReleaseBuildLock -Lock $lock
    }
}

# Wrapper: dot-sourcing this file must not kill the host.
if ($MyInvocation.InvocationName -ne '.') {
    $publishExitCode = 0
    try {
        $publishExitCode = Invoke-ThunderstorePublish -ExplicitToken $Token -AllowTokenArgv ([bool]$AllowTokenArgv) -PromptForToken ([bool]$PromptForToken) -CheckOnly ([bool]$Check) -BuildOnly ([bool]$Build) -AccountCheckOnly ([bool]$CheckAccount)
    } catch {
        Write-Host ("ERROR: " + $_.Exception.Message)
        $publishExitCode = 1
    }
    exit $publishExitCode
}
