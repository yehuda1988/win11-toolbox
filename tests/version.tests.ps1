# The version has one source: version.txt. This checks that the script's fallback literal,
# which is what a source run through Start.bat reports, agrees with it.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$version = (Get-Content (Join-Path $root 'version.txt') -Raw).Trim()
if ($version -notmatch '^[0-9]+\.[0-9]+$') { Write-Host "version.txt is not major.minor: '$version'"; exit 1 }

$script = Get-Content (Join-Path $root 'Win11Toolbox.ps1') -Raw
$m = [regex]::Match($script, "else\s*\{\s*'([0-9]+\.[0-9]+)'\s*\}")
if (-not $m.Success) { Write-Host 'the version fallback line was not found in Win11Toolbox.ps1'; exit 1 }
if ($m.Groups[1].Value -ne $version) {
    Write-Host ("version.txt says $version but Win11Toolbox.ps1 falls back to " + $m.Groups[1].Value)
    exit 1
}
Write-Host "version: $version"
