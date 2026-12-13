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
      -RecordArtifact  LOCAL ONLY: explicitly approves (records the SHA-256 of) the
                    ZIP already in thunderstore/build for the current version; it
                    builds/keeps/uploads nothing. Combine with -Build to build,
                    keep and approve in one run.
      -ReplaceArtifact with -Build: required to replace an existing same-version
                    ZIP whose bytes differ from the newly built one. The two
                    SHA-256 values are always printed; without the switch nothing
                    is overwritten.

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
    manifest.json is validated before anything is uploaded. manifest.json identity
    fields (namespace, name, version_number, dependencies) AND its description and
    website_url values are compared with thunderstore.toml and a mismatch is
    rejected before any upload.

    Approved artifacts (finding 16): thunderstore/approved-artifacts.json is the
    durable, per-version registry of approved package artifacts (file name, byte
    size, SHA-256). It preserves the evidence of what was approved so a later
    same-version rebuild cannot silently replace it:
      * -Build never overwrites an existing same-version ZIP with different bytes
        without the explicit -ReplaceArtifact switch; both SHA-256 values are
        printed.
      * After a successful build the kept ZIP hash is compared with the recorded
        approved hash; a mismatch on a non-superseded record is a hard error and
        requires -RecordArtifact to explicitly approve the new bytes.
      * A superseded record (the approved v1.1.3 artifact that a local rebuild
        overwrote; its bytes are NOT recoverable) is reported as evidence but does
        not fail the run.
      * -RecordArtifact records/updates the approved hash for the current version
        after an operator explicitly approves a kept build. The default flow never
        writes the registry. The default publish also refuses to upload a package
        whose content differs from the recorded approved artifact unless the new
        content was explicitly approved first.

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
      .\thunderstore\publish.ps1 -Build -ReplaceArtifact -RecordArtifact
                                                     # explicit replace + approval
      .\thunderstore\publish.ps1 -RecordArtifact     # approve the kept ZIP only
      .\thunderstore\publish.ps1                     # full publish
      .\thunderstore\publish.ps1 -PromptForToken     # ask for the token securely
