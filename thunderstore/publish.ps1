<#
.SYNOPSIS
    Builds and publishes SizeScoreMod to Thunderstore.

.DESCRIPTION
    The service-account token is resolved in this order and is never stored in the
    repository:
      1. -Token parameter
      2. $env:THUNDERSTORE_TOKEN
      3. user environment variable THUNDERSTORE_TOKEN (registry, set by
         [Environment]::SetEnvironmentVariable('THUNDERSTORE_TOKEN', '<token>', 'User'))
      4. machine environment variable THUNDERSTORE_TOKEN

    Usage:
      .\thunderstore\publish.ps1          # build and publish the version in thunderstore.toml
      .\thunderstore\publish.ps1 -Check   # only validate the token and the namespace
#>
param(
    [string]$Token,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$dotnetTools = Join-Path $env:USERPROFILE '.dotnet\tools'
if ($env:PATH -notlike "*$dotnetTools*") {
    $env:PATH = "$env:PATH;$dotnetTools"
}

function Resolve-ThunderstoreToken {
    param([string]$Explicit)
    if ($Explicit) { return $Explicit }
    if ($env:THUNDERSTORE_TOKEN) { return $env:THUNDERSTORE_TOKEN }
    foreach ($scope in @('User', 'Machine')) {
        $value = [Environment]::GetEnvironmentVariable('THUNDERSTORE_TOKEN', $scope)
        if ($value) { return $value }
    }
    return $null
}

$Token = Resolve-ThunderstoreToken -Explicit $Token
if (-not $Token) {
    throw ("Thunderstore token not found. Set the user environment variable THUNDERSTORE_TOKEN " +
        "(see thunderstore/PUBLISHING.md) or pass -Token.")
}

# Validate the token and learn which team it belongs to: that team is the package namespace.
$headers = @{ Authorization = "Bearer $Token" }
try {
    $user = Invoke-RestMethod -Uri 'https://thunderstore.io/api/experimental/current-user/' `
        -Headers $headers -Method Get -TimeoutSec 30
} catch {
    throw ("Thunderstore rejected the token or the API is unreachable: " + $_.Exception.Message)
}
Write-Host ("Token OK: {0}; team(s): {1}" -f $user.username, ($user.teams -join ', '))

$tomlPath = Join-Path $repoRoot 'thunderstore.toml'
$toml = Get-Content -LiteralPath $tomlPath -Raw
$namespace = [regex]::Match($toml, '(?m)^namespace\s*=\s*"([^"]+)"').Groups[1].Value
$version = [regex]::Match($toml, '(?m)^versionNumber\s*=\s*"([^"]+)"').Groups[1].Value
$communities = [regex]::Match($toml, '(?m)^communities\s*=\s*\[([^\]]+)\]').Groups[1].Value
Write-Host ("Package: {0}-SizeScoreMod {1}; community(ies): {2}" -f $namespace, $version, $communities)

if ($user.teams -notcontains $namespace) {
    throw ("The token belongs to team(s) [{0}], but thunderstore.toml publishes as '{1}'. " +
        "Update the namespace or use a token from the right team.") -f ($user.teams -join ', '), $namespace
}

if ($Check) {
    Write-Host 'Check complete: token and namespace are valid, nothing was published.'
    exit 0
}

$tcli = Get-Command tcli -ErrorAction SilentlyContinue
if (-not $tcli) {
    throw "Thunderstore CLI (tcli) is not installed. Run: dotnet tool install --global tcli"
}

Push-Location $repoRoot
try {
    tcli publish --token $Token
    if ($LASTEXITCODE -ne 0) { throw "tcli publish failed with exit code $LASTEXITCODE" }
} finally {
    Pop-Location
}

Write-Host ("Published: https://thunderstore.io/c/meccha-chameleon/p/{0}/SizeScoreMod/" -f $namespace)
