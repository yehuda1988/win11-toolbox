# Wi-Fi parsing tests: English and Hebrew netsh output.
# Run: pwsh -NoProfile -File tests/wifi-parse.tests.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$env:WIN11TOOLBOX_MODE = 'lib'
. (Join-Path $root 'Win11Toolbox.ps1')

$english = @'
    Name                   : Wi-Fi
    Description            : Intel(R) Wi-Fi 6 AX201 160MHz
    GUID                   : 1a2b3c4d-0000-0000-0000-000000000000
    Physical address       : aa:bb:cc:dd:ee:ff
    Interface type         : Primary
    State                  : connected
    SSID                   : HomeNet
    BSSID                  : 11:22:33:44:55:66
    Network type           : Infrastructure
    Radio type             : 802.11ax
    Authentication         : WPA2-Personal
    Cipher                 : CCMP
    Channel                : 36
    Receive rate (Mbps)    : 1201
    Transmit rate (Mbps)   : 1201
    Signal                 : 82%
    Profile                : HomeNet
'@ -split "`n"

$hebrew = @'
    שם                     : Wi-Fi
    תיאור                  : Intel(R) Wi-Fi 6 AX201 160MHz
    GUID                   : 1a2b3c4d-0000-0000-0000-000000000000
    כתובת פיזית            : aa:bb:cc:dd:ee:ff
    סוג ממשק               : Primary
    מצב                    : connected
    SSID                   : HomeNet
    BSSID                  : 11:22:33:44:55:66
    סוג רשת                : Infrastructure
    סוג רדיו               : 802.11ax
    אימות                  : WPA2-Personal
    צופן                   : CCMP
    ערוץ                   : 36
    קצב קבלה (Mbps)        : 1201
    קצב שידור (Mbps)       : 1201
    קליטה                  : 82%
    פרופיל                 : HomeNet
'@ -split "`n"

$failed = 0
function Assert-Equal($name, $actual, $expected) {
    if ("$actual" -eq "$expected") { Write-Host ("  PASS  {0} = {1}" -f $name, $actual) }
    else { Write-Host ("  FAIL  {0}: got '{1}', expected '{2}'" -f $name, $actual, $expected); $script:failed++ }
}

foreach ($case in @(@{ Name = 'English'; Lines = $english }, @{ Name = 'Hebrew'; Lines = $hebrew })) {
    Write-Host ("[{0} netsh output]" -f $case.Name)
    $r = ConvertFrom-NetshWlan -Lines $case.Lines
    if (-not $r) { Write-Host "  FAIL  parser returned null"; $failed++; continue }
    Assert-Equal 'Ssid'    $r.Ssid    'HomeNet'
    Assert-Equal 'Bssid'   $r.Bssid   '11:22:33:44:55:66'
    Assert-Equal 'Channel' $r.Channel '36'
    Assert-Equal 'Signal'  $r.Signal  '82'
    Assert-Equal 'Radio'   $r.Radio   '802.11ax'
}

# adapter MAC must never be reported as the BSSID
$r2 = ConvertFrom-NetshWlan -Lines $english
if ($r2.Bssid -eq 'aa:bb:cc:dd:ee:ff') { Write-Host "  FAIL  BSSID is the adapter MAC"; $failed++ }
else { Write-Host "  PASS  BSSID is not the adapter MAC" }

# adapter name must never be reported as the SSID
if ($r2.Ssid -eq 'Wi-Fi') { Write-Host "  FAIL  SSID is the adapter name"; $failed++ }
else { Write-Host "  PASS  SSID is not the adapter name" }

# disconnected output returns null
$disc = @'
    Name                   : Wi-Fi
    State                  : disconnected
'@ -split "`n"
$r3 = ConvertFrom-NetshWlan -Lines $disc
if ($null -eq $r3) { Write-Host "  PASS  disconnected returns null" } else { Write-Host "  FAIL  disconnected should return null"; $failed++ }

Write-Host ""
if ($failed -gt 0) { Write-Host ("FAILED: {0} check(s)" -f $failed); exit 1 }
Write-Host "ALL PASS"