#>
param(
    [string]$Token,
    [switch]$AllowTokenArgv,
    [switch]$PromptForToken,
    [switch]$Check,
    [switch]$Build,
    [switch]$CheckAccount,
    [switch]$ReplaceArtifact,
    [switch]$RecordArtifact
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
$script:ApprovedArtifactsRelativePath = 'thunderstore\approved-artifacts.json'
$script:ApprovedArtifactsSchemaVersion = 1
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
# Finding 16: durable approved-artifact registry. An approved ZIP is recorded by
# file name, byte size and SHA-256 per version so a later same-version rebuild can
# never silently replace it. The registry is the durable evidence; the ZIPs in
# thunderstore/build are the artifacts it protects. The registry file is written
# only by -RecordArtifact (explicit operator approval); every other mode reads it.
# ---------------------------------------------------------------------------
function Get-PackageArtifactFileName {
    param([pscustomobject]$Package)
    return ($Package.Namespace + '-' + $Package.Name + '-' + $Package.Version + '.zip')
}

function Get-PackageArtifactPath {
    param([pscustomobject]$Package)
    return (Join-Path (Join-Path $Package.RepoRoot 'thunderstore\build') (Get-PackageArtifactFileName -Package $Package))
}

function Get-PackageArtifactIdentity {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path
    return [pscustomobject]@{
        FileName = $item.Name
        Size = [long]$item.Length
        Sha256 = (Get-RawFileSha256 -Path $Path)
    }
}

function New-EmptyApprovedArtifactsRegistry {
    return [pscustomobject]@{
        schemaVersion = $script:ApprovedArtifactsSchemaVersion
        artifacts = [pscustomobject]@{}
    }
}

function Read-ApprovedArtifactsRegistry {
    param([string]$RepoRoot)
    $path = Join-Path $RepoRoot $script:ApprovedArtifactsRelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return (New-EmptyApprovedArtifactsRegistry)
    }
    $text = Get-NormalizedTextFile -Path $path
    try {
        $parsed = $text | ConvertFrom-Json
    } catch {
        throw ("Approved-artifact registry '" + $path + "' is not valid JSON: " + $_.Exception.Message)
    }
    if ($null -eq $parsed -or $null -eq $parsed.PSObject.Properties['schemaVersion']) {
        throw ("Approved-artifact registry '" + $path + "' has no schemaVersion field.")
    }
    if ([int]$parsed.schemaVersion -ne $script:ApprovedArtifactsSchemaVersion) {
        throw ("Approved-artifact registry '" + $path + "' schemaVersion='" + [string]$parsed.schemaVersion + "' is not the supported " + $script:ApprovedArtifactsSchemaVersion + ".")
    }
    if ($null -eq $parsed.PSObject.Properties['artifacts'] -or $null -eq $parsed.artifacts) {
        throw ("Approved-artifact registry '" + $path + "' has no artifacts table.")
    }
    foreach ($property in $parsed.artifacts.PSObject.Properties) {
        $record = $property.Value
        foreach ($field in @('version', 'file', 'size', 'sha256')) {
            if ($null -eq $record.PSObject.Properties[$field]) {
                throw ("Approved-artifact registry '" + $path + "', version '" + $property.Name + "', has no '" + $field + "' field.")
            }
        }
        if ([string]$record.version -ne $property.Name) {
            throw ("Approved-artifact registry '" + $path + "': record '" + $property.Name + "' declares version='" + [string]$record.version + "'.")
        }
        if ([string]::IsNullOrWhiteSpace([string]$record.file)) {
            throw ("Approved-artifact registry '" + $path + "', version '" + $property.Name + "': file is empty.")
        }
        if (([string]$record.size) -notmatch '^[0-9]+$' -or [long]$record.size -le 0) {
            throw ("Approved-artifact registry '" + $path + "', version '" + $property.Name + "': size='" + [string]$record.size + "' is not a positive byte count.")
        }
        $record.size = [long]$record.size
        $hash = ([string]$record.sha256).ToLowerInvariant()
        if ($hash -notmatch '^[0-9a-f]{64}$') {
            throw ("Approved-artifact registry '" + $path + "', version '" + $property.Name + "': sha256='" + [string]$record.sha256 + "' is not a SHA-256 hex digest.")
        }
        $record.sha256 = $hash
    }
    return $parsed
}

function Get-ApprovedArtifactRecord {
    param(
        [pscustomobject]$Registry,
        [string]$Version
    )
    if ($null -eq $Registry) { return $null }
    $property = $Registry.artifacts.PSObject.Properties[$Version]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Test-ApprovedArtifactSuperseded {
    param($Record)
    if ($null -eq $Record) { return $false }
    if ($null -eq $Record.PSObject.Properties['superseded']) { return $false }
    return [bool]$Record.superseded
}

function Get-ApprovedArtifactSupersededNote {
    param($Record)
    if ($null -eq $Record) { return '' }
    if ($null -eq $Record.PSObject.Properties['superseded_note']) { return '' }
    return [string]$Record.superseded_note
}

function Set-ApprovedArtifactRecord {
    param(
        [pscustomobject]$Registry,
        [string]$Version,
        [string]$File,
        [long]$Size,
        [string]$Sha256
    )
    $existing = Get-ApprovedArtifactRecord -Registry $Registry -Version $Version
    $record = [ordered]@{
        version = $Version
        file = $File
        size = $Size
        sha256 = $Sha256.ToLowerInvariant()
        recorded_at_utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    if ($null -ne $existing) {
        # Preserve the superseded evidence and notes: re-recording a version must
        # not erase why the previous approved bytes were lost.
        foreach ($field in @('superseded', 'superseded_note', 'note')) {
            if ($null -ne $existing.PSObject.Properties[$field]) {
                $record[$field] = $existing.$field
            }
        }
    }
    $Registry.artifacts | Add-Member -NotePropertyName $Version -NotePropertyValue ([pscustomobject]$record) -Force
}

function Write-ApprovedArtifactsRegistry {
    param(
        [string]$RepoRoot,
        [pscustomobject]$Registry
    )
    $path = Join-Path $RepoRoot $script:ApprovedArtifactsRelativePath
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = ($Registry | ConvertTo-Json -Depth 10) -replace '\r\n?', [string][char]10
    if (-not $json.EndsWith("`n")) { $json += "`n" }
    $temporaryPath = $path + '.tmp'
    [IO.File]::WriteAllText($temporaryPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    try {
        # Write to a temporary file first so a crash cannot leave a half-written
        # registry; then swap it in.
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Remove-Item -LiteralPath $path -Force
        }
        [IO.File]::Move($temporaryPath, $path)
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host ("Approved-artifact registry written: '" + $path + "'.")
}

# Verifies the durable artifact currently on disk against the recorded approved
# identity. A non-superseded mismatch is a hard failure (the approved bytes were
# replaced or corrupted); a superseded record is reported as evidence only.
function Assert-ApprovedArtifactIntegrity {
    param(
        [pscustomobject]$Package,
        [string]$ArtifactPath,
        [string]$Context
    )
    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $Package.RepoRoot
    $record = Get-ApprovedArtifactRecord -Registry $registry -Version $Package.Version
    if ($null -eq $record) {
        Write-Host ("Approved-artifact registry (" + $Context + "): no record for version " + $Package.Version + " yet; '" + [IO.Path]::GetFileName($ArtifactPath) + "' is not an approved artifact (use -Build -RecordArtifact to approve one).")
        return
    }
    $recordedHash = ([string]$record.sha256).ToLowerInvariant()
    $recordedSize = [long]$record.size
    if (-not (Test-Path -LiteralPath $ArtifactPath -PathType Leaf)) {
        if (Test-ApprovedArtifactSuperseded -Record $record) {
            Write-Host ("NOTE: the approved-artifact record for version " + $Package.Version + " is marked SUPERSEDED: " + (Get-ApprovedArtifactSupersededNote -Record $record) + " The approved bytes are not on disk, so there is nothing to verify; this is reported as evidence, not a failure.")
        } else {
            Write-Host ("NOTE: the recorded approved artifact for version " + $Package.Version + " (sha256=" + $recordedHash + ", size=" + $recordedSize + " bytes) is not present at '" + $ArtifactPath + "'; nothing to verify against the registry (the recorded bytes are not on disk).")
        }
        return
    }
    $actual = Get-PackageArtifactIdentity -Path $ArtifactPath
    if ($actual.Sha256 -eq $recordedHash -and $actual.Size -eq $recordedSize) {
        Write-Host ("Approved artifact verified (" + $Context + "): '" + $actual.FileName + "' size=" + $actual.Size + " bytes sha256=" + $actual.Sha256 + " matches the recorded approved artifact for version " + $Package.Version + ".")
        return
    }
    if (Test-ApprovedArtifactSuperseded -Record $record) {
        Write-Host ("NOTE: the approved-artifact record for version " + $Package.Version + " is SUPERSEDED (recorded sha256=" + $recordedHash + " size=" + $recordedSize + " bytes; local artifact sha256=" + $actual.Sha256 + " size=" + $actual.Size + " bytes). " + (Get-ApprovedArtifactSupersededNote -Record $record) + " The run continues; these bytes are evidence, not an approval.")
        return
    }
    throw ("Artifact integrity failure (" + $Context + "): '" + $ArtifactPath + "' does not match the recorded approved artifact for version " + $Package.Version + " (recorded sha256=" + $recordedHash + " size=" + $recordedSize + " bytes; actual sha256=" + $actual.Sha256 + " size=" + $actual.Size + " bytes). The approved bytes were replaced or corrupted; do not publish them. Restore the approved ZIP, or after an explicit review re-approve the current bytes with -RecordArtifact.")
}

# Finding 16 requirement 2: never overwrite an existing same-version artifact
# with different bytes without the explicit -ReplaceArtifact switch. Both hashes
# are always named so the operator can compare them.
function Assert-ArtifactReplacementAllowed {
    param(
        [pscustomobject]$Package,
        [string]$CandidateZipPath,
        [bool]$AllowReplace
    )
    $destination = Get-PackageArtifactPath -Package $Package
    if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) {
        return $destination
    }
    $existing = Get-PackageArtifactIdentity -Path $destination
    $candidate = Get-PackageArtifactIdentity -Path $CandidateZipPath
    if ($existing.Sha256 -eq $candidate.Sha256 -and $existing.Size -eq $candidate.Size) {
        Write-Host ("The existing artifact '" + $existing.FileName + "' already has the bytes of the newly built ZIP (sha256=" + $existing.Sha256 + "); nothing will be replaced.")
        return $destination
    }
    if (-not $AllowReplace) {
        throw ("Refusing to overwrite the existing Thunderstore artifact for version " + $Package.Version + ": '" + $destination + "' currently has sha256=" + $existing.Sha256 + " size=" + $existing.Size + " bytes, while the newly built ZIP has sha256=" + $candidate.Sha256 + " size=" + $candidate.Size + " bytes. A same-version rebuild is a different artifact (tcli stamps ZIP entry times), so replacing an existing artifact requires the explicit -ReplaceArtifact switch. Nothing was overwritten.")
    }
    Write-Host ("Explicit -ReplaceArtifact: '" + $destination + "' sha256=" + $existing.Sha256 + " size=" + $existing.Size + " bytes will be replaced by the newly built sha256=" + $candidate.Sha256 + " size=" + $candidate.Size + " bytes.")
    return $destination
}

# Finding 16 requirement 3: after a successful build, compare the built ZIP with
# the recorded approved hash. A mismatch on a non-superseded record is a hard
# error unless -RecordArtifact explicitly approves the new bytes in the same run.
function Assert-BuiltArtifactMatchesRecord {
    param(
        [pscustomobject]$Package,
        [string]$BuiltZipPath,
        [bool]$ApproveNow
    )
    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $Package.RepoRoot
    $record = Get-ApprovedArtifactRecord -Registry $registry -Version $Package.Version
    $identity = Get-PackageArtifactIdentity -Path $BuiltZipPath
    if ($null -eq $record) {
        Write-Host ("Built ZIP '" + $identity.FileName + "' sha256=" + $identity.Sha256 + " size=" + $identity.Size + " bytes: no approved-artifact record exists for version " + $Package.Version + "; the artifact is not approved yet.")
        return $false
    }
    $recordedHash = ([string]$record.sha256).ToLowerInvariant()
    $recordedSize = [long]$record.size
    if ($identity.Sha256 -eq $recordedHash -and $identity.Size -eq $recordedSize) {
        Write-Host ("Built ZIP matches the recorded approved artifact for version " + $Package.Version + " exactly (sha256=" + $identity.Sha256 + ").")
        return $false
    }
    if (Test-ApprovedArtifactSuperseded -Record $record) {
        Write-Host ("NOTE: the approved-artifact record for version " + $Package.Version + " is SUPERSEDED (recorded sha256=" + $recordedHash + " size=" + $recordedSize + " bytes; built sha256=" + $identity.Sha256 + " size=" + $identity.Size + " bytes). " + (Get-ApprovedArtifactSupersededNote -Record $record) + " The run continues; use -RecordArtifact after an explicit review to record the new bytes.")
        return $false
    }
    if ($ApproveNow) {
        Write-Host ("Explicit -RecordArtifact approval: the newly built ZIP (sha256=" + $identity.Sha256 + " size=" + $identity.Size + " bytes) differs from the previously recorded approved artifact for version " + $Package.Version + " (sha256=" + $recordedHash + " size=" + $recordedSize + " bytes); the record will be updated to the new bytes after the artifact is kept.")
        return $true
    }
    throw ("Hash mismatch: the built ZIP does not match the recorded approved artifact for version " + $Package.Version + " (built sha256=" + $identity.Sha256 + " size=" + $identity.Size + " bytes; recorded approved sha256=" + $recordedHash + " size=" + $recordedSize + " bytes). tcli stamps ZIP entry times, so a rebuild is not byte-identical to the approved artifact; keeping or publishing different bytes silently is exactly what finding 16 forbids. Re-run with -RecordArtifact to explicitly approve the new build (and -ReplaceArtifact when it replaces the artifact already in thunderstore/build), or restore the approved artifact.")
}

# Deterministic content fingerprint of a ZIP: entry names plus per-entry
# SHA-256. ZIP entry timestamps are excluded, so two tcli builds of the same
# package have the same content digest even though the ZIP bytes differ.
function Get-ZipContentDigest {
    param([string]$ZipPath)
    if (-not ('System.IO.Compression.ZipFile' -as [type])) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
    }
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($entry in ($archive.Entries | Sort-Object -Property FullName -CaseSensitive)) {
            $bytes = Get-ZipEntryBytes -Archive $archive -EntryName $entry.FullName
            $lines.Add($entry.FullName + '=' + (Get-BytesSha256 -Bytes $bytes) + '=' + $bytes.Length)
        }
        $text = ($lines -join "`n")
        return [pscustomobject]@{
            Digest = (Get-BytesSha256 -Bytes ([Text.Encoding]::UTF8.GetBytes($text)))
            Text = $text
        }
    } finally {
        $archive.Dispose()
    }
}

# Finding 16 (upload path): a non-superseded approved artifact is the content
# authority. Refuse to upload a freshly built ZIP whose package content differs,
# because that would silently publish different content than the approved package.
function Assert-PublishContentMatchesApprovedArtifact {
    param(
        [pscustomobject]$Package,
        [string]$BuiltZipPath
    )
    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $Package.RepoRoot
    $record = Get-ApprovedArtifactRecord -Registry $registry -Version $Package.Version
    if ($null -eq $record) {
        Write-Host ("Approved-artifact registry (publish): no record for version " + $Package.Version + "; publishing the freshly built, validated ZIP is the normal flow for a new version.")
        return
    }
    if (Test-ApprovedArtifactSuperseded -Record $record) {
        Write-Host ("NOTE: the approved-artifact record for version " + $Package.Version + " is marked SUPERSEDED, so no content comparison with lost approved bytes is possible; the freshly built ZIP is validated against the release whitelist only. " + (Get-ApprovedArtifactSupersededNote -Record $record))
        return
    }
    $approvedPath = Get-PackageArtifactPath -Package $Package
    if (-not (Test-Path -LiteralPath $approvedPath -PathType Leaf)) {
        throw ("Refusing to upload: a non-superseded approved-artifact record exists for version " + $Package.Version + " (sha256=" + ([string]$record.sha256).ToLowerInvariant() + "), but the artifact '" + $approvedPath + "' is missing, so the freshly built ZIP cannot be compared with the approved bytes. Restore the approved artifact, or explicitly re-approve the current content with -Build -RecordArtifact (and -ReplaceArtifact when replacing).")
    }
    $approvedIdentity = Get-PackageArtifactIdentity -Path $approvedPath
    $recordedHash = ([string]$record.sha256).ToLowerInvariant()
    $recordedSize = [long]$record.size
    if ($approvedIdentity.Sha256 -ne $recordedHash -or $approvedIdentity.Size -ne $recordedSize) {
        throw ("Refusing to upload: the artifact '" + $approvedPath + "' does not match its recorded approved identity (recorded sha256=" + $recordedHash + " size=" + $recordedSize + " bytes; actual sha256=" + $approvedIdentity.Sha256 + " size=" + $approvedIdentity.Size + " bytes). Investigate the artifact before publishing.")
    }
    $built = Get-ZipContentDigest -ZipPath $BuiltZipPath
    $approved = Get-ZipContentDigest -ZipPath $approvedPath
    if ($built.Digest -eq $approved.Digest) {
        Write-Host ("Publish content verified: the freshly built ZIP has the same package content as the recorded approved artifact for version " + $Package.Version + " (content sha256=" + $built.Digest + "; the ZIP bytes differ only because tcli stamps entry times).")
        return
    }
    $builtIdentity = Get-PackageArtifactIdentity -Path $BuiltZipPath
    throw ("Refusing to upload: the freshly built ZIP does not match the recorded approved artifact for version " + $Package.Version + " (built content sha256=" + $built.Digest + ", approved content sha256=" + $approved.Digest + ", built ZIP sha256=" + $builtIdentity.Sha256 + ", approved ZIP sha256=" + $recordedHash + "). The package content changed since the approved artifact was recorded, so uploading would silently publish different content than the approved package (finding 16). Explicitly approve the new content with -Build -ReplaceArtifact -RecordArtifact, or bump the version.")
}

# Stage view used to validate an artifact that already exists in
# thunderstore/build against the current release whitelist (-RecordArtifact).
function New-PackageStageSnapshot {
    param([pscustomobject]$Package)
    $plan = Get-ReleasePackagePlan -Package $Package
    $snapshot = @()
    foreach ($item in $plan) {
        if (-not (Test-Path -LiteralPath $item.Source -PathType Leaf)) {
            throw ("Missing release file '" + $item.Source + "' required by the staged package whitelist.")
        }
        $snapshot += [pscustomobject]@{
            Target = $item.Target
            Source = $item.Source
            Sha256 = (Get-RawFileSha256 -Path $item.Source)
        }
    }
    return [pscustomobject]@{
        Root = $Package.RepoRoot
        TomlPath = $null
        OutDir = $null
        ZipPath = $null
        Snapshot = $snapshot
    }
}

# Finding 16 requirement 4: record (or update) the approved hash for the current
# version after the operator explicitly approves the kept artifact. This mode
# builds/uploads nothing and never changes or deletes a ZIP.
function Invoke-RecordApprovedArtifact {
    param([pscustomobject]$Package)
    $artifactPath = Get-PackageArtifactPath -Package $Package
    if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
        throw ("No artifact to record at '" + $artifactPath + "'. Run .\thunderstore\publish.ps1 -Build first, inspect the validated ZIP, then re-run -RecordArtifact to approve it.")
    }
    Write-Host ("Validating '" + [IO.Path]::GetFileName($artifactPath) + "' against the current release whitelist before recording it as approved...")
    $snapshot = New-PackageStageSnapshot -Package $Package
    Assert-PackageZip -Package $Package -Stage $snapshot -ZipPath $artifactPath
    $identity = Get-PackageArtifactIdentity -Path $artifactPath
    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $Package.RepoRoot
    $existing = Get-ApprovedArtifactRecord -Registry $registry -Version $Package.Version
    Set-ApprovedArtifactRecord -Registry $registry -Version $Package.Version -File $identity.FileName -Size $identity.Size -Sha256 $identity.Sha256
    Write-ApprovedArtifactsRegistry -RepoRoot $Package.RepoRoot -Registry $registry
    Write-Host ("APPROVED ARTIFACT RECORDED: version=" + $Package.Version + " file=" + $identity.FileName + " size=" + $identity.Size + " bytes sha256=" + $identity.Sha256 + ".")
    if (Test-ApprovedArtifactSuperseded -Record $existing) {
        Write-Host ("NOTE: version " + $Package.Version + " remains marked superseded; the superseded evidence note was preserved in the registry.")
    }
    Write-Host 'Record complete: no ZIP was built, changed or uploaded; the approved identity is stored in thunderstore/approved-artifacts.json.'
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
        if (-not [string]::Equals([string]$manifest.description, [string]$Package.Description, [System.StringComparison]::Ordinal)) {
            throw ("Package ZIP manifest.json description does not match thunderstore.toml [package] description (ZIP='" + [string]$manifest.description + "', thunderstore.toml='" + [string]$Package.Description + "'). tcli must generate manifest.json from the package definition; a ZIP with a different description is not the package that was approved.")
        }
        if (-not [string]::Equals([string]$manifest.website_url, [string]$Package.WebsiteUrl, [System.StringComparison]::Ordinal)) {
            throw ("Package ZIP manifest.json website_url does not match thunderstore.toml [package] websiteUrl (ZIP='" + [string]$manifest.website_url + "', thunderstore.toml='" + [string]$Package.WebsiteUrl + "'). The uploaded metadata must match the package definition.")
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
        [bool]$AccountCheckOnly,
        [bool]$ReplaceApprovedArtifact,
        [bool]$RecordApprovedArtifact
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
    if ($RecordApprovedArtifact -and ($CheckOnly -or $AccountCheckOnly)) {
        throw ('Cannot combine -RecordArtifact with -Check or -CheckAccount. Use -RecordArtifact on its own to approve the artifact already in thunderstore/build, or together with -Build to build, keep and approve the new artifact.')
    }
    $recordOnly = $RecordApprovedArtifact -and -not $BuildOnly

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

        if ($recordOnly) {
            # Finding 16: approve/record the durable ZIP only; no build, no upload,
            # no token, no network. The artifact is re-validated against the current
            # release whitelist before its hash becomes the approved identity.
            Invoke-RecordApprovedArtifact -Package $package
            return 0
        }

        if ($CheckOnly) {
            Invoke-LocalPackageBuild -Package $package -OnValidated {
                param($zipPath, $stage)
                Assert-ApprovedArtifactIntegrity -Package $package -ArtifactPath (Get-PackageArtifactPath -Package $package) -Context 'Check'
                Write-Host ("PACKAGE CHECK PASSED: " + [IO.Path]::GetFileName($zipPath) + " built from the release whitelist and validated; nothing was uploaded and no repository file was changed or deleted.")
            }
            Write-Host 'Check mode verifies the recorded approved artifact in thunderstore/build by SHA-256; the freshly built ZIP is validated by content and is never kept or uploaded.'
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
                $destination = Get-PackageArtifactPath -Package $package
                # Evidence first: an existing durable artifact must still match its
                # recorded approved identity before any replacement is considered.
                if (Test-Path -LiteralPath $destination -PathType Leaf) {
                    Assert-ApprovedArtifactIntegrity -Package $package -ArtifactPath $destination -Context 'Build'
                }
                # Finding 16 requirement 3: a non-superseded recorded approved hash
                # must match the newly built bytes unless -RecordArtifact approves.
                Assert-BuiltArtifactMatchesRecord -Package $package -BuiltZipPath $zipPath -ApproveNow $RecordApprovedArtifact | Out-Null
                # Finding 16 requirement 2: no silent same-version replacement.
                $destination = Assert-ArtifactReplacementAllowed -Package $package -CandidateZipPath $zipPath -AllowReplace $ReplaceApprovedArtifact
                Copy-Item -LiteralPath $zipPath -Destination $destination -Force
                $kept = Get-PackageArtifactIdentity -Path $destination
                $built = Get-PackageArtifactIdentity -Path $zipPath
                if ($kept.Sha256 -ne $built.Sha256 -or $kept.Size -ne $built.Size) {
                    throw ("Could not copy the validated package ZIP to '" + $destination + "' (built sha256=" + $built.Sha256 + ", kept sha256=" + $kept.Sha256 + ").")
                }
                Write-Host ("PACKAGE BUILD PASSED: validated ZIP kept at '" + $destination + "' (sha256=" + $kept.Sha256 + " size=" + $kept.Size + " bytes); nothing was uploaded.")
                if ($RecordApprovedArtifact) {
                    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $repoRoot
                    Set-ApprovedArtifactRecord -Registry $registry -Version $package.Version -File $kept.FileName -Size $kept.Size -Sha256 $kept.Sha256
                    Write-ApprovedArtifactsRegistry -RepoRoot $repoRoot -Registry $registry
                    Write-Host ("APPROVED ARTIFACT RECORDED: version=" + $package.Version + " file=" + $kept.FileName + " size=" + $kept.Size + " bytes sha256=" + $kept.Sha256 + " (explicit -RecordArtifact approval).")
                } else {
                    $registry = Read-ApprovedArtifactsRegistry -RepoRoot $repoRoot
                    if ($null -eq (Get-ApprovedArtifactRecord -Registry $registry -Version $package.Version)) {
                        Write-Host ("NOTE: no approved-artifact record exists for version " + $package.Version + " yet; run -Build -RecordArtifact (or -RecordArtifact) after inspecting this ZIP to approve it.")
                    }
                }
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
            # Finding 16: protect the recorded evidence and never silently upload
            # package content that differs from the approved artifact.
            $approvedArtifactPath = Get-PackageArtifactPath -Package $package
            if (Test-Path -LiteralPath $approvedArtifactPath -PathType Leaf) {
                Assert-ApprovedArtifactIntegrity -Package $package -ArtifactPath $approvedArtifactPath -Context 'Publish'
            }
            Assert-PublishContentMatchesApprovedArtifact -Package $package -BuiltZipPath $zipPath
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
        $publishExitCode = Invoke-ThunderstorePublish -ExplicitToken $Token -AllowTokenArgv ([bool]$AllowTokenArgv) -PromptForToken ([bool]$PromptForToken) -CheckOnly ([bool]$Check) -BuildOnly ([bool]$Build) -AccountCheckOnly ([bool]$CheckAccount) -ReplaceApprovedArtifact ([bool]$ReplaceArtifact) -RecordApprovedArtifact ([bool]$RecordArtifact)
    } catch {
        Write-Host ("ERROR: " + $_.Exception.Message)
        $publishExitCode = 1
    }
    exit $publishExitCode
}
