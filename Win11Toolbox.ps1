#requires -Version 5.1
<#
    Win11Toolbox 2.0  -  read-only inspection tool for Windows 11

    What it does: reads system information and shows it in a tabbed UI with live values,
                and can also produce an HTML report.
    What it does not do: it changes no settings, deletes nothing, installs nothing, downloads nothing and sends nothing anywhere.

    Running:
        Start.bat                                  graphical UI
        powershell -File Win11Toolbox.ps1 -Cli     full collection + HTML report (no UI)

    Note: WMI/CIM reads are wrapped in try/catch. If something is unavailable (for example admin rights,
          or hardware that exposes no sensor), the tool carries on and marks it "Unavailable" instead of failing.
#>

[CmdletBinding()]
param(
    [switch]$Cli,
    [string]$OutDir,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:AppTitle     = 'Windows 11 Toolbox'
$script:Version      = '2.0'
$script:ReadOnlyNote = 'Read-only: the tool changes no settings, deletes no files and installs nothing.'
$script:Data         = @{}
$script:Findings     = New-Object System.Collections.ArrayList
$script:Errors       = New-Object System.Collections.ArrayList
$script:Collected    = @{}
$script:LogPath      = $null
$script:UI           = @{}

# When run from the EXE, the report path comes from an environment variable
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:WIN11TOOLBOX_OUTDIR)) { $OutDir = $env:WIN11TOOLBOX_OUTDIR }
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { $OutDir = (Get-Location).Path } else { $OutDir = $PSScriptRoot }
    $OutDir = Join-Path -Path $OutDir -ChildPath 'Reports'
}
$script:OutDir = $OutDir

# ============================================================
#  Helpers
# ============================================================

function Write-Log {
    param([string]$Message)
    try {
        if (-not $script:LogPath) {
            if (-not (Test-Path -LiteralPath $script:OutDir)) {
                New-Item -ItemType Directory -Path $script:OutDir -Force | Out-Null
            }
            $script:LogPath = Join-Path -Path $script:OutDir -ChildPath 'toolbox.log'
        }
        $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
}

function Try-Collect {
    param(
        [scriptblock]$Action,
        [string]$Label = 'collect'
    )
    try {
        return (& $Action)
    } catch {
        $msg = $_.Exception.Message
        $null = $script:Errors.Add(('{0}: {1}' -f $Label, $msg))
        Write-Log ('{0} failed: {1}' -f $Label, $msg)
        return $null
    }
}

function Esc {
    param($Text)
    if ($null -eq $Text) { return '' }
    $s = [string]$Text
    if ($s.Length -eq 0) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($s)
}

function Fmt-Bytes {
    param($Bytes, [int]$Decimals = 1)
    if ($null -eq $Bytes) { return '-' }
    try { $b = [double]$Bytes } catch { return '-' }
    if ($b -le 0) { return '0 B' }
    $units = @('B', 'KB', 'MB', 'GB', 'TB', 'PB')
    $i = 0
    $v = $b
    while ($v -ge 1024 -and $i -lt ($units.Count - 1)) { $v = $v / 1024; $i++ }
    $fmt = '{0:N' + $Decimals + '} {1}'
    return ([string][char]0x200E + ($fmt -f $v, $units[$i]))
}

function Fmt-Num {
    param($Value, [int]$Decimals = 1, [string]$Suffix = '')
    if ($null -eq $Value) { return '-' }
    try {
        $fmt = '{0:N' + $Decimals + '}'
        $s = $fmt -f [double]$Value
    } catch { return '-' }
    if ($Suffix) { return ($s + ' ' + $Suffix) }
    return $s
}

# LRM (U+200E) before a numeric value with an English unit, kept for RTL contexts
function Ltr {
    param($Text)
    if ($null -eq $Text) { return '' }
    return ([string][char]0x200E + [string]$Text)
}

function Get-HealthName {
    param($Value)
    $v = [string]$Value
    if ([string]::IsNullOrWhiteSpace($v)) { return 'Unknown' }
    switch ($v) {
        'Healthy'   { return 'OK' }
        'Warning'   { return 'Warning' }
        'Unhealthy' { return 'Faulty' }
        'Unknown'   { return 'Unknown' }
        default     { return $v }
    }
}

function Fmt-SensorValue {
    param($Value, [string]$Unit)
    $dec = 1
    if ($Unit -eq 'RPM') { $dec = 0 }
    $s = Fmt-Num $Value $dec
    if ($Unit -eq '%' -or $Unit -eq '°C') { return (Ltr ($s + $Unit)) }
    if ([string]::IsNullOrWhiteSpace($Unit)) { return (Ltr $s) }
    return (Ltr ($s + ' ' + $Unit))
}

function Fmt-UptimeShort {
    param($Span)
    if ($null -eq $Span) { return '-' }
    try {
        $t = [TimeSpan]$Span
        if ($t.TotalDays -ge 1) { return ('{0} days {1} hours' -f $t.Days, $t.Hours) }
        return ('{0} hours {1} minutes' -f $t.Hours, $t.Minutes)
    } catch { return '-' }
}

function Fmt-Date {
    param($Value)
    if ($null -eq $Value) { return '-' }
    try { return ([datetime]$Value).ToString('dd/MM/yyyy HH:mm') } catch { return '-' }
}

function Fmt-DateOnly {
    param($Value)
    if ($null -eq $Value) { return '-' }
    $txt = [string]$Value
    # WMI/CIM format: yyyyMMddHHmmss.ffffff+zzz
    if ($txt -match '^(\d{4})(\d{2})(\d{2})') { return ($Matches[3] + '/' + $Matches[2] + '/' + $Matches[1]) }
    try { return ([datetime]$Value).ToString('dd/MM/yyyy') } catch { return '-' }
}

function Fmt-Uptime {
    param($Span)
    if ($null -eq $Span) { return '-' }
    try {
        $t = [TimeSpan]$Span
        return ('{0} days, {1} hours, {2} minutes' -f $t.Days, $t.Hours, $t.Minutes)
    } catch { return '-' }
}

function Test-Admin {
    try {
        $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object System.Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Test-TcpPort {
    param([string]$TargetHost, [int]$Port = 443, [int]$TimeoutMs = 1500)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $iar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if (-not $ok) { return [pscustomobject]@{ Ok = $false; Ms = $TimeoutMs } }
        $client.EndConnect($iar)
        $sw.Stop()
        return [pscustomobject]@{ Ok = $true; Ms = [int]$sw.ElapsedMilliseconds }
    } catch {
        return [pscustomobject]@{ Ok = $false; Ms = -1 }
    } finally {
        try { $client.Close() } catch { }
    }
}

function Add-Finding {
    param(
        [ValidateSet('red', 'amber', 'green', 'info')][string]$Level,
        [string]$Area,
        [string]$Text,
        [string]$Detail = ''
    )
    $null = $script:Findings.Add([pscustomobject]@{
        Level  = $Level
        Area   = $Area
        Text   = $Text
        Detail = $Detail
    })
}

function Get-FindingWeight {
    param([string]$Level)
    switch ($Level) {
        'red'   { return 0 }
        'amber' { return 1 }
        'info'  { return 2 }
        'green' { return 3 }
        default { return 4 }
    }
}

function Get-SortedFindings {
    return @($script:Findings | Sort-Object -Property @{ Expression = { Get-FindingWeight $_.Level } })
}

# ============================================================
#  Future extension: actions (unused in this version)
#  The tool is read-only. Any action added later (ending a process,
#  cleaning files, disabling a startup item) must go through this function:
#  it asks the user for explicit confirmation and returns $true only if they agreed.
# ============================================================

function Invoke-ConfirmedAction {
    param(
        [string]$Title,
        [string]$Message,
        [scriptblock]$Action
    )
    if (-not $Action) { return $false }
    Add-Type -AssemblyName System.Windows.Forms
    $answer = [System.Windows.Forms.MessageBox]::Show(
        ($Message + "`r`n`r`nThis action will change something on the computer. Continue?"),
        $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log ('action cancelled: ' + $Title)
        return $false
    }
    try {
        & $Action
        Write-Log ('action done: ' + $Title)
        return $true
    } catch {
        Write-Log ('action failed: ' + $Title + ' - ' + $_.Exception.Message)
        return $false
    }
}

# ============================================================
#  Collect: system
# ============================================================

# Short-lived cache for one scan: avoids duplicate WMI queries on the same objects
# (Win32_ComputerSystem is read in three places, Win32_OperatingSystem in two).
$script:CimCache = @{}

function Clear-CimCache {
    $script:CimCache = @{}
}

function Get-CimCached {
    param(
        [string]$ClassName,
        [string]$Filter = ''
    )
    $key = $ClassName + '|' + $Filter
    if ($script:CimCache.ContainsKey($key)) { return $script:CimCache[$key] }
    $val = $null
    if ($Filter) {
        $val = Try-Collect { Get-CimInstance -ClassName $ClassName -Filter $Filter -ErrorAction Stop } $ClassName
    } else {
        $val = Try-Collect { Get-CimInstance -ClassName $ClassName -ErrorAction Stop } $ClassName
    }
    $script:CimCache[$key] = $val
    return $val
}

function Collect-System {
    $s = @{}
    $os = Get-CimCached -ClassName 'Win32_OperatingSystem'
    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'

    $s.ComputerName = $env:COMPUTERNAME
    $s.UserName     = $env:USERNAME
    $s.UserDomain   = $env:USERDOMAIN
    $s.IsAdmin      = Test-Admin
    $s.PsVersion    = $PSVersionTable.PSVersion.ToString()

    if ($os) {
        $s.OsCaption    = $os.Caption
        $s.OsVersion    = $os.Version
        $s.OsBuild      = [string]$os.BuildNumber
        $s.InstallDate  = $os.InstallDate
        $s.LastBoot     = $os.LastBootUpTime
        $s.TotalRam     = [double]$os.TotalVisibleMemorySize * 1KB
        $s.FreeRam      = [double]$os.FreePhysicalMemory * 1KB
        $s.OsArch       = $os.OSArchitecture
        if ($os.LastBootUpTime) { $s.UpTime = (Get-Date) - [datetime]$os.LastBootUpTime }
    }

    if ($cs) {
        $s.Manufacturer        = $cs.Manufacturer
        $s.Model               = $cs.Model
        $s.Domain              = $cs.Domain
        $s.LogicalProcessors   = $cs.NumberOfLogicalProcessors
        $s.PhysicalProcessors  = $cs.NumberOfProcessors
        $s.PcSystemType        = $cs.PCSystemType
        $s.TotalPhysicalMemory = $cs.TotalPhysicalMemory
    }

    $s.DisplayVersion = Try-Collect { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name DisplayVersion -ErrorAction Stop).DisplayVersion } 'DisplayVersion'
    $s.ProductName    = Try-Collect { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name ProductName -ErrorAction Stop).ProductName } 'ProductName'
    $s.TimeZone       = Try-Collect { (Get-TimeZone).DisplayName } 'TimeZone'

    if ($s.TotalRam -and $s.TotalRam -gt 0) {
        $s.RamUsedPct = [math]::Round(100 - (($s.FreeRam / $s.TotalRam) * 100), 1)
    } else {
        $s.RamUsedPct = $null
    }

    if ($s.RamUsedPct -ne $null) {
        if ($s.RamUsedPct -ge 90) {
            Add-Finding 'red' 'System' ('RAM is nearly full: {0}% used' -f $s.RamUsedPct)
        } elseif ($s.RamUsedPct -ge 80) {
            Add-Finding 'amber' 'System' ('RAM usage is high: {0}%' -f $s.RamUsedPct)
        }
    }

    if ($s.UpTime -and $s.UpTime.TotalDays -ge 30) {
        Add-Finding 'info' 'System' ('The machine has been up {0} days, a restart is worthwhile' -f $s.UpTime.Days)
    }

    if (-not $s.IsAdmin) {
        Add-Finding 'info' 'Privileges' 'The tool is running without administrator rights: some hardware, SMART and fan data will be unavailable'
    }

    return $s
}

# ============================================================
#  Collect: storage
# ============================================================

function Collect-Storage {
    $r = @{}
    $r.Volumes = @()
    $r.Disks   = @()
    $r.Smart   = @()

    $vols = Try-Collect { Get-Volume -ErrorAction Stop } 'Get-Volume'
    if ($vols) {
        $wanted = @('Fixed', 'Removable')
        foreach ($v in ($vols | Where-Object { $wanted -contains [string]$_.DriveType } | Sort-Object DriveLetter)) {
            $size = 0
            $free = 0
            if ($v.Size) { $size = [double]$v.Size }
            if ($v.SizeRemaining) { $free = [double]$v.SizeRemaining }
            $usedPct = 0
            if ($size -gt 0) { $usedPct = [math]::Round((($size - $free) / $size) * 100, 1) }
            $letter = '-'
            $hasLetter = $false
            if ($v.DriveLetter) { $letter = ([string]$v.DriveLetter) + ':'; $hasLetter = $true }
            $r.Volumes += [pscustomobject]@{
                Letter   = $letter
                HasLetter = $hasLetter
                Label    = [string]$v.FileSystemLabel
                Fs       = [string]$v.FileSystem
                Type     = [string]$v.DriveType
                Size     = $size
                Free     = $free
                UsedPct  = $usedPct
                Health   = [string]$v.HealthStatus
            }
        }
    } else {
        $lds = Try-Collect { Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop } 'Win32_LogicalDisk'
        if ($lds) {
            foreach ($v in $lds) {
                $size = [double]$v.Size
                $free = [double]$v.FreeSpace
                $usedPct = 0
                if ($size -gt 0) { $usedPct = [math]::Round((($size - $free) / $size) * 100, 1) }
                $r.Volumes += [pscustomobject]@{
                    Letter  = [string]$v.DeviceID
                    HasLetter = $true
                    Label   = [string]$v.VolumeName
                    Fs      = [string]$v.FileSystem
                    Type    = 'Fixed'
                    Size    = $size
                    Free    = $free
                    UsedPct = $usedPct
                    Health  = 'Unknown'
                }
            }
        }
    }

    $pd = Try-Collect { Get-PhysicalDisk -ErrorAction Stop } 'Get-PhysicalDisk'
    if ($pd) {
        foreach ($d in $pd) {
            $rel = $null
            try { $rel = Get-StorageReliabilityCounter -PhysicalDisk $d -ErrorAction Stop } catch { }
            $item = [pscustomobject]@{
                Name     = [string]$d.FriendlyName
                Media    = [string]$d.MediaType
                Bus      = [string]$d.BusType
                Size     = [double]$d.Size
                Health   = [string]$d.HealthStatus
                OpStatus = (@($d.OperationalStatus) -join ', ')
                Wear     = $null
                Temp     = $null
                Hours    = $null
                ReadErr  = $null
                WriteErr = $null
            }
            if ($rel) {
                if ($null -ne $rel.Wear) { $item.Wear = [int]$rel.Wear }
                if ($null -ne $rel.Temperature) { $item.Temp = [int]$rel.Temperature }
                if ($null -ne $rel.PowerOnHours) { $item.Hours = [int64]$rel.PowerOnHours }
                if ($null -ne $rel.ReadErrorsTotal) { $item.ReadErr = [int64]$rel.ReadErrorsTotal }
                if ($null -ne $rel.WriteErrorsTotal) { $item.WriteErr = [int64]$rel.WriteErrorsTotal }
            }
            $r.Disks += $item
        }
    }

    $smart = Try-Collect { Get-CimInstance -Namespace 'root/wmi' -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop } 'SMART'
    if ($smart) {
        foreach ($sm in $smart) {
            $r.Smart += [pscustomobject]@{
                Instance      = [string]$sm.InstanceName
                PredictFailure = [bool]$sm.PredictFailure
                Reason        = [string]$sm.Reason
            }
        }
    }

    # Findings
    foreach ($v in $r.Volumes) {
        if ($v.Size -le 0) { continue }
        # System partitions without a drive letter (EFI/recovery) are noise, not findings
        if (-not $v.HasLetter) { continue }
        if ($v.UsedPct -ge 92) {
            Add-Finding 'red' 'Storage' ('Drive {0} is nearly full: {1}% used, {2} free' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        } elseif ($v.UsedPct -ge 85) {
            Add-Finding 'amber' 'Storage' ('Drive {0} is filling up: {1}% used, {2} free' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        }
        if ($v.Health -and $v.Health -ne 'Healthy' -and $v.Health -ne 'Unknown') {
            Add-Finding 'red' 'Storage' ('Drive {0} reports state {1}' -f $v.Letter, $v.Health)
        }
    }

    foreach ($d in $r.Disks) {
        if ($d.Health -and $d.Health -ne 'Healthy' -and $d.Health -ne 'Unknown') {
            Add-Finding 'red' 'Storage' ('Disk {0} reports state {1} ({2})' -f $d.Name, $d.Health, $d.OpStatus)
        }
        if ($null -ne $d.Wear) {
            if ($d.Wear -ge 80) {
                Add-Finding 'red' 'Storage' ('Disk {0}: {1}% wear - time to replace' -f $d.Name, $d.Wear)
            } elseif ($d.Wear -ge 60) {
                Add-Finding 'amber' 'Storage' ('Disk {0}: {1}% wear - plan a replacement' -f $d.Name, $d.Wear)
            }
        }
        if ($null -ne $d.Temp -and $d.Temp -ge 70) {
            Add-Finding 'amber' 'Storage' ('Disk {0} is hot: {1}°C' -f $d.Name, $d.Temp)
        }
        if ($null -ne $d.ReadErr -and $d.ReadErr -gt 0) {
            Add-Finding 'amber' 'Storage' ('Disk {0}: {1} read errors' -f $d.Name, $d.ReadErr)
        }
    }

    foreach ($sm in $r.Smart) {
        if ($sm.PredictFailure) {
            Add-Finding 'red' 'Storage' ('SMART reports a predicted disk failure ({0})' -f $sm.Instance)
        }
    }

    if ($r.Disks.Count -gt 0 -and $null -eq $r.Disks[0].Wear) {
        $r.Note = 'Wear and temperature data are available only when running as admin, and only on disks that expose it.'
    } else {
        $r.Note = ''
    }

    return $r
}

# GPU memory: Win32_VideoController.AdapterRAM is a 32-bit value, so it saturates
# at 4 GB. The display class registry key holds the real size in qwMemorySize (QWORD).
function Get-GpuMemoryMap {
    $map = @{}
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    try {
        foreach ($key in (Get-ChildItem -Path $base -ErrorAction Stop)) {
            try {
                $props = Get-ItemProperty -Path $key.PSPath -ErrorAction Stop
                if ($null -eq $props) { continue }
                $qw = $props.'HardwareInformation.qwMemorySize'
                if ($null -eq $qw) { continue }
                $name = [string]$props.DriverDesc
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                $map[$name] = [int64]$qw
            } catch { Log ('gpu key read failed: ' + $_.Exception.Message) }
        }
    } catch { Log ('gpu registry read failed: ' + $_.Exception.Message) }
    return $map
}

# ============================================================
#  Collect: hardware
# ============================================================

function Get-MemoryTypeName {
    param($Code)
    if ($null -eq $Code) { return '-' }
    $map = @{
        20 = 'DDR'
        21 = 'DDR2'
        22 = 'DDR2 FB-DIMM'
        24 = 'DDR3'
        26 = 'DDR4'
        27 = 'LPDDR'
        28 = 'LPDDR2'
        29 = 'LPDDR3'
        30 = 'LPDDR4'
        34 = 'DDR5'
        35 = 'LPDDR5'
        0  = 'Unknown'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('Type {0}' -f $k)
}

function Get-FormFactorName {
    param($Code)
    if ($null -eq $Code) { return '-' }
    $map = @{
        8  = 'DIMM'
        12 = 'SODIMM'
        13 = 'SRIMM'
        11 = 'RIMM'
        0  = 'Unknown'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('Shape {0}' -f $k)
}

function Get-PnpErrorName {
    param($Code)
    $map = @{
        1  = 'Device is misconfigured'
        3  = 'Corrupt driver'
        10 = 'Device fails to start'
        12 = 'No free resources'
        14 = 'Needs a restart'
        18 = 'The driver needs to be reinstalled'
        19 = 'Corrupt registry entry'
        21 = 'System pending removal'
        22 = 'Device disabled'
        24 = 'Device missing or faulty'
        28 = 'Driver not installed'
        31 = 'Driver load failed'
        32 = 'Driver service is disabled'
        37 = 'Driver did not initialise'
        39 = 'Driver is corrupt or missing'
        43 = 'Device reported a fault'
        45 = 'Device is currently disconnected'
    }
    $k = 0
    try { $k = [int]$Code } catch { return [string]$Code }
    if ($map.ContainsKey($k)) { return ('{0} ({1})' -f $map[$k], $k) }
    return ('Error code {0}' -f $k)
}

function Collect-Hardware {
    $h = @{}
    $h.RamModules      = @()
    $h.Gpus            = @()
    $h.Nics            = @()
    $h.ProblemDevices  = @()
    $h.RamSlotsTotal   = $null
    $h.RamSlotsUsed    = $null
    $h.Battery         = $null

    $cpu = Try-Collect { Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop } 'Win32_Processor'
    if ($cpu) {
        $c = @($cpu)[0]
        $h.Cpu = [pscustomobject]@{
            Name          = ([string]$c.Name).Trim()
            Cores         = $c.NumberOfCores
            Threads       = $c.NumberOfLogicalProcessors
            MaxClockMHz   = $c.MaxClockSpeed
            Socket        = [string]$c.SocketDesignation
            Manufacturer  = [string]$c.Manufacturer
            Virtualization = [string]$c.VirtualizationFirmwareEnabled
        }
    }

    $board = Try-Collect { Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop } 'Win32_BaseBoard'
    if ($board) {
        $h.Board = [pscustomobject]@{
            Manufacturer = [string]$board.Manufacturer
            Product      = [string]$board.Product
            Version      = [string]$board.Version
            Serial       = [string]$board.SerialNumber
        }
    }

    $bios = Try-Collect { Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop } 'Win32_BIOS'
    if ($bios) {
        $h.Bios = [pscustomobject]@{
            Manufacturer = [string]$bios.Manufacturer
            Version      = [string]$bios.SMBIOSBIOSVersion
            ReleaseDate  = $bios.ReleaseDate
            Serial       = [string]$bios.SerialNumber
        }
    }

    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'
    if ($cs) {
        $h.SystemModel = ('{0} {1}' -f $cs.Manufacturer, $cs.Model).Trim()
        $h.IsLaptop = ($cs.PCSystemType -eq 2)
    }

    $mem = Try-Collect { Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop } 'Win32_PhysicalMemory'
    if ($mem) {
        foreach ($m in $mem) {
            $capGb = 0
            if ($m.Capacity) { $capGb = [math]::Round(([double]$m.Capacity / 1GB), 0) }
            $h.RamModules += [pscustomobject]@{
                Slot         = [string]$m.DeviceLocator
                SizeGB       = $capGb
                SpeedMHz     = $m.Speed
                ConfiguredMHz = $m.ConfiguredClockSpeed
                Type         = (Get-MemoryTypeName $m.SMBIOSMemoryType)
                FormFactor   = (Get-FormFactorName $m.FormFactor)
                Manufacturer = [string]$m.Manufacturer
                PartNumber   = ([string]$m.PartNumber).Trim()
            }
        }
        $h.RamSlotsUsed = $h.RamModules.Count
    }

    $arr = Try-Collect { Get-CimInstance -ClassName Win32_PhysicalMemoryArray -ErrorAction Stop } 'Win32_PhysicalMemoryArray'
    if ($arr) {
        $total = 0
        foreach ($a in $arr) { if ($a.MemoryDevices) { $total = $total + [int]$a.MemoryDevices } }
        if ($total -gt 0) { $h.RamSlotsTotal = $total }
    }

    $gpus = Try-Collect { Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop } 'Win32_VideoController'
    if ($gpus) {
        $gpuMem = Get-GpuMemoryMap
        foreach ($g in $gpus) {
            $ram = $g.AdapterRAM
            $key = [string]$g.Name
            if ($gpuMem -and $gpuMem.ContainsKey($key)) { $ram = $gpuMem[$key] }
            $h.Gpus += [pscustomobject]@{
                Name         = [string]$g.Name
                DriverVersion = [string]$g.DriverVersion
                DriverDate   = $g.DriverDate
                AdapterRam   = $ram
                Resolution   = ('{0}x{1} @ {2}Hz' -f $g.CurrentHorizontalResolution, $g.CurrentVerticalResolution, $g.CurrentRefreshRate)
                Status       = [string]$g.Status
            }
        }
    }

    $nics = Try-Collect { Get-CimInstance -ClassName Win32_NetworkAdapter -ErrorAction Stop } 'Win32_NetworkAdapter'
    if ($nics) {
        foreach ($n in ($nics | Where-Object { $_.PhysicalAdapter })) {
            $h.Nics += [pscustomobject]@{
                Name      = [string]$n.Name
                Mac       = [string]$n.MACAddress
                SpeedBps  = $n.Speed
                NetEnabled = $n.NetEnabled
                Type      = [string]$n.AdapterType
            }
        }
    }

    $bat = Try-Collect { Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop } 'Win32_Battery'
    if ($bat) {
        $b = @($bat)[0]
        $design = $null
        $full   = $null
        $cycles = $null
        try { $design = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryStaticData -ErrorAction Stop | Select-Object -First 1).DesignedCapacity } catch { }
        try { $full = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryFullChargedCapacity -ErrorAction Stop | Select-Object -First 1).FullChargedCapacity } catch { }
        try { $cycles = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryCycleCount -ErrorAction Stop | Select-Object -First 1).CycleCount } catch { }
        $wear = $null
        if ($design -and $full -and [double]$design -gt 0) {
            $wear = [math]::Round(100 - (([double]$full / [double]$design) * 100), 0)
        }
        $h.Battery = [pscustomobject]@{
            Name        = [string]$b.Name
            ChargePct   = $b.EstimatedChargeRemaining
            Status      = [string]$b.BatteryStatus
            DesignMWh   = $design
            FullMWh     = $full
            WearPct     = $wear
            Cycles      = $cycles
        }
        if ($wear -ne $null -and $wear -ge 30) {
            Add-Finding 'amber' 'Hardware' ('Battery wear {0}% - battery time is shorter' -f $wear)
        }
    }

    $pnp = Get-CimCached -ClassName 'Win32_PnPEntity' -Filter 'ConfigManagerErrorCode <> 0'
    if ($pnp) {
        foreach ($p in @($pnp)) {
            $h.ProblemDevices += [pscustomobject]@{
                Name    = [string]$p.Name
                Class   = [string]$p.PNPClass
                Code    = [int]$p.ConfigManagerErrorCode
                Meaning = (Get-PnpErrorName $p.ConfigManagerErrorCode)
                DeviceId = [string]$p.DeviceID
            }
        }
        foreach ($p in $h.ProblemDevices) {
            $lvl = 'amber'
            if ($p.Code -eq 28 -or $p.Code -eq 43 -or $p.Code -eq 10) { $lvl = 'red' }
            Add-Finding $lvl 'Devices' ('{0}: {1}' -f $p.Name, $p.Meaning)
        }
    }

    if ($h.RamSlotsTotal -and $h.RamSlotsUsed -and $h.RamSlotsTotal -gt $h.RamSlotsUsed) {
        Add-Finding 'info' 'Hardware' ('{0} of {1} memory slots are free - RAM can be expanded' -f ($h.RamSlotsTotal - $h.RamSlotsUsed), $h.RamSlotsTotal)
    }

    return $h
}


# ============================================================
#  Collect: cooling and fans
# ============================================================

function Collect-Cooling {
    $c = @{}
    $c.Available = $false
    $c.Source    = ''
    $c.Sensors   = @()
    $c.Note      = ''

    $namespaces = @('root/LibreHardwareMonitor', 'root/OpenHardwareMonitor')
    $classNames = @('Sensor', 'Sensors')
    foreach ($ns in $namespaces) {
        foreach ($cls in $classNames) {
            $sensors = $null
            try { $sensors = Get-CimInstance -Namespace $ns -ClassName $cls -ErrorAction Stop } catch { $sensors = $null }
            if ($sensors) {
                $list = @()
                foreach ($s in $sensors) {
                    $type = [string]$s.SensorType
                    if ($type -ne 'Temperature' -and $type -ne 'Fan' -and $type -ne 'Power' -and $type -ne 'Load') { continue }
                    $list += [pscustomobject]@{
                        Type  = $type
                        Name  = [string]$s.Name
                        Value = $s.Value
                        Min   = $s.Min
                        Max   = $s.Max
                    }
                }
                if ($list.Count -gt 0) {
                    $c.Available = $true
                    $c.Source    = $ns
                    $c.Sensors   = @($list | Sort-Object -Property Type, Name)
                    break
                }
            }
        }
        if ($c.Available) { break }
    }

    if (-not $c.Available) {
        # Fallback: ACPI thermal zone, usually imprecise but better than nothing
        $tz = $null
        try { $tz = Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop } catch { $tz = $null }
        if ($tz) {
            $list = @()
            $i = 0
            foreach ($t in $tz) {
                $i++
                $celsius = [math]::Round((([double]$t.CurrentTemperature / 10) - 273.15), 1)
                if ($celsius -gt 0 -and $celsius -lt 120) {
                    $list += [pscustomobject]@{
                        Type  = 'Temperature'
                        Name  = ('ACPI thermal zone {0}' -f $i)
                        Value = $celsius
                        Min   = $null
                        Max   = $null
                    }
                }
            }
            if ($list.Count -gt 0) {
                $c.Available = $true
                $c.Source    = 'ACPI'
                $c.Sensors   = $list
            }
        }
    }

    if ($c.Available) {
        $temps = @($c.Sensors | Where-Object { $_.Type -eq 'Temperature' -and $null -ne $_.Value })
        $max = 0
        foreach ($t in $temps) { if ([double]$t.Value -gt $max) { $max = [double]$t.Value } }
        if ($max -ge 95) {
            Add-Finding 'red' 'Cooling' ('Temperature very high: {0}°C' -f $max)
        } elseif ($max -ge 85) {
            Add-Finding 'amber' 'Cooling' ('High temperature: {0}°C' -f $max)
        }
        $fans = @($c.Sensors | Where-Object { $_.Type -eq 'Fan' })
        if ($fans.Count -gt 0) {
            $running = @($fans | Where-Object { $_.Value -and [double]$_.Value -gt 0 })
            if ($running.Count -eq 0 -and $max -ge 70) {
                Add-Finding 'red' 'Cooling' 'Temperature is high and no fan is spinning - check cooling'
            }
        }
    } else {
        $c.Note = 'Fan and temperature sensors are unavailable. LibreHardwareMonitor is not running, or its WMI provider is not enabled.'
        Add-Finding 'info' 'Cooling' 'Fan speeds and temperatures are unavailable without LibreHardwareMonitor (optional)'
    }

    return $c
}

# ============================================================
#  Collect: network
# ============================================================

# Parses the output of "netsh wlan show interfaces".
# Matches by value shape (percent, MAC, GHz, 802.11, Mbps) rather than by label,
# so it also works when Windows shows the labels in another language.
function ConvertFrom-NetshWlan {
    param([string[]]$Lines)

    if (-not $Lines) { return $null }
    $pairs = @()
    foreach ($line in $Lines) {
        if ([string]$line -match '^\s*([^:]{2,60}?)\s*:\s*(.+?)\s*$') {
            $pairs += [pscustomobject]@{ Key = $Matches[1].Trim(); Val = $Matches[2].Trim() }
        }
    }
    if (-not $pairs.Count) { return $null }

    # SSID: prefer the connection profile name, which is language independent.
    # The netsh label "Name"/"שם" is the adapter name ("Wi-Fi"), not the SSID, so it is never used.
    $ssid = ''
    $prof0 = Try-Collect { Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.InterfaceAlias -match 'Wi-?Fi|WLAN|אלחוטי' } | Select-Object -First 1 } 'NetConnectionProfile'
    if ($prof0 -and $prof0.Name) { $ssid = [string]$prof0.Name }
    if (-not $ssid) {
        foreach ($p in $pairs) { if ($p.Key -match '^(SSID|שם הרשת)$') { $ssid = $p.Val; break } }
    }

    $signal = $null
    foreach ($p in $pairs) { if ($p.Val -match '^(\d{1,3})\s*%$') { $signal = [int]$Matches[1]; break } }

    # BSSID: netsh lists "Physical address" (the adapter MAC) before the BSSID line,
    # so match the label first and only fall back to the last MAC-shaped value.
    $macPattern = '^([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}$'
    $bssid = ''
    foreach ($p in $pairs) {
        if ($p.Key -match 'BSSID' -and $p.Val -match $macPattern) { $bssid = $p.Val; break }
    }
    if (-not $bssid) {
        $macs = @()
        foreach ($p in $pairs) {
            if ($p.Key -match 'BSSID') { continue }
            if ($p.Val -match $macPattern) { $macs += $p.Val }
        }
        if ($macs.Count -ge 2) { $bssid = $macs[$macs.Count - 1] }
    }

    $band = ''
    foreach ($p in $pairs) { if ($p.Val -match '^\d+(\.\d+)?\s*(GHz|MHz)$') { $band = $p.Val; break } }

    $radio = ''
    foreach ($p in $pairs) { if ($p.Val -match '802\.11') { $radio = $p.Val; break } }

    $auth = ''
    foreach ($p in $pairs) {
        if ($p.Val -match '^(WPA|WEP|Open|OWE|802\.1X|Enhanced)' -or $p.Val -match 'WPA3|WPA2|WPA\b') { $auth = $p.Val; break }
    }

    $rates = @()
    foreach ($p in $pairs) {
        if ($p.Key -match 'Mbps|rate|קצב' -and $p.Val -match '^(\d+(\.\d+)?)\s*$') { $rates += [double]$Matches[1] }
        elseif ($p.Val -match '^(\d+(\.\d+)?)\s*Mbps') { $rates += [double]$Matches[1] }
    }
    $rxRate = ''
    $txRate = ''
    if ($rates.Count -ge 2) { $rxRate = [string]$rates[0]; $txRate = [string]$rates[1] }
    elseif ($rates.Count -eq 1) { $rxRate = [string]$rates[0] }

    $channel = ''
    foreach ($p in $pairs) {
        if ($p.Key -match 'Channel|ערוץ' -and $p.Val -match '^(\d{1,3})$') { $channel = $Matches[1]; break }
    }
    if (-not $channel) {
        foreach ($p in $pairs) {
            if ($p.Key -match 'SSID|BSSID|MAC|Mbps|%|GHz|MHz|802\.11') { continue }
            if ($p.Val -match '^(\d{1,3})$' -and [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le 233) { $channel = $Matches[1]; break }
        }
    }

    $connected = ($null -ne $signal) -or ($bssid -ne '')
    if (-not $connected) { return $null }
    if (-not $ssid) {
        $prof = Try-Collect { Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.InterfaceAlias -match 'Wi-?Fi|WLAN|אלחוטי' } | Select-Object -First 1 } 'NetConnectionProfile'
        if ($prof -and $prof.Name) { $ssid = [string]$prof.Name }
    }
    if (-not $ssid) { return $null }
    if ($ssid -match '^(מנותק|Disconnected|לא מחובר)$') { return $null }

    return [pscustomobject]@{
        Ssid    = $ssid
        Bssid   = $bssid
        Band    = $band
        Channel = $channel
        Signal  = $signal
        Radio   = $radio
        Auth    = $auth
        RxRate  = $rxRate
        TxRate  = $txRate
    }
}

function Collect-Network {
    $n = @{}
    $n.Adapters = @()
    $n.IpConfigs = @()
    $n.Wifi     = $null
    $n.Checks   = @()
    $n.TotalRx  = 0
    $n.TotalTx  = 0

    $adapters = Try-Collect { Get-NetAdapter -ErrorAction Stop } 'Get-NetAdapter'
    if ($adapters) {
        foreach ($a in $adapters) {
            $n.Adapters += [pscustomobject]@{
                Name        = [string]$a.Name
                Description = [string]$a.InterfaceDescription
                Status      = [string]$a.Status
                LinkSpeed   = [string]$a.LinkSpeed
                Mac         = [string]$a.MacAddress
                Index       = $a.ifIndex
                MediaType   = [string]$a.MediaType
                DriverVer   = [string]$a.DriverVersion
                DriverDate  = $a.DriverDate
            }
        }
    }

    $ips = Try-Collect { Get-NetIPConfiguration -ErrorAction Stop } 'Get-NetIPConfiguration'
    if ($ips) {
        foreach ($i in $ips) {
            $v4 = @()
            foreach ($a in @($i.IPv4Address)) { if ($a.IPAddress) { $v4 += [string]$a.IPAddress } }
            $gw = @()
            foreach ($g in @($i.IPv4DefaultGateway)) { if ($g.NextHop) { $gw += [string]$g.NextHop } }
            $dns = @()
            foreach ($d in @($i.DNSServer)) {
                foreach ($adr in @($d.ServerAddresses)) { if ($adr) { $dns += [string]$adr } }
            }
            $n.IpConfigs += [pscustomobject]@{
                Alias    = [string]$i.InterfaceAlias
                Index    = $i.InterfaceIndex
                IPv4     = ($v4 -join ', ')
                Gateway  = ($gw -join ', ')
                Dns      = ($dns -join ', ')
                IPv6     = (@($i.IPv6Address | ForEach-Object { $_.IPAddress }) -join ', ')
            }
        }
    }

    $stats = Try-Collect { Get-NetAdapterStatistics -ErrorAction Stop } 'Get-NetAdapterStatistics'
    if ($stats) {
        foreach ($st in $stats) {
            $n.TotalRx = $n.TotalRx + [double]$st.ReceivedBytes
            $n.TotalTx = $n.TotalTx + [double]$st.SentBytes
        }
    }

    # Wi-Fi: netsh output is parsed by value shape, not by label - works on localized Windows too
    $wlan = Try-Collect { & netsh wlan show interfaces } 'netsh wlan'
    if ($wlan) {
        $wifi = ConvertFrom-NetshWlan -Lines @($wlan)
        if ($wifi) {
            $n.Wifi = $wifi
            if ($null -ne $wifi.Signal -and $wifi.Signal -lt 40) {
                Add-Finding 'amber' 'Network' ('Weak Wi-Fi signal: {0}% ({1})' -f $wifi.Signal, $wifi.Ssid)
            }
        }
    }

    # Troubleshooting checks
    $gateway = ''
    foreach ($cfg in $n.IpConfigs) {
        if ($cfg.Gateway -and $cfg.Gateway -ne '') { $gateway = ($cfg.Gateway -split ',')[0].Trim(); break }
    }

    if ($gateway) {
        $ok = $false
        try { $ok = [bool](Test-Connection -ComputerName $gateway -Count 1 -Quiet -ErrorAction Stop) } catch { $ok = $false }
        $n.Checks += [pscustomobject]@{
            Name   = 'Default gateway'
            Target = $gateway
            Ok     = $ok
            Detail = 'ping'
        }
        if (-not $ok) { Add-Finding 'red' 'Network' ('No response from the router/gateway ({0})' -f $gateway) }
    } else {
        $n.Checks += [pscustomobject]@{ Name = 'Default gateway'; Target = '-'; Ok = $false; Detail = 'No gateway configured' }
    }

    $dnsOk = $false
    $dnsMs = -1
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $res = [System.Net.Dns]::GetHostAddresses('www.microsoft.com')
        $sw.Stop()
        $dnsMs = [int]$sw.ElapsedMilliseconds
        if ($res -and $res.Count -gt 0) { $dnsOk = $true }
    } catch { $dnsOk = $false }
    $n.Checks += [pscustomobject]@{
        Name   = 'Name resolution (DNS)'
        Target = 'www.microsoft.com'
        Ok     = $dnsOk
        Detail = ('{0} ms' -f $dnsMs)
    }
    if (-not $dnsOk) { Add-Finding 'red' 'Network' 'DNS resolution failed - no browsing even though there is a connection' }

    $tcp = Test-TcpPort -TargetHost '1.1.1.1' -Port 443 -TimeoutMs 2000
    $n.Checks += [pscustomobject]@{
        Name   = 'Internet egress'
        Target = '1.1.1.1:443'
        Ok     = $tcp.Ok
        Detail = ('{0} ms' -f $tcp.Ms)
    }
    if (-not $tcp.Ok) { Add-Finding 'red' 'Network' 'No internet egress (TCP 443 to 1.1.1.1 failed)' }

    return $n
}

# ============================================================
#  Collect: app usage
# ============================================================

function Collect-Apps {
    $a = @{}
    $a.Cpu        = @()
    $a.Mem        = @()
    $a.Disk       = @()
    $a.Net        = @()
    $a.TotalTcp   = 0
    $a.Established = 0
    $a.Listening  = 0

    $logical = 1
    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'
    if ($cs -and $cs.NumberOfLogicalProcessors) { $logical = [int]$cs.NumberOfLogicalProcessors }

    $procs = @{}
    $plist = Try-Collect { Get-Process -ErrorAction Stop } 'Get-Process'
    if ($plist) {
        foreach ($p in $plist) { $procs[[int]$p.Id] = $p }
    }

    $perf = Try-Collect { Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop } 'PerfProc'
    if ($perf) {
        $rows = @()
        foreach ($p in $perf) {
            $name = [string]$p.Name
            if ($name -eq '_Total' -or $name -eq 'Idle') { continue }
            $procId = 0
            try { $procId = [int]$p.IDProcess } catch { $procId = 0 }
            $cpu = 0
            try { $cpu = [double]$p.PercentProcessorTime / $logical } catch { $cpu = 0 }
            $io = 0
            try { $io = ([double]$p.IOReadBytesPersec + [double]$p.IOWriteBytesPersec) / 1MB } catch { $io = 0 }
            $mem = 0
            if ($procs.ContainsKey($procId)) {
                try { $mem = [double]$procs[$procId].WorkingSet64 / 1MB } catch { $mem = 0 }
            }
            $rows += [pscustomobject]@{
                Name   = $name
                Pid    = $procId
                Cpu    = [math]::Round($cpu, 1)
                MemMB  = [math]::Round($mem, 0)
                DiskMBs = [math]::Round($io, 2)
            }
        }
        $a.Cpu  = @($rows | Sort-Object -Property Cpu -Descending | Select-Object -First 12)
        $a.Mem  = @($rows | Sort-Object -Property MemMB -Descending | Select-Object -First 12)
        $a.Disk = @($rows | Sort-Object -Property DiskMBs -Descending | Select-Object -First 10)
    }

    $tcp = Try-Collect { Get-NetTCPConnection -ErrorAction Stop } 'Get-NetTCPConnection'
    if ($tcp) {
        $all = @($tcp)
        $a.TotalTcp = $all.Count
        $a.Established = @($all | Where-Object { $_.State -eq 'Established' }).Count
        $a.Listening   = @($all | Where-Object { $_.State -eq 'Listen' }).Count

        $netRows = @()
        $groups = $all | Group-Object -Property OwningProcess
        foreach ($g in $groups) {
            $procId = 0
            try { $procId = [int]$g.Name } catch { $procId = 0 }
            $pname = 'PID ' + [string]$procId
            if ($procs.ContainsKey($procId)) { $pname = [string]$procs[$procId].ProcessName }
            $est = @($g.Group | Where-Object { $_.State -eq 'Established' })
            $remote = @()
            foreach ($e in $est) {
                if ($e.RemoteAddress -and $e.RemoteAddress -ne '0.0.0.0' -and $e.RemoteAddress -ne '::') {
                    if ($remote -notcontains [string]$e.RemoteAddress) { $remote += [string]$e.RemoteAddress }
                }
            }
            $remoteText = ($remote -join ', ')
            if ($remoteText.Length -gt 90) { $remoteText = $remoteText.Substring(0, 90) + '...' }
            $netRows += [pscustomobject]@{
                Name        = $pname
                Pid         = $procId
                Total       = @($g.Group).Count
                Established = $est.Count
                RemoteCount = $remote.Count
                Remote      = $remoteText
            }
        }
        $a.Net = @($netRows | Sort-Object -Property Total -Descending | Select-Object -First 15)
    }

    return $a
}

function Collect-All {
    Clear-CimCache
    $script:Findings.Clear()
    $script:Errors.Clear()
    $script:Data = @{}

    $script:Data.System   = Collect-System
    $script:Data.Storage  = Collect-Storage
    $script:Data.Hardware = Collect-Hardware
    $script:Data.Cooling  = Collect-Cooling
    $script:Data.Network  = Collect-Network
    $script:Data.Apps     = Collect-Apps
    $script:Data.Stamp    = Get-Date

    $script:Collected = @{ System = $true; Storage = $true; Hardware = $true; Cooling = $true; Network = $true; Apps = $true }
}

# Staged collection: each stage is collected separately so the UI shows cards as they fill,
# instead of an empty screen until the end.
function Start-Collect {
    Clear-CimCache
    $script:Findings.Clear()
    $script:Errors.Clear()
    $script:Data = @{}
    $script:Collected = @{}
    $script:Data.Stamp = Get-Date
}

function Collect-Stage {
    param([string]$Name)

    if (-not $script:Data.ContainsKey('Stamp') -or $null -eq $script:Data.Stamp) {
        $script:Findings.Clear()
        $script:Errors.Clear()
        $script:Data = @{}
        $script:Collected = @{}
    }
    $t0 = Get-Date
    switch ([string]$Name) {
        'system'   { $script:Data.System   = Collect-System;   $script:Collected.System   = $true }
        'storage'  { $script:Data.Storage  = Collect-Storage;  $script:Collected.Storage  = $true }
        'hardware' { $script:Data.Hardware = Collect-Hardware; $script:Collected.Hardware = $true }
        'cooling'  { $script:Data.Cooling  = Collect-Cooling;  $script:Collected.Cooling  = $true }
        'network'  { $script:Data.Network  = Collect-Network;  $script:Collected.Network  = $true }
        'apps'     { $script:Data.Apps     = Collect-Apps;     $script:Collected.Apps     = $true }
        default    { }
    }
    $script:Data.Stamp = Get-Date
    $ms = [int]((Get-Date) - $t0).TotalMilliseconds
    Write-Log ('stage ' + $Name + ' took ' + $ms + ' ms')
    return $ms
}

# ============================================================
#  JSON model for the UI
# ============================================================

function Get-AreaStatus {
    $areas = @('System', 'Storage', 'Hardware', 'Devices', 'Cooling', 'Network', 'Security', 'Updates', 'Boot', 'Services')
    $out = @()
    foreach ($a in $areas) {
        $lvl = 'green'
        $label = 'OK'
        foreach ($f in @($script:Findings)) {
            if ($f.Area -ne $a) { continue }
            if ($f.Level -eq 'red') { $lvl = 'red' }
            elseif ($f.Level -eq 'amber' -and $lvl -ne 'red') { $lvl = 'amber' }
        }
        if ($lvl -eq 'red') { $label = 'Urgent' }
        elseif ($lvl -eq 'amber') { $label = 'Check' }
        $out += [ordered]@{ name = $a; level = $lvl; label = $label }
    }
    return $out
}

function Get-MachineModel {
    $d = $script:Data
    $sys = $d.System
    $hw = $d.Hardware
    $sto = $d.Storage
    if (-not $sys) { return '' }
    $model = (([string]$sys.Manufacturer + ' ' + [string]$sys.Model).Trim())
    if ([string]$sys.Model -and ([string]$sys.Model).StartsWith([string]$sys.Manufacturer)) { $model = [string]$sys.Model }
    return $model
}

function Build-ModelJson {
    param([switch]$Ready)
    $d = $script:Data
    $sys = $d.System
    $sto = $d.Storage
    $hw = $d.Hardware
    $coo = $d.Cooling
    $net = $d.Network
    $app = $d.Apps
    $mnt = $d.Maintenance

    $model = [ordered]@{}
    $meta = [ordered]@{}
    if ($sys) {
        $meta.machine = [string]$sys.ComputerName
        $meta.user = ([string]$sys.UserDomain + '\' + [string]$sys.UserName)
        $meta.os = ([string]$sys.OsCaption + ' ' + [string]$sys.DisplayVersion).Trim()
        $meta.model = Get-MachineModel
        $meta.ram = (Fmt-Bytes $sys.TotalRam)
        $meta.uptime = (Fmt-UptimeShort $sys.UpTime)
        $meta.isAdmin = [bool]$sys.IsAdmin
    }
    $meta.stamp = (Get-Date).ToString('dd/MM/yyyy HH:mm')
    $meta.version = $script:Version
    if ($sto) {
        $worst = 'OK'
        foreach ($dk in $sto.Disks) {
            $h = Get-HealthName $dk.Health
            if ($h -ne 'OK' -and $h -ne 'Unknown') { $worst = $h }
            if ($null -ne $dk.Wear -and $dk.Wear -ge 60) { $worst = ('Wear ' + [string]$dk.Wear + '%') }
        }
        $meta.storage = $worst
    }
    $model.meta = $meta
    $model.ready = [bool]$Ready
    $model.errors = @($script:Errors)
    $model.isAdmin = $false
    if ($sys) { $model.isAdmin = [bool]$sys.IsAdmin }
    $model.stages = @($script:Collected.Keys)
    $model.areas = @(Get-AreaStatus)

    $findings = @()
    foreach ($f in @(Get-SortedFindings)) {
        $findings += [ordered]@{ level = $f.Level; area = $f.Area; text = $f.Text; plain = $f.Plain; fix = $f.Fix }
    }
    $model.findings = $findings

    if ($sys) { $model.system = [ordered]@{ user = ([string]$sys.UserDomain + '\' + [string]$sys.UserName) } }

    if ($sto) {
        $vols = @()
        foreach ($v in $sto.Volumes) {
            $vols += [ordered]@{ letter = $v.Letter; hasLetter = [bool]$v.HasLetter; label = $v.Label; fs = $v.Fs; size = $v.Size; free = $v.Free; usedPct = $v.UsedPct }
        }
        $disks = @()
        foreach ($dk in $sto.Disks) {
            $disks += [ordered]@{ name = $dk.Name; media = $dk.Media; bus = $dk.Bus; size = $dk.Size; health = (Get-HealthName $dk.Health); wear = $dk.Wear; temp = $dk.Temp; hours = $dk.Hours }
        }
        $model.storage = [ordered]@{ volumes = $vols; disks = $disks; note = $sto.Note }
    }

    if ($hw) {
        $ram = @()
        foreach ($r in $hw.RamModules) {
            $ram += [ordered]@{ slot = $r.Slot; size = $r.SizeGB; type = $r.Type; mhz = $r.SpeedMHz; vendor = $r.Manufacturer; part = $r.PartNumber }
        }
        $gpus = @()
        foreach ($g in $hw.Gpus) {
            $gpus += [ordered]@{ name = $g.Name; driver = $g.DriverVersion; driverDate = (Fmt-DateOnly $g.DriverDate); ram = $g.AdapterRam; res = $g.Resolution }
        }
        $nics = @()
        foreach ($nc in $hw.Nics) {
            $nics += [ordered]@{ name = $nc.Name; mac = $nc.Mac; up = $nc.NetEnabled; type = $nc.Type }
        }
        $probs = @()
        foreach ($pd in $hw.ProblemDevices) {
            $probs += [ordered]@{ name = $pd.Name; class = $pd.Class; meaning = $pd.Meaning; code = $pd.Code }
        }
        $battery = $null
        if ($hw.Battery) {
            $battery = [ordered]@{ charge = $hw.Battery.ChargePct; wear = $hw.Battery.WearPct; cycles = $hw.Battery.Cycles; design = $hw.Battery.DesignMWh; full = $hw.Battery.FullMWh }
        }
        $hwo = [ordered]@{ ram = $ram; gpus = $gpus; nics = $nics; problems = $probs; battery = $battery }
        if ($hw.Cpu) {
            $hwo.cpu = $hw.Cpu.Name
            $hwo.cores = ([string]$hw.Cpu.Cores + ' cores / ' + [string]$hw.Cpu.Threads + ' threads')
            $hwo.mhz = $hw.Cpu.MaxClockMHz
        }
        if ($hw.Board) { $hwo.board = ($hw.Board.Manufacturer + ' ' + $hw.Board.Product) }
        if ($hw.Bios) {
            $hwo.bios = ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version)
            $hwo.biosDate = (Fmt-DateOnly $hw.Bios.ReleaseDate)
        }
        if ($hw.RamSlotsTotal) { $hwo.ramSlots = ([string]$hw.RamSlotsUsed + ' used of ' + [string]$hw.RamSlotsTotal) }
        $model.hardware = $hwo
    }

    if ($coo) {
        $sensors = @()
        foreach ($s in $coo.Sensors) {
            $unit = ''
            if ($s.Type -eq 'Temperature') { $unit = '°C' }
            elseif ($s.Type -eq 'Fan') { $unit = ' RPM' }
            elseif ($s.Type -eq 'Power') { $unit = ' W' }
            elseif ($s.Type -eq 'Load') { $unit = '%' }
            $sensors += [ordered]@{ type = $s.Type; name = $s.Name; value = $s.Value; unit = $unit }
        }
        $model.cooling = [ordered]@{ available = [bool]$coo.Available; source = $coo.Source; sensors = $sensors; note = $coo.Note }
    }

    if ($net) {
        $adapters = @()
        foreach ($a in $net.Adapters) {
            $adapters += [ordered]@{ name = $a.Name; desc = $a.Description; status = $a.Status; speed = $a.LinkSpeed; mac = $a.Mac }
        }
        $ips = @()
        foreach ($i in $net.IpConfigs) {
            $ips += [ordered]@{ alias = $i.Alias; ip = $i.IPv4; gw = $i.Gateway; dns = $i.Dns }
        }
        $checks = @()
        foreach ($c in $net.Checks) {
            $ms = $null
            if ([string]$c.Detail -match '(\d+)') { $ms = [int]$Matches[1] }
            $checks += [ordered]@{ name = $c.Name; target = $c.Target; ok = [bool]$c.Ok; ms = $ms }
        }
        $wifi = $null
        if ($net.Wifi) {
            $wifi = [ordered]@{ ssid = $net.Wifi.Ssid; bssid = $net.Wifi.Bssid; band = $net.Wifi.Band; channel = $net.Wifi.Channel; signal = $net.Wifi.Signal; rx = $net.Wifi.RxRate; tx = $net.Wifi.TxRate; auth = $net.Wifi.Auth; radio = $net.Wifi.Radio }
        }
        $model.network = [ordered]@{
            adapters = $adapters
            ips      = $ips
            checks   = $checks
            wifi     = $wifi
            traffic  = [ordered]@{ rx = $net.TotalRx; tx = $net.TotalTx }
        }
    }

    if ($app) {
        $procs = @()
        foreach ($p in $app.Cpu) {
            $procs += [ordered]@{ name = $p.Name; pid = $p.Pid; cpu = $p.Cpu; mem = $p.MemMB; disk = $p.DiskMBs }
        }
        $conns = @()
        foreach ($c in $app.Net) {
            $conns += [ordered]@{ name = $c.Name; pid = $c.Pid; total = $c.Total; est = $c.Established; remote = $c.Remote }
        }
        $model.apps = [ordered]@{ procs = $procs; conns = $conns; totals = [ordered]@{ tcp = $app.TotalTcp; est = $app.Established; listen = $app.Listening } }
    }

    return ($model | ConvertTo-Json -Depth 8 -Compress)
}

function Build-LiveJson {
    $snap = Get-LiveSnapshot
    $sys = $script:Data.System
    $live = [ordered]@{}
    if ($null -ne $snap.CpuPct) { $live.cpu = [int]$snap.CpuPct }
    if ($null -ne $snap.RamPct) { $live.ram = [int]$snap.RamPct }
    if ($sys) {
        $live.ramUsed = [double]$sys.TotalRam - [double]$sys.FreeRam
        $live.ramTotal = [double]$sys.TotalRam
    }
    if ($null -ne $snap.DiskPct) { $live.disk = [int]$snap.DiskPct }
    if ($null -ne $snap.DiskRead) { $live.diskR = $snap.DiskRead; $live.diskW = $snap.DiskWrite }
    if ($null -ne $snap.NetRx) { $live.netRx = $snap.NetRx; $live.netTx = $snap.NetTx }
    $live.time = (Get-Date).ToString('HH:mm:ss')

    $net = $script:Data.Network
    if ($net) {
        $path = @()
        foreach ($c in $net.Checks) {
            $ms = $null
            if ([string]$c.Detail -match '(\d+)') { $ms = [int]$Matches[1] }
            $path += [ordered]@{ name = $c.Name; target = $c.Target; ok = [bool]$c.Ok; ms = $ms }
        }
        $live.path = $path
    }
    return ($live | ConvertTo-Json -Depth 5 -Compress)
}

# Parses tracert output by shape: hop number, times in ms, IPv4/IPv6 address or hostname.
function ConvertFrom-Tracert {
    param([string[]]$Lines)

    $hops = @()
    foreach ($line in @($Lines)) {
        $t = [string]$line
        if ($t -match '^\s*(\d{1,2})\s+(.*)$') {
            $ttl = [int]$Matches[1]
            $rest = $Matches[2]
            $ms = $null
<#
    Win11Toolbox 2.0  -  read-only inspection tool for Windows 11

    What it does: reads system information and shows it in a tabbed UI with live values,
                and can also produce an HTML report.
    What it does not do: it changes no settings, deletes nothing, installs nothing, downloads nothing and sends nothing anywhere.

    Running:
        Start.bat                                  graphical UI
        powershell -File Win11Toolbox.ps1 -Cli     full collection + HTML report (no UI)

    Note: WMI/CIM reads are wrapped in try/catch. If something is unavailable (for example admin rights,
          or hardware that exposes no sensor), the tool carries on and marks it "Unavailable" instead of failing.
#>

[CmdletBinding()]
param(
    [switch]$Cli,
    [string]$OutDir,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:AppTitle     = 'Windows 11 Toolbox'
$script:Version      = '2.0'
$script:ReadOnlyNote = 'Read-only: the tool changes no settings, deletes no files and installs nothing.'
$script:Data         = @{}
$script:Findings     = New-Object System.Collections.ArrayList
$script:Errors       = New-Object System.Collections.ArrayList
$script:Collected    = @{}
$script:LogPath      = $null
$script:UI           = @{}

# When run from the EXE, the report path comes from an environment variable
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:WIN11TOOLBOX_OUTDIR)) { $OutDir = $env:WIN11TOOLBOX_OUTDIR }
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { $OutDir = (Get-Location).Path } else { $OutDir = $PSScriptRoot }
    $OutDir = Join-Path -Path $OutDir -ChildPath 'Reports'
}
$script:OutDir = $OutDir

# ============================================================
#  Helpers
# ============================================================

function Write-Log {
    param([string]$Message)
    try {
        if (-not $script:LogPath) {
            if (-not (Test-Path -LiteralPath $script:OutDir)) {
                New-Item -ItemType Directory -Path $script:OutDir -Force | Out-Null
            }
            $script:LogPath = Join-Path -Path $script:OutDir -ChildPath 'toolbox.log'
        }
        $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
}

function Try-Collect {
    param(
        [scriptblock]$Action,
        [string]$Label = 'collect'
    )
    try {
        return (& $Action)
    } catch {
        $msg = $_.Exception.Message
        $null = $script:Errors.Add(('{0}: {1}' -f $Label, $msg))
        Write-Log ('{0} failed: {1}' -f $Label, $msg)
        return $null
    }
}

function Esc {
    param($Text)
    if ($null -eq $Text) { return '' }
    $s = [string]$Text
    if ($s.Length -eq 0) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($s)
}

function Fmt-Bytes {
    param($Bytes, [int]$Decimals = 1)
    if ($null -eq $Bytes) { return '-' }
    try { $b = [double]$Bytes } catch { return '-' }
    if ($b -le 0) { return '0 B' }
    $units = @('B', 'KB', 'MB', 'GB', 'TB', 'PB')
    $i = 0
    $v = $b
    while ($v -ge 1024 -and $i -lt ($units.Count - 1)) { $v = $v / 1024; $i++ }
    $fmt = '{0:N' + $Decimals + '} {1}'
    return ([string][char]0x200E + ($fmt -f $v, $units[$i]))
}

function Fmt-Num {
    param($Value, [int]$Decimals = 1, [string]$Suffix = '')
    if ($null -eq $Value) { return '-' }
    try {
        $fmt = '{0:N' + $Decimals + '}'
        $s = $fmt -f [double]$Value
    } catch { return '-' }
    if ($Suffix) { return ($s + ' ' + $Suffix) }
    return $s
}

# LRM (U+200E) before a numeric value with an English unit, kept for RTL contexts
function Ltr {
    param($Text)
    if ($null -eq $Text) { return '' }
    return ([string][char]0x200E + [string]$Text)
}

function Get-HealthName {
    param($Value)
    $v = [string]$Value
    if ([string]::IsNullOrWhiteSpace($v)) { return 'Unknown' }
    switch ($v) {
        'Healthy'   { return 'OK' }
        'Warning'   { return 'Warning' }
        'Unhealthy' { return 'Faulty' }
        'Unknown'   { return 'Unknown' }
        default     { return $v }
    }
}

function Fmt-SensorValue {
    param($Value, [string]$Unit)
    $dec = 1
    if ($Unit -eq 'RPM') { $dec = 0 }
    $s = Fmt-Num $Value $dec
    if ($Unit -eq '%' -or $Unit -eq '°C') { return (Ltr ($s + $Unit)) }
    if ([string]::IsNullOrWhiteSpace($Unit)) { return (Ltr $s) }
    return (Ltr ($s + ' ' + $Unit))
}

function Fmt-UptimeShort {
    param($Span)
    if ($null -eq $Span) { return '-' }
    try {
        $t = [TimeSpan]$Span
        if ($t.TotalDays -ge 1) { return ('{0} days {1} hours' -f $t.Days, $t.Hours) }
        return ('{0} hours {1} minutes' -f $t.Hours, $t.Minutes)
    } catch { return '-' }
}

function Fmt-Date {
    param($Value)
    if ($null -eq $Value) { return '-' }
    try { return ([datetime]$Value).ToString('dd/MM/yyyy HH:mm') } catch { return '-' }
}

function Fmt-DateOnly {
    param($Value)
    if ($null -eq $Value) { return '-' }
    $txt = [string]$Value
    # WMI/CIM format: yyyyMMddHHmmss.ffffff+zzz
    if ($txt -match '^(\d{4})(\d{2})(\d{2})') { return ($Matches[3] + '/' + $Matches[2] + '/' + $Matches[1]) }
    try { return ([datetime]$Value).ToString('dd/MM/yyyy') } catch { return '-' }
}

function Fmt-Uptime {
    param($Span)
    if ($null -eq $Span) { return '-' }
    try {
        $t = [TimeSpan]$Span
        return ('{0} days, {1} hours, {2} minutes' -f $t.Days, $t.Hours, $t.Minutes)
    } catch { return '-' }
}

function Test-Admin {
    try {
        $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object System.Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Test-TcpPort {
    param([string]$TargetHost, [int]$Port = 443, [int]$TimeoutMs = 1500)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $iar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if (-not $ok) { return [pscustomobject]@{ Ok = $false; Ms = $TimeoutMs } }
        $client.EndConnect($iar)
        $sw.Stop()
        return [pscustomobject]@{ Ok = $true; Ms = [int]$sw.ElapsedMilliseconds }
    } catch {
        return [pscustomobject]@{ Ok = $false; Ms = -1 }
    } finally {
        try { $client.Close() } catch { }
    }
}

function Add-Finding {
    param(
        [ValidateSet('red', 'amber', 'green', 'info')][string]$Level,
        [string]$Area,
        [string]$Text,
        [string]$Detail = ''
    )
    $null = $script:Findings.Add([pscustomobject]@{
        Level  = $Level
        Area   = $Area
        Text   = $Text
        Detail = $Detail
    })
}

function Get-FindingWeight {
    param([string]$Level)
    switch ($Level) {
        'red'   { return 0 }
        'amber' { return 1 }
        'info'  { return 2 }
        'green' { return 3 }
        default { return 4 }
    }
}

function Get-SortedFindings {
    return @($script:Findings | Sort-Object -Property @{ Expression = { Get-FindingWeight $_.Level } })
}

# ============================================================
#  Future extension: actions (unused in this version)
#  The tool is read-only. Any action added later (ending a process,
#  cleaning files, disabling a startup item) must go through this function:
#  it asks the user for explicit confirmation and returns $true only if they agreed.
# ============================================================

function Invoke-ConfirmedAction {
    param(
        [string]$Title,
        [string]$Message,
        [scriptblock]$Action
    )
    if (-not $Action) { return $false }
    Add-Type -AssemblyName System.Windows.Forms
    $answer = [System.Windows.Forms.MessageBox]::Show(
        ($Message + "`r`n`r`nThis action will change something on the computer. Continue?"),
        $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log ('action cancelled: ' + $Title)
        return $false
    }
    try {
        & $Action
        Write-Log ('action done: ' + $Title)
        return $true
    } catch {
        Write-Log ('action failed: ' + $Title + ' - ' + $_.Exception.Message)
        return $false
    }
}

# ============================================================
#  Collect: system
# ============================================================

# Short-lived cache for one scan: avoids duplicate WMI queries on the same objects
# (Win32_ComputerSystem is read in three places, Win32_OperatingSystem in two).
$script:CimCache = @{}

function Clear-CimCache {
    $script:CimCache = @{}
}

function Get-CimCached {
    param(
        [string]$ClassName,
        [string]$Filter = ''
    )
    $key = $ClassName + '|' + $Filter
    if ($script:CimCache.ContainsKey($key)) { return $script:CimCache[$key] }
    $val = $null
    if ($Filter) {
        $val = Try-Collect { Get-CimInstance -ClassName $ClassName -Filter $Filter -ErrorAction Stop } $ClassName
    } else {
        $val = Try-Collect { Get-CimInstance -ClassName $ClassName -ErrorAction Stop } $ClassName
    }
    $script:CimCache[$key] = $val
    return $val
}

function Collect-System {
    $s = @{}
    $os = Get-CimCached -ClassName 'Win32_OperatingSystem'
    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'

    $s.ComputerName = $env:COMPUTERNAME
    $s.UserName     = $env:USERNAME
    $s.UserDomain   = $env:USERDOMAIN
    $s.IsAdmin      = Test-Admin
    $s.PsVersion    = $PSVersionTable.PSVersion.ToString()

    if ($os) {
        $s.OsCaption    = $os.Caption
        $s.OsVersion    = $os.Version
        $s.OsBuild      = [string]$os.BuildNumber
        $s.InstallDate  = $os.InstallDate
        $s.LastBoot     = $os.LastBootUpTime
        $s.TotalRam     = [double]$os.TotalVisibleMemorySize * 1KB
        $s.FreeRam      = [double]$os.FreePhysicalMemory * 1KB
        $s.OsArch       = $os.OSArchitecture
        if ($os.LastBootUpTime) { $s.UpTime = (Get-Date) - [datetime]$os.LastBootUpTime }
    }

    if ($cs) {
        $s.Manufacturer        = $cs.Manufacturer
        $s.Model               = $cs.Model
        $s.Domain              = $cs.Domain
        $s.LogicalProcessors   = $cs.NumberOfLogicalProcessors
        $s.PhysicalProcessors  = $cs.NumberOfProcessors
        $s.PcSystemType        = $cs.PCSystemType
        $s.TotalPhysicalMemory = $cs.TotalPhysicalMemory
    }

    $s.DisplayVersion = Try-Collect { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name DisplayVersion -ErrorAction Stop).DisplayVersion } 'DisplayVersion'
    $s.ProductName    = Try-Collect { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name ProductName -ErrorAction Stop).ProductName } 'ProductName'
    $s.TimeZone       = Try-Collect { (Get-TimeZone).DisplayName } 'TimeZone'

    if ($s.TotalRam -and $s.TotalRam -gt 0) {
        $s.RamUsedPct = [math]::Round(100 - (($s.FreeRam / $s.TotalRam) * 100), 1)
    } else {
        $s.RamUsedPct = $null
    }

    if ($s.RamUsedPct -ne $null) {
        if ($s.RamUsedPct -ge 90) {
            Add-Finding 'red' 'System' ('RAM is nearly full: {0}% used' -f $s.RamUsedPct)
        } elseif ($s.RamUsedPct -ge 80) {
            Add-Finding 'amber' 'System' ('RAM usage is high: {0}%' -f $s.RamUsedPct)
        }
    }

    if ($s.UpTime -and $s.UpTime.TotalDays -ge 30) {
        Add-Finding 'info' 'System' ('The machine has been up {0} days, a restart is worthwhile' -f $s.UpTime.Days)
    }

    if (-not $s.IsAdmin) {
        Add-Finding 'info' 'Privileges' 'The tool is running without administrator rights: some hardware, SMART and fan data will be unavailable'
    }

    return $s
}

# ============================================================
#  Collect: storage
# ============================================================

function Collect-Storage {
    $r = @{}
    $r.Volumes = @()
    $r.Disks   = @()
    $r.Smart   = @()

    $vols = Try-Collect { Get-Volume -ErrorAction Stop } 'Get-Volume'
    if ($vols) {
        $wanted = @('Fixed', 'Removable')
        foreach ($v in ($vols | Where-Object { $wanted -contains [string]$_.DriveType } | Sort-Object DriveLetter)) {
            $size = 0
            $free = 0
            if ($v.Size) { $size = [double]$v.Size }
            if ($v.SizeRemaining) { $free = [double]$v.SizeRemaining }
            $usedPct = 0
            if ($size -gt 0) { $usedPct = [math]::Round((($size - $free) / $size) * 100, 1) }
            $letter = '-'
            $hasLetter = $false
            if ($v.DriveLetter) { $letter = ([string]$v.DriveLetter) + ':'; $hasLetter = $true }
            $r.Volumes += [pscustomobject]@{
                Letter   = $letter
                HasLetter = $hasLetter
                Label    = [string]$v.FileSystemLabel
                Fs       = [string]$v.FileSystem
                Type     = [string]$v.DriveType
                Size     = $size
                Free     = $free
                UsedPct  = $usedPct
                Health   = [string]$v.HealthStatus
            }
        }
    } else {
        $lds = Try-Collect { Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop } 'Win32_LogicalDisk'
        if ($lds) {
            foreach ($v in $lds) {
                $size = [double]$v.Size
                $free = [double]$v.FreeSpace
                $usedPct = 0
                if ($size -gt 0) { $usedPct = [math]::Round((($size - $free) / $size) * 100, 1) }
                $r.Volumes += [pscustomobject]@{
                    Letter  = [string]$v.DeviceID
                    HasLetter = $true
                    Label   = [string]$v.VolumeName
                    Fs      = [string]$v.FileSystem
                    Type    = 'Fixed'
                    Size    = $size
                    Free    = $free
                    UsedPct = $usedPct
                    Health  = 'Unknown'
                }
            }
        }
    }

    $pd = Try-Collect { Get-PhysicalDisk -ErrorAction Stop } 'Get-PhysicalDisk'
    if ($pd) {
        foreach ($d in $pd) {
            $rel = $null
            try { $rel = Get-StorageReliabilityCounter -PhysicalDisk $d -ErrorAction Stop } catch { }
            $item = [pscustomobject]@{
                Name     = [string]$d.FriendlyName
                Media    = [string]$d.MediaType
                Bus      = [string]$d.BusType
                Size     = [double]$d.Size
                Health   = [string]$d.HealthStatus
                OpStatus = (@($d.OperationalStatus) -join ', ')
                Wear     = $null
                Temp     = $null
                Hours    = $null
                ReadErr  = $null
                WriteErr = $null
            }
            if ($rel) {
                if ($null -ne $rel.Wear) { $item.Wear = [int]$rel.Wear }
                if ($null -ne $rel.Temperature) { $item.Temp = [int]$rel.Temperature }
                if ($null -ne $rel.PowerOnHours) { $item.Hours = [int64]$rel.PowerOnHours }
                if ($null -ne $rel.ReadErrorsTotal) { $item.ReadErr = [int64]$rel.ReadErrorsTotal }
                if ($null -ne $rel.WriteErrorsTotal) { $item.WriteErr = [int64]$rel.WriteErrorsTotal }
            }
            $r.Disks += $item
        }
    }

    $smart = Try-Collect { Get-CimInstance -Namespace 'root/wmi' -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop } 'SMART'
    if ($smart) {
        foreach ($sm in $smart) {
            $r.Smart += [pscustomobject]@{
                Instance      = [string]$sm.InstanceName
                PredictFailure = [bool]$sm.PredictFailure
                Reason        = [string]$sm.Reason
            }
        }
    }

    # Findings
    foreach ($v in $r.Volumes) {
        if ($v.Size -le 0) { continue }
        # System partitions without a drive letter (EFI/recovery) are noise, not findings
        if (-not $v.HasLetter) { continue }
        if ($v.UsedPct -ge 92) {
            Add-Finding 'red' 'Storage' ('Drive {0} is nearly full: {1}% used, {2} free' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        } elseif ($v.UsedPct -ge 85) {
            Add-Finding 'amber' 'Storage' ('Drive {0} is filling up: {1}% used, {2} free' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        }
        if ($v.Health -and $v.Health -ne 'Healthy' -and $v.Health -ne 'Unknown') {
            Add-Finding 'red' 'Storage' ('Drive {0} reports state {1}' -f $v.Letter, $v.Health)
        }
    }

    foreach ($d in $r.Disks) {
        if ($d.Health -and $d.Health -ne 'Healthy' -and $d.Health -ne 'Unknown') {
            Add-Finding 'red' 'Storage' ('Disk {0} reports state {1} ({2})' -f $d.Name, $d.Health, $d.OpStatus)
        }
        if ($null -ne $d.Wear) {
            if ($d.Wear -ge 80) {
                Add-Finding 'red' 'Storage' ('Disk {0}: {1}% wear - time to replace' -f $d.Name, $d.Wear)
            } elseif ($d.Wear -ge 60) {
                Add-Finding 'amber' 'Storage' ('Disk {0}: {1}% wear - plan a replacement' -f $d.Name, $d.Wear)
            }
        }
        if ($null -ne $d.Temp -and $d.Temp -ge 70) {
            Add-Finding 'amber' 'Storage' ('Disk {0} is hot: {1}°C' -f $d.Name, $d.Temp)
        }
        if ($null -ne $d.ReadErr -and $d.ReadErr -gt 0) {
            Add-Finding 'amber' 'Storage' ('Disk {0}: {1} read errors' -f $d.Name, $d.ReadErr)
        }
    }

    foreach ($sm in $r.Smart) {
        if ($sm.PredictFailure) {
            Add-Finding 'red' 'Storage' ('SMART reports a predicted disk failure ({0})' -f $sm.Instance)
        }
    }

    if ($r.Disks.Count -gt 0 -and $null -eq $r.Disks[0].Wear) {
        $r.Note = 'Wear and temperature data are available only when running as admin, and only on disks that expose it.'
    } else {
        $r.Note = ''
    }

    return $r
}

# GPU memory: Win32_VideoController.AdapterRAM is a 32-bit value, so it saturates
# at 4 GB. The display class registry key holds the real size in qwMemorySize (QWORD).
function Get-GpuMemoryMap {
    $map = @{}
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    try {
        foreach ($key in (Get-ChildItem -Path $base -ErrorAction Stop)) {
            try {
                $props = Get-ItemProperty -Path $key.PSPath -ErrorAction Stop
                if ($null -eq $props) { continue }
                $qw = $props.'HardwareInformation.qwMemorySize'
                if ($null -eq $qw) { continue }
                $name = [string]$props.DriverDesc
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                $map[$name] = [int64]$qw
            } catch { Log ('gpu key read failed: ' + $_.Exception.Message) }
        }
    } catch { Log ('gpu registry read failed: ' + $_.Exception.Message) }
    return $map
}

# ============================================================
#  Collect: hardware
# ============================================================

function Get-MemoryTypeName {
    param($Code)
    if ($null -eq $Code) { return '-' }
    $map = @{
        20 = 'DDR'
        21 = 'DDR2'
        22 = 'DDR2 FB-DIMM'
        24 = 'DDR3'
        26 = 'DDR4'
        27 = 'LPDDR'
        28 = 'LPDDR2'
        29 = 'LPDDR3'
        30 = 'LPDDR4'
        34 = 'DDR5'
        35 = 'LPDDR5'
        0  = 'Unknown'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('Type {0}' -f $k)
}

function Get-FormFactorName {
    param($Code)
    if ($null -eq $Code) { return '-' }
    $map = @{
        8  = 'DIMM'
        12 = 'SODIMM'
        13 = 'SRIMM'
        11 = 'RIMM'
        0  = 'Unknown'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('Shape {0}' -f $k)
}

function Get-PnpErrorName {
    param($Code)
    $map = @{
        1  = 'Device is misconfigured'
        3  = 'Corrupt driver'
        10 = 'Device fails to start'
        12 = 'No free resources'
        14 = 'Needs a restart'
        18 = 'The driver needs to be reinstalled'
        19 = 'Corrupt registry entry'
        21 = 'System pending removal'
        22 = 'Device disabled'
        24 = 'Device missing or faulty'
        28 = 'Driver not installed'
        31 = 'Driver load failed'
        32 = 'Driver service is disabled'
        37 = 'Driver did not initialise'
        39 = 'Driver is corrupt or missing'
        43 = 'Device reported a fault'
        45 = 'Device is currently disconnected'
    }
    $k = 0
    try { $k = [int]$Code } catch { return [string]$Code }
    if ($map.ContainsKey($k)) { return ('{0} ({1})' -f $map[$k], $k) }
    return ('Error code {0}' -f $k)
}

function Collect-Hardware {
    $h = @{}
    $h.RamModules      = @()
    $h.Gpus            = @()
    $h.Nics            = @()
    $h.ProblemDevices  = @()
    $h.RamSlotsTotal   = $null
    $h.RamSlotsUsed    = $null
    $h.Battery         = $null

    $cpu = Try-Collect { Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop } 'Win32_Processor'
    if ($cpu) {
        $c = @($cpu)[0]
        $h.Cpu = [pscustomobject]@{
            Name          = ([string]$c.Name).Trim()
            Cores         = $c.NumberOfCores
            Threads       = $c.NumberOfLogicalProcessors
            MaxClockMHz   = $c.MaxClockSpeed
            Socket        = [string]$c.SocketDesignation
            Manufacturer  = [string]$c.Manufacturer
            Virtualization = [string]$c.VirtualizationFirmwareEnabled
        }
    }

    $board = Try-Collect { Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop } 'Win32_BaseBoard'
    if ($board) {
        $h.Board = [pscustomobject]@{
            Manufacturer = [string]$board.Manufacturer
            Product      = [string]$board.Product
            Version      = [string]$board.Version
            Serial       = [string]$board.SerialNumber
        }
    }

    $bios = Try-Collect { Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop } 'Win32_BIOS'
    if ($bios) {
        $h.Bios = [pscustomobject]@{
            Manufacturer = [string]$bios.Manufacturer
            Version      = [string]$bios.SMBIOSBIOSVersion
            ReleaseDate  = $bios.ReleaseDate
            Serial       = [string]$bios.SerialNumber
        }
    }

    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'
    if ($cs) {
        $h.SystemModel = ('{0} {1}' -f $cs.Manufacturer, $cs.Model).Trim()
        $h.IsLaptop = ($cs.PCSystemType -eq 2)
    }

    $mem = Try-Collect { Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop } 'Win32_PhysicalMemory'
    if ($mem) {
        foreach ($m in $mem) {
            $capGb = 0
            if ($m.Capacity) { $capGb = [math]::Round(([double]$m.Capacity / 1GB), 0) }
            $h.RamModules += [pscustomobject]@{
                Slot         = [string]$m.DeviceLocator
                SizeGB       = $capGb
                SpeedMHz     = $m.Speed
                ConfiguredMHz = $m.ConfiguredClockSpeed
                Type         = (Get-MemoryTypeName $m.SMBIOSMemoryType)
                FormFactor   = (Get-FormFactorName $m.FormFactor)
                Manufacturer = [string]$m.Manufacturer
                PartNumber   = ([string]$m.PartNumber).Trim()
            }
        }
        $h.RamSlotsUsed = $h.RamModules.Count
    }

    $arr = Try-Collect { Get-CimInstance -ClassName Win32_PhysicalMemoryArray -ErrorAction Stop } 'Win32_PhysicalMemoryArray'
    if ($arr) {
        $total = 0
        foreach ($a in $arr) { if ($a.MemoryDevices) { $total = $total + [int]$a.MemoryDevices } }
        if ($total -gt 0) { $h.RamSlotsTotal = $total }
    }

    $gpus = Try-Collect { Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop } 'Win32_VideoController'
    if ($gpus) {
        $gpuMem = Get-GpuMemoryMap
        foreach ($g in $gpus) {
            $ram = $g.AdapterRAM
            $key = [string]$g.Name
            if ($gpuMem -and $gpuMem.ContainsKey($key)) { $ram = $gpuMem[$key] }
            $h.Gpus += [pscustomobject]@{
                Name         = [string]$g.Name
                DriverVersion = [string]$g.DriverVersion
                DriverDate   = $g.DriverDate
                AdapterRam   = $ram
                Resolution   = ('{0}x{1} @ {2}Hz' -f $g.CurrentHorizontalResolution, $g.CurrentVerticalResolution, $g.CurrentRefreshRate)
                Status       = [string]$g.Status
            }
        }
    }

    $nics = Try-Collect { Get-CimInstance -ClassName Win32_NetworkAdapter -ErrorAction Stop } 'Win32_NetworkAdapter'
    if ($nics) {
        foreach ($n in ($nics | Where-Object { $_.PhysicalAdapter })) {
            $h.Nics += [pscustomobject]@{
                Name      = [string]$n.Name
                Mac       = [string]$n.MACAddress
                SpeedBps  = $n.Speed
                NetEnabled = $n.NetEnabled
                Type      = [string]$n.AdapterType
            }
        }
    }

    $bat = Try-Collect { Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop } 'Win32_Battery'
    if ($bat) {
        $b = @($bat)[0]
        $design = $null
        $full   = $null
        $cycles = $null
        try { $design = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryStaticData -ErrorAction Stop | Select-Object -First 1).DesignedCapacity } catch { }
        try { $full = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryFullChargedCapacity -ErrorAction Stop | Select-Object -First 1).FullChargedCapacity } catch { }
        try { $cycles = (Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryCycleCount -ErrorAction Stop | Select-Object -First 1).CycleCount } catch { }
        $wear = $null
        if ($design -and $full -and [double]$design -gt 0) {
            $wear = [math]::Round(100 - (([double]$full / [double]$design) * 100), 0)
        }
        $h.Battery = [pscustomobject]@{
            Name        = [string]$b.Name
            ChargePct   = $b.EstimatedChargeRemaining
            Status      = [string]$b.BatteryStatus
            DesignMWh   = $design
            FullMWh     = $full
            WearPct     = $wear
            Cycles      = $cycles
        }
        if ($wear -ne $null -and $wear -ge 30) {
            Add-Finding 'amber' 'Hardware' ('Battery wear {0}% - battery time is shorter' -f $wear)
        }
    }

    $pnp = Get-CimCached -ClassName 'Win32_PnPEntity' -Filter 'ConfigManagerErrorCode <> 0'
    if ($pnp) {
        foreach ($p in @($pnp)) {
            $h.ProblemDevices += [pscustomobject]@{
                Name    = [string]$p.Name
                Class   = [string]$p.PNPClass
                Code    = [int]$p.ConfigManagerErrorCode
                Meaning = (Get-PnpErrorName $p.ConfigManagerErrorCode)
                DeviceId = [string]$p.DeviceID
            }
        }
        foreach ($p in $h.ProblemDevices) {
            $lvl = 'amber'
            if ($p.Code -eq 28 -or $p.Code -eq 43 -or $p.Code -eq 10) { $lvl = 'red' }
            Add-Finding $lvl 'Devices' ('{0}: {1}' -f $p.Name, $p.Meaning)
        }
    }

    if ($h.RamSlotsTotal -and $h.RamSlotsUsed -and $h.RamSlotsTotal -gt $h.RamSlotsUsed) {
        Add-Finding 'info' 'Hardware' ('{0} of {1} memory slots are free - RAM can be expanded' -f ($h.RamSlotsTotal - $h.RamSlotsUsed), $h.RamSlotsTotal)
    }

    return $h
}


# ============================================================
#  Collect: cooling and fans
# ============================================================

function Collect-Cooling {
    $c = @{}
    $c.Available = $false
    $c.Source    = ''
    $c.Sensors   = @()
    $c.Note      = ''

    $namespaces = @('root/LibreHardwareMonitor', 'root/OpenHardwareMonitor')
    $classNames = @('Sensor', 'Sensors')
    foreach ($ns in $namespaces) {
        foreach ($cls in $classNames) {
            $sensors = $null
            try { $sensors = Get-CimInstance -Namespace $ns -ClassName $cls -ErrorAction Stop } catch { $sensors = $null }
            if ($sensors) {
                $list = @()
                foreach ($s in $sensors) {
                    $type = [string]$s.SensorType
                    if ($type -ne 'Temperature' -and $type -ne 'Fan' -and $type -ne 'Power' -and $type -ne 'Load') { continue }
                    $list += [pscustomobject]@{
                        Type  = $type
                        Name  = [string]$s.Name
                        Value = $s.Value
                        Min   = $s.Min
                        Max   = $s.Max
                    }
                }
                if ($list.Count -gt 0) {
                    $c.Available = $true
                    $c.Source    = $ns
                    $c.Sensors   = @($list | Sort-Object -Property Type, Name)
                    break
                }
            }
        }
        if ($c.Available) { break }
    }

    if (-not $c.Available) {
        # Fallback: ACPI thermal zone, usually imprecise but better than nothing
        $tz = $null
        try { $tz = Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop } catch { $tz = $null }
        if ($tz) {
            $list = @()
            $i = 0
            foreach ($t in $tz) {
                $i++
                $celsius = [math]::Round((([double]$t.CurrentTemperature / 10) - 273.15), 1)
                if ($celsius -gt 0 -and $celsius -lt 120) {
                    $list += [pscustomobject]@{
                        Type  = 'Temperature'
                        Name  = ('ACPI thermal zone {0}' -f $i)
                        Value = $celsius
                        Min   = $null
                        Max   = $null
                    }
                }
            }
            if ($list.Count -gt 0) {
                $c.Available = $true
                $c.Source    = 'ACPI'
                $c.Sensors   = $list
            }
        }
    }

    if ($c.Available) {
        $temps = @($c.Sensors | Where-Object { $_.Type -eq 'Temperature' -and $null -ne $_.Value })
        $max = 0
        foreach ($t in $temps) { if ([double]$t.Value -gt $max) { $max = [double]$t.Value } }
        if ($max -ge 95) {
            Add-Finding 'red' 'Cooling' ('Temperature very high: {0}°C' -f $max)
        } elseif ($max -ge 85) {
            Add-Finding 'amber' 'Cooling' ('High temperature: {0}°C' -f $max)
        }
        $fans = @($c.Sensors | Where-Object { $_.Type -eq 'Fan' })
        if ($fans.Count -gt 0) {
            $running = @($fans | Where-Object { $_.Value -and [double]$_.Value -gt 0 })
            if ($running.Count -eq 0 -and $max -ge 70) {
                Add-Finding 'red' 'Cooling' 'Temperature is high and no fan is spinning - check cooling'
            }
        }
    } else {
        $c.Note = 'Fan and temperature sensors are unavailable. LibreHardwareMonitor is not running, or its WMI provider is not enabled.'
        Add-Finding 'info' 'Cooling' 'Fan speeds and temperatures are unavailable without LibreHardwareMonitor (optional)'
    }

    return $c
}

# ============================================================
#  Collect: network
# ============================================================

# Parses the output of "netsh wlan show interfaces".
# Matches by value shape (percent, MAC, GHz, 802.11, Mbps) rather than by label,
# so it also works when Windows shows the labels in another language.
function ConvertFrom-NetshWlan {
    param([string[]]$Lines)

    if (-not $Lines) { return $null }
    $pairs = @()
    foreach ($line in $Lines) {
        if ([string]$line -match '^\s*([^:]{2,60}?)\s*:\s*(.+?)\s*$') {
            $pairs += [pscustomobject]@{ Key = $Matches[1].Trim(); Val = $Matches[2].Trim() }
        }
    }
    if (-not $pairs.Count) { return $null }

    # SSID: prefer the connection profile name, which is language independent.
    # The netsh label "Name"/"שם" is the adapter name ("Wi-Fi"), not the SSID, so it is never used.
    $ssid = ''
    $prof0 = Try-Collect { Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.InterfaceAlias -match 'Wi-?Fi|WLAN|אלחוטי' } | Select-Object -First 1 } 'NetConnectionProfile'
    if ($prof0 -and $prof0.Name) { $ssid = [string]$prof0.Name }
    if (-not $ssid) {
        foreach ($p in $pairs) { if ($p.Key -match '^(SSID|שם הרשת)$') { $ssid = $p.Val; break } }
    }

    $signal = $null
    foreach ($p in $pairs) { if ($p.Val -match '^(\d{1,3})\s*%$') { $signal = [int]$Matches[1]; break } }

    # BSSID: netsh lists "Physical address" (the adapter MAC) before the BSSID line,
    # so match the label first and only fall back to the last MAC-shaped value.
    $macPattern = '^([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}$'
    $bssid = ''
    foreach ($p in $pairs) {
        if ($p.Key -match 'BSSID' -and $p.Val -match $macPattern) { $bssid = $p.Val; break }
    }
    if (-not $bssid) {
        $macs = @()
        foreach ($p in $pairs) {
            if ($p.Key -match 'BSSID') { continue }
            if ($p.Val -match $macPattern) { $macs += $p.Val }
        }
        if ($macs.Count -ge 2) { $bssid = $macs[$macs.Count - 1] }
    }

    $band = ''
    foreach ($p in $pairs) { if ($p.Val -match '^\d+(\.\d+)?\s*(GHz|MHz)$') { $band = $p.Val; break } }

    $radio = ''
    foreach ($p in $pairs) { if ($p.Val -match '802\.11') { $radio = $p.Val; break } }

    $auth = ''
    foreach ($p in $pairs) {
        if ($p.Val -match '^(WPA|WEP|Open|OWE|802\.1X|Enhanced)' -or $p.Val -match 'WPA3|WPA2|WPA\b') { $auth = $p.Val; break }
    }

    $rates = @()
    foreach ($p in $pairs) {
        if ($p.Key -match 'Mbps|rate|קצב' -and $p.Val -match '^(\d+(\.\d+)?)\s*$') { $rates += [double]$Matches[1] }
        elseif ($p.Val -match '^(\d+(\.\d+)?)\s*Mbps') { $rates += [double]$Matches[1] }
    }
    $rxRate = ''
    $txRate = ''
    if ($rates.Count -ge 2) { $rxRate = [string]$rates[0]; $txRate = [string]$rates[1] }
    elseif ($rates.Count -eq 1) { $rxRate = [string]$rates[0] }

    $channel = ''
    foreach ($p in $pairs) {
        if ($p.Key -match 'Channel|ערוץ' -and $p.Val -match '^(\d{1,3})$') { $channel = $Matches[1]; break }
    }
    if (-not $channel) {
        foreach ($p in $pairs) {
            if ($p.Key -match 'SSID|BSSID|MAC|Mbps|%|GHz|MHz|802\.11') { continue }
            if ($p.Val -match '^(\d{1,3})$' -and [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le 233) { $channel = $Matches[1]; break }
        }
    }

    $connected = ($null -ne $signal) -or ($bssid -ne '')
    if (-not $connected) { return $null }
    if (-not $ssid) {
        $prof = Try-Collect { Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.InterfaceAlias -match 'Wi-?Fi|WLAN|אלחוטי' } | Select-Object -First 1 } 'NetConnectionProfile'
        if ($prof -and $prof.Name) { $ssid = [string]$prof.Name }
    }
    if (-not $ssid) { return $null }
    if ($ssid -match '^(מנותק|Disconnected|לא מחובר)$') { return $null }

    return [pscustomobject]@{
        Ssid    = $ssid
        Bssid   = $bssid
        Band    = $band
        Channel = $channel
        Signal  = $signal
        Radio   = $radio
        Auth    = $auth
        RxRate  = $rxRate
        TxRate  = $txRate
    }
}

function Collect-Network {
    $n = @{}
    $n.Adapters = @()
    $n.IpConfigs = @()
    $n.Wifi     = $null
    $n.Checks   = @()
    $n.TotalRx  = 0
    $n.TotalTx  = 0

    $adapters = Try-Collect { Get-NetAdapter -ErrorAction Stop } 'Get-NetAdapter'
    if ($adapters) {
        foreach ($a in $adapters) {
            $n.Adapters += [pscustomobject]@{
                Name        = [string]$a.Name
                Description = [string]$a.InterfaceDescription
                Status      = [string]$a.Status
                LinkSpeed   = [string]$a.LinkSpeed
                Mac         = [string]$a.MacAddress
                Index       = $a.ifIndex
                MediaType   = [string]$a.MediaType
                DriverVer   = [string]$a.DriverVersion
                DriverDate  = $a.DriverDate
            }
        }
    }

    $ips = Try-Collect { Get-NetIPConfiguration -ErrorAction Stop } 'Get-NetIPConfiguration'
    if ($ips) {
        foreach ($i in $ips) {
            $v4 = @()
            foreach ($a in @($i.IPv4Address)) { if ($a.IPAddress) { $v4 += [string]$a.IPAddress } }
            $gw = @()
            foreach ($g in @($i.IPv4DefaultGateway)) { if ($g.NextHop) { $gw += [string]$g.NextHop } }
            $dns = @()
            foreach ($d in @($i.DNSServer)) {
                foreach ($adr in @($d.ServerAddresses)) { if ($adr) { $dns += [string]$adr } }
            }
            $n.IpConfigs += [pscustomobject]@{
                Alias    = [string]$i.InterfaceAlias
                Index    = $i.InterfaceIndex
                IPv4     = ($v4 -join ', ')
                Gateway  = ($gw -join ', ')
                Dns      = ($dns -join ', ')
                IPv6     = (@($i.IPv6Address | ForEach-Object { $_.IPAddress }) -join ', ')
            }
        }
    }

    $stats = Try-Collect { Get-NetAdapterStatistics -ErrorAction Stop } 'Get-NetAdapterStatistics'
    if ($stats) {
        foreach ($st in $stats) {
            $n.TotalRx = $n.TotalRx + [double]$st.ReceivedBytes
            $n.TotalTx = $n.TotalTx + [double]$st.SentBytes
        }
    }

    # Wi-Fi: netsh output is parsed by value shape, not by label - works on localized Windows too
    $wlan = Try-Collect { & netsh wlan show interfaces } 'netsh wlan'
    if ($wlan) {
        $wifi = ConvertFrom-NetshWlan -Lines @($wlan)
        if ($wifi) {
            $n.Wifi = $wifi
            if ($null -ne $wifi.Signal -and $wifi.Signal -lt 40) {
                Add-Finding 'amber' 'Network' ('Weak Wi-Fi signal: {0}% ({1})' -f $wifi.Signal, $wifi.Ssid)
            }
        }
    }

    # Troubleshooting checks
    $gateway = ''
    foreach ($cfg in $n.IpConfigs) {
        if ($cfg.Gateway -and $cfg.Gateway -ne '') { $gateway = ($cfg.Gateway -split ',')[0].Trim(); break }
    }

    if ($gateway) {
        $ok = $false
        try { $ok = [bool](Test-Connection -ComputerName $gateway -Count 1 -Quiet -ErrorAction Stop) } catch { $ok = $false }
        $n.Checks += [pscustomobject]@{
            Name   = 'Default gateway'
            Target = $gateway
            Ok     = $ok
            Detail = 'ping'
        }
        if (-not $ok) { Add-Finding 'red' 'Network' ('No response from the router/gateway ({0})' -f $gateway) }
    } else {
        $n.Checks += [pscustomobject]@{ Name = 'Default gateway'; Target = '-'; Ok = $false; Detail = 'No gateway configured' }
    }

    $dnsOk = $false
    $dnsMs = -1
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $res = [System.Net.Dns]::GetHostAddresses('www.microsoft.com')
        $sw.Stop()
        $dnsMs = [int]$sw.ElapsedMilliseconds
        if ($res -and $res.Count -gt 0) { $dnsOk = $true }
    } catch { $dnsOk = $false }
    $n.Checks += [pscustomobject]@{
        Name   = 'Name resolution (DNS)'
        Target = 'www.microsoft.com'
        Ok     = $dnsOk
        Detail = ('{0} ms' -f $dnsMs)
    }
    if (-not $dnsOk) { Add-Finding 'red' 'Network' 'DNS resolution failed - no browsing even though there is a connection' }

    $tcp = Test-TcpPort -TargetHost '1.1.1.1' -Port 443 -TimeoutMs 2000
    $n.Checks += [pscustomobject]@{
        Name   = 'Internet egress'
        Target = '1.1.1.1:443'
        Ok     = $tcp.Ok
        Detail = ('{0} ms' -f $tcp.Ms)
    }
    if (-not $tcp.Ok) { Add-Finding 'red' 'Network' 'No internet egress (TCP 443 to 1.1.1.1 failed)' }

    return $n
}

# ============================================================
#  Collect: app usage
# ============================================================

function Collect-Apps {
    $a = @{}
    $a.Cpu        = @()
    $a.Mem        = @()
    $a.Disk       = @()
    $a.Net        = @()
    $a.TotalTcp   = 0
    $a.Established = 0
    $a.Listening  = 0

    $logical = 1
    $cs = Get-CimCached -ClassName 'Win32_ComputerSystem'
    if ($cs -and $cs.NumberOfLogicalProcessors) { $logical = [int]$cs.NumberOfLogicalProcessors }

    $procs = @{}
    $plist = Try-Collect { Get-Process -ErrorAction Stop } 'Get-Process'
    if ($plist) {
        foreach ($p in $plist) { $procs[[int]$p.Id] = $p }
    }

    $perf = Try-Collect { Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop } 'PerfProc'
    if ($perf) {
        $rows = @()
        foreach ($p in $perf) {
            $name = [string]$p.Name
            if ($name -eq '_Total' -or $name -eq 'Idle') { continue }
            $procId = 0
            try { $procId = [int]$p.IDProcess } catch { $procId = 0 }
            $cpu = 0
            try { $cpu = [double]$p.PercentProcessorTime / $logical } catch { $cpu = 0 }
            $io = 0
            try { $io = ([double]$p.IOReadBytesPersec + [double]$p.IOWriteBytesPersec) / 1MB } catch { $io = 0 }
            $mem = 0
            if ($procs.ContainsKey($procId)) {
                try { $mem = [double]$procs[$procId].WorkingSet64 / 1MB } catch { $mem = 0 }
            }
            $rows += [pscustomobject]@{
                Name   = $name
                Pid    = $procId
                Cpu    = [math]::Round($cpu, 1)
                MemMB  = [math]::Round($mem, 0)
                DiskMBs = [math]::Round($io, 2)
            }
        }
        $a.Cpu  = @($rows | Sort-Object -Property Cpu -Descending | Select-Object -First 12)
        $a.Mem  = @($rows | Sort-Object -Property MemMB -Descending | Select-Object -First 12)
        $a.Disk = @($rows | Sort-Object -Property DiskMBs -Descending | Select-Object -First 10)
    }

    $tcp = Try-Collect { Get-NetTCPConnection -ErrorAction Stop } 'Get-NetTCPConnection'
    if ($tcp) {
        $all = @($tcp)
        $a.TotalTcp = $all.Count
        $a.Established = @($all | Where-Object { $_.State -eq 'Established' }).Count
        $a.Listening   = @($all | Where-Object { $_.State -eq 'Listen' }).Count

        $netRows = @()
        $groups = $all | Group-Object -Property OwningProcess
        foreach ($g in $groups) {
            $procId = 0
            try { $procId = [int]$g.Name } catch { $procId = 0 }
            $pname = 'PID ' + [string]$procId
            if ($procs.ContainsKey($procId)) { $pname = [string]$procs[$procId].ProcessName }
            $est = @($g.Group | Where-Object { $_.State -eq 'Established' })
            $remote = @()
            foreach ($e in $est) {
                if ($e.RemoteAddress -and $e.RemoteAddress -ne '0.0.0.0' -and $e.RemoteAddress -ne '::') {
                    if ($remote -notcontains [string]$e.RemoteAddress) { $remote += [string]$e.RemoteAddress }
                }
            }
            $remoteText = ($remote -join ', ')
            if ($remoteText.Length -gt 90) { $remoteText = $remoteText.Substring(0, 90) + '...' }
            $netRows += [pscustomobject]@{
                Name        = $pname
                Pid         = $procId
                Total       = @($g.Group).Count
                Established = $est.Count
                RemoteCount = $remote.Count
                Remote      = $remoteText
            }
        }
        $a.Net = @($netRows | Sort-Object -Property Total -Descending | Select-Object -First 15)
    }

    return $a
}

function Collect-All {
    Clear-CimCache
    $script:Findings.Clear()
    $script:Errors.Clear()
    $script:Data = @{}

    $script:Data.System   = Collect-System
    $script:Data.Storage  = Collect-Storage
    $script:Data.Hardware = Collect-Hardware
    $script:Data.Cooling  = Collect-Cooling
    $script:Data.Network  = Collect-Network
    $script:Data.Apps     = Collect-Apps
    $script:Data.Stamp    = Get-Date

    $script:Collected = @{ System = $true; Storage = $true; Hardware = $true; Cooling = $true; Network = $true; Apps = $true }
}

# Staged collection: each stage is collected separately so the UI shows cards as they fill,
# instead of an empty screen until the end.
function Start-Collect {
    Clear-CimCache
    $script:Findings.Clear()
    $script:Errors.Clear()
    $script:Data = @{}
    $script:Collected = @{}
    $script:Data.Stamp = Get-Date
}

function Collect-Stage {
    param([string]$Name)

    if (-not $script:Data.ContainsKey('Stamp') -or $null -eq $script:Data.Stamp) {
        $script:Findings.Clear()
        $script:Errors.Clear()
        $script:Data = @{}
        $script:Collected = @{}
    }
    $t0 = Get-Date
    switch ([string]$Name) {
        'system'   { $script:Data.System   = Collect-System;   $script:Collected.System   = $true }
        'storage'  { $script:Data.Storage  = Collect-Storage;  $script:Collected.Storage  = $true }
        'hardware' { $script:Data.Hardware = Collect-Hardware; $script:Collected.Hardware = $true }
        'cooling'  { $script:Data.Cooling  = Collect-Cooling;  $script:Collected.Cooling  = $true }
        'network'  { $script:Data.Network  = Collect-Network;  $script:Collected.Network  = $true }
        'apps'     { $script:Data.Apps     = Collect-Apps;     $script:Collected.Apps     = $true }
        default    { }
    }
    $script:Data.Stamp = Get-Date
    $ms = [int]((Get-Date) - $t0).TotalMilliseconds
    Write-Log ('stage ' + $Name + ' took ' + $ms + ' ms')
    return $ms
}

# ============================================================
#  JSON model for the UI
# ============================================================

function Get-AreaStatus {
    $areas = @('System', 'Storage', 'Hardware', 'Devices', 'Cooling', 'Network', 'Security', 'Updates', 'Boot', 'Services')
    $out = @()
    foreach ($a in $areas) {
        $lvl = 'green'
        $label = 'OK'
        foreach ($f in @($script:Findings)) {
            if ($f.Area -ne $a) { continue }
            if ($f.Level -eq 'red') { $lvl = 'red' }
            elseif ($f.Level -eq 'amber' -and $lvl -ne 'red') { $lvl = 'amber' }
        }
        if ($lvl -eq 'red') { $label = 'Urgent' }
        elseif ($lvl -eq 'amber') { $label = 'Check' }
        $out += [ordered]@{ name = $a; level = $lvl; label = $label }
    }
    return $out
}

function Get-MachineModel {
    $d = $script:Data
    $sys = $d.System
    $hw = $d.Hardware
    $sto = $d.Storage
    if (-not $sys) { return '' }
    $model = (([string]$sys.Manufacturer + ' ' + [string]$sys.Model).Trim())
    if ([string]$sys.Model -and ([string]$sys.Model).StartsWith([string]$sys.Manufacturer)) { $model = [string]$sys.Model }
    return $model
}

function Build-ModelJson {
    param([switch]$Ready)
    $d = $script:Data
    $sys = $d.System
    $sto = $d.Storage
    $hw = $d.Hardware
    $coo = $d.Cooling
    $net = $d.Network
    $app = $d.Apps
    $mnt = $d.Maintenance

    $model = [ordered]@{}
    $meta = [ordered]@{}
    if ($sys) {
        $meta.machine = [string]$sys.ComputerName
        $meta.user = ([string]$sys.UserDomain + '\' + [string]$sys.UserName)
        $meta.os = ([string]$sys.OsCaption + ' ' + [string]$sys.DisplayVersion).Trim()
        $meta.model = Get-MachineModel
        $meta.ram = (Fmt-Bytes $sys.TotalRam)
        $meta.uptime = (Fmt-UptimeShort $sys.UpTime)
        $meta.isAdmin = [bool]$sys.IsAdmin
    }
    $meta.stamp = (Get-Date).ToString('dd/MM/yyyy HH:mm')
    $meta.version = $script:Version
    if ($sto) {
        $worst = 'OK'
        foreach ($dk in $sto.Disks) {
            $h = Get-HealthName $dk.Health
            if ($h -ne 'OK' -and $h -ne 'Unknown') { $worst = $h }
            if ($null -ne $dk.Wear -and $dk.Wear -ge 60) { $worst = ('Wear ' + [string]$dk.Wear + '%') }
        }
        $meta.storage = $worst
    }
    $model.meta = $meta
    $model.ready = [bool]$Ready
    $model.errors = @($script:Errors)
    $model.isAdmin = $false
    if ($sys) { $model.isAdmin = [bool]$sys.IsAdmin }
    $model.stages = @($script:Collected.Keys)
    $model.areas = @(Get-AreaStatus)

    $findings = @()
    foreach ($f in @(Get-SortedFindings)) {
        $findings += [ordered]@{ level = $f.Level; area = $f.Area; text = $f.Text; plain = $f.Plain; fix = $f.Fix }
    }
    $model.findings = $findings

    if ($sys) { $model.system = [ordered]@{ user = ([string]$sys.UserDomain + '\' + [string]$sys.UserName) } }

    if ($sto) {
        $vols = @()
        foreach ($v in $sto.Volumes) {
            $vols += [ordered]@{ letter = $v.Letter; hasLetter = [bool]$v.HasLetter; label = $v.Label; fs = $v.Fs; size = $v.Size; free = $v.Free; usedPct = $v.UsedPct }
        }
        $disks = @()
        foreach ($dk in $sto.Disks) {
            $disks += [ordered]@{ name = $dk.Name; media = $dk.Media; bus = $dk.Bus; size = $dk.Size; health = (Get-HealthName $dk.Health); wear = $dk.Wear; temp = $dk.Temp; hours = $dk.Hours }
        }
        $model.storage = [ordered]@{ volumes = $vols; disks = $disks; note = $sto.Note }
    }

    if ($hw) {
        $ram = @()
        foreach ($r in $hw.RamModules) {
            $ram += [ordered]@{ slot = $r.Slot; size = $r.SizeGB; type = $r.Type; mhz = $r.SpeedMHz; vendor = $r.Manufacturer; part = $r.PartNumber }
        }
        $gpus = @()
        foreach ($g in $hw.Gpus) {
            $gpus += [ordered]@{ name = $g.Name; driver = $g.DriverVersion; driverDate = (Fmt-DateOnly $g.DriverDate); ram = $g.AdapterRam; res = $g.Resolution }
        }
        $nics = @()
        foreach ($nc in $hw.Nics) {
            $nics += [ordered]@{ name = $nc.Name; mac = $nc.Mac; up = $nc.NetEnabled; type = $nc.Type }
        }
        $probs = @()
        foreach ($pd in $hw.ProblemDevices) {
            $probs += [ordered]@{ name = $pd.Name; class = $pd.Class; meaning = $pd.Meaning; code = $pd.Code }
        }
        $battery = $null
        if ($hw.Battery) {
            $battery = [ordered]@{ charge = $hw.Battery.ChargePct; wear = $hw.Battery.WearPct; cycles = $hw.Battery.Cycles; design = $hw.Battery.DesignMWh; full = $hw.Battery.FullMWh }
        }
        $hwo = [ordered]@{ ram = $ram; gpus = $gpus; nics = $nics; problems = $probs; battery = $battery }
        if ($hw.Cpu) {
            $hwo.cpu = $hw.Cpu.Name
            $hwo.cores = ([string]$hw.Cpu.Cores + ' cores / ' + [string]$hw.Cpu.Threads + ' threads')
            $hwo.mhz = $hw.Cpu.MaxClockMHz
        }
        if ($hw.Board) { $hwo.board = ($hw.Board.Manufacturer + ' ' + $hw.Board.Product) }
        if ($hw.Bios) {
            $hwo.bios = ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version)
            $hwo.biosDate = (Fmt-DateOnly $hw.Bios.ReleaseDate)
        }
        if ($hw.RamSlotsTotal) { $hwo.ramSlots = ([string]$hw.RamSlotsUsed + ' used of ' + [string]$hw.RamSlotsTotal) }
        $model.hardware = $hwo
    }

    if ($coo) {
        $sensors = @()
        foreach ($s in $coo.Sensors) {
            $unit = ''
            if ($s.Type -eq 'Temperature') { $unit = '°C' }
            elseif ($s.Type -eq 'Fan') { $unit = ' RPM' }
            elseif ($s.Type -eq 'Power') { $unit = ' W' }
            elseif ($s.Type -eq 'Load') { $unit = '%' }
            $sensors += [ordered]@{ type = $s.Type; name = $s.Name; value = $s.Value; unit = $unit }
        }
        $model.cooling = [ordered]@{ available = [bool]$coo.Available; source = $coo.Source; sensors = $sensors; note = $coo.Note }
    }

    if ($net) {
        $adapters = @()
        foreach ($a in $net.Adapters) {
            $adapters += [ordered]@{ name = $a.Name; desc = $a.Description; status = $a.Status; speed = $a.LinkSpeed; mac = $a.Mac }
        }
        $ips = @()
        foreach ($i in $net.IpConfigs) {
            $ips += [ordered]@{ alias = $i.Alias; ip = $i.IPv4; gw = $i.Gateway; dns = $i.Dns }
        }
        $checks = @()
        foreach ($c in $net.Checks) {
            $ms = $null
            if ([string]$c.Detail -match '(\d+)') { $ms = [int]$Matches[1] }
            $checks += [ordered]@{ name = $c.Name; target = $c.Target; ok = [bool]$c.Ok; ms = $ms }
        }
        $wifi = $null
        if ($net.Wifi) {
            $wifi = [ordered]@{ ssid = $net.Wifi.Ssid; bssid = $net.Wifi.Bssid; band = $net.Wifi.Band; channel = $net.Wifi.Channel; signal = $net.Wifi.Signal; rx = $net.Wifi.RxRate; tx = $net.Wifi.TxRate; auth = $net.Wifi.Auth; radio = $net.Wifi.Radio }
        }
        $model.network = [ordered]@{
            adapters = $adapters
            ips      = $ips
            checks   = $checks
            wifi     = $wifi
            traffic  = [ordered]@{ rx = $net.TotalRx; tx = $net.TotalTx }
        }
    }

    if ($app) {
        $procs = @()
        foreach ($p in $app.Cpu) {
            $procs += [ordered]@{ name = $p.Name; pid = $p.Pid; cpu = $p.Cpu; mem = $p.MemMB; disk = $p.DiskMBs }
        }
        $conns = @()
        foreach ($c in $app.Net) {
            $conns += [ordered]@{ name = $c.Name; pid = $c.Pid; total = $c.Total; est = $c.Established; remote = $c.Remote }
        }
        $model.apps = [ordered]@{ procs = $procs; conns = $conns; totals = [ordered]@{ tcp = $app.TotalTcp; est = $app.Established; listen = $app.Listening } }
    }

    return ($model | ConvertTo-Json -Depth 8 -Compress)
}

function Build-LiveJson {
    $snap = Get-LiveSnapshot
    $sys = $script:Data.System
    $live = [ordered]@{}
    if ($null -ne $snap.CpuPct) { $live.cpu = [int]$snap.CpuPct }
    if ($null -ne $snap.RamPct) { $live.ram = [int]$snap.RamPct }
    if ($sys) {
        $live.ramUsed = [double]$sys.TotalRam - [double]$sys.FreeRam
        $live.ramTotal = [double]$sys.TotalRam
    }
    if ($null -ne $snap.DiskPct) { $live.disk = [int]$snap.DiskPct }
    if ($null -ne $snap.DiskRead) { $live.diskR = $snap.DiskRead; $live.diskW = $snap.DiskWrite }
    if ($null -ne $snap.NetRx) { $live.netRx = $snap.NetRx; $live.netTx = $snap.NetTx }
    $live.time = (Get-Date).ToString('HH:mm:ss')

    $net = $script:Data.Network
    if ($net) {
        $path = @()
        foreach ($c in $net.Checks) {
            $ms = $null
            if ([string]$c.Detail -match '(\d+)') { $ms = [int]$Matches[1] }
            $path += [ordered]@{ name = $c.Name; target = $c.Target; ok = [bool]$c.Ok; ms = $ms }
        }
        $live.path = $path
    }
    return ($live | ConvertTo-Json -Depth 5 -Compress)
}

# Parses tracert output by shape: hop number, times in ms, IPv4/IPv6 address or hostname.
function ConvertFrom-Tracert {
    param([string[]]$Lines)

    $hops = @()
    foreach ($line in @($Lines)) {
        $t = [string]$line
        if ($t -match '^\s*(\d{1,2})\s+(.*)$') {
            $ttl = [int]$Matches[1]
            $rest = $Matches[2]
            $ms = $null
            if ($rest -match '<\s*1\s*ms') { $ms = 1 }
            elseif ($rest -match '(\d+)\s*ms') { $ms = [int]$Matches[1] }
            $ip = ''
            if ($rest -match '(\d{1,3}(\.\d{1,3}){3})') { $ip = $Matches[1] }
            if (-not $ip -and $rest -match '(([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4})') { $ip = $Matches[1] }
            if (-not $ip -and $rest -match '([a-zA-Z0-9\.\-]+\.[a-zA-Z]{2,})') { $ip = $Matches[1] }
            if (-not $ip) { $ip = '*' }
            $hops += [ordered]@{ ttl = $ttl; ip = $ip; ms = $ms }
        }
    }
    return $hops
}

function Get-RouteJson {
    param([string]$Target = '1.1.1.1', [int]$MaxHops = 12)
    $hops = @()
    try {
        $raw = & tracert.exe -d -h $MaxHops -w 400 $Target 2>$null
        $hops = ConvertFrom-Tracert -Lines @($raw)
    } catch { }
    return (ConvertTo-Json -InputObject @($hops) -Depth 3 -Compress)
}

# ============================================================
#  Live metrics (for the UI)
# ============================================================

$script:LiveState = @{ Rx = $null; Tx = $null; At = $null }

function Get-LiveSnapshot {
    $snap = @{}
    $snap.CpuPct  = $null
    $snap.RamPct  = $null
    $snap.DiskPct = $null
    $snap.DiskRead  = $null
    $snap.DiskWrite = $null
    $snap.NetRx   = $null
    $snap.NetTx   = $null

    $cpu = Try-Collect { Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop } 'PerfOS'
    if ($cpu) { $snap.CpuPct = [int]$cpu.PercentProcessorTime }

    $os = Get-CimCached -ClassName 'Win32_OperatingSystem'
    if ($os) {
        $total = [double]$os.TotalVisibleMemorySize
        $free  = [double]$os.FreePhysicalMemory
        if ($total -gt 0) { $snap.RamPct = [math]::Round(100 - (($free / $total) * 100), 0) }
    }

    $disk = Try-Collect { Get-CimInstance -ClassName Win32_PerfFormattedData_PerfDisk_LogicalDisk -Filter "Name='_Total'" -ErrorAction Stop } 'PerfDisk'
    if ($disk) {
        $snap.DiskPct = [int]$disk.PercentDiskTime
        $snap.DiskRead  = [math]::Round(([double]$disk.DiskReadBytesPersec / 1MB), 1)
        $snap.DiskWrite = [math]::Round(([double]$disk.DiskWriteBytesPersec / 1MB), 1)
    }

    $stats = Try-Collect { Get-NetAdapterStatistics -ErrorAction Stop } 'NetStats'
    if ($stats) {
        $rx = 0
        $tx = 0
        foreach ($st in $stats) {
            $rx = $rx + [double]$st.ReceivedBytes
            $tx = $tx + [double]$st.SentBytes
        }
        $now = Get-Date
        if ($null -ne $script:LiveState.Rx -and $null -ne $script:LiveState.At) {
            $secs = ($now - $script:LiveState.At).TotalSeconds
            if ($secs -gt 0.2) {
                $snap.NetRx = [math]::Round((($rx - $script:LiveState.Rx) / $secs) / 1KB, 0)
                $snap.NetTx = [math]::Round((($tx - $script:LiveState.Tx) / $secs) / 1KB, 0)
            }
        }
        $script:LiveState.Rx = $rx
        $script:LiveState.Tx = $tx
        $script:LiveState.At = $now
    }

    return [pscustomobject]$snap
}

# ============================================================
#  HTML report
# ============================================================

function Html-Table {
    param(
        [string[]]$Headers,
        [object[]]$Rows,
        [string]$Note = ''
    )
    $out = New-Object System.Collections.ArrayList
    $null = $out.Add('<div class="tw"><table>')
    $null = $out.Add('<thead><tr>')
    foreach ($h in $Headers) { $null = $out.Add('<th>' + (Esc $h) + '</th>') }
    $null = $out.Add('</tr></thead><tbody>')
    $rowCount = 0
    if ($Rows) { $rowCount = @($Rows).Count }
    if ($rowCount -eq 0) {
        $null = $out.Add('<tr><td class="empty" colspan="' + [string]$Headers.Count + '">No data to show</td></tr>')
    } else {
        foreach ($row in $Rows) {
            $null = $out.Add('<tr>')
            foreach ($cell in $row) {
                $v = ''
                if ($null -ne $cell) { $v = [string]$cell }
                $null = $out.Add('<td>' + $v + '</td>')
            }
            $null = $out.Add('</tr>')
        }
    }
    $null = $out.Add('</tbody></table></div>')
    if ($Note) { $null = $out.Add('<p class="note">' + (Esc $Note) + '</p>') }
    return ($out -join "`n")
}

function Chip {
    param([string]$Level, [string]$Text)
    return ('<span class="chip {0}">{1}</span>' -f $Level, (Esc $Text))
}

function Bar {
    param($Pct)
    $p = 0
    try { $p = [double]$Pct } catch { $p = 0 }
    if ($p -lt 0) { $p = 0 }
    if ($p -gt 100) { $p = 100 }
    $cls = 'bar'
    if ($p -ge 92) { $cls = 'bar red' }
    elseif ($p -ge 85) { $cls = 'bar amber' }
    return ('<div class="{0}"><i style="width:{1}%"></i></div>' -f $cls, [math]::Round($p, 1))
}

function Html-Kpi {
    param([string]$Caption, [string]$Value, [string]$Sub = '')
    $s = ''
    if ($Sub) { $s = '<div class="kpi-sub">' + $Sub + '</div>' }
    return ('<div class="kpi"><div class="kpi-cap">{0}</div><div class="kpi-val">{1}</div>{2}</div>' -f (Esc $Caption), (Esc $Value), $s)
}

function Build-ReportHtml {
    $d = $script:Data
    $sys = $d.System
    $sto = $d.Storage
    $hw  = $d.Hardware
    $coo = $d.Cooling
    $net = $d.Network
    $app = $d.Apps

    $p = New-Object System.Collections.ArrayList

    $css = @'
:root {
  --bg: #f4f5f7;
  --card: #ffffff;
  --ink: #1d2330;
  --muted: #667085;
  --line: #e4e7ec;
  --red: #d92d20;
  --amber: #dc6803;
  --green: #079455;
  --blue: #175cd3;
}
* { box-sizing: border-box; }
body {
  margin: 0;
  background: var(--bg);
  color: var(--ink);
  font-family: "Segoe UI", Arial, sans-serif;
  font-size: 15px;
  line-height: 1.55;
  direction: ltr;
}
.wrap { max-width: 1180px; margin: 0 auto; padding: 24px 18px 60px; }
header.top {
  background: linear-gradient(135deg, #12324f, #1c4f7c);
  color: #fff;
  border-radius: 14px;
  padding: 22px 24px;
  margin-bottom: 18px;
}
header.top h1 { margin: 0 0 6px; font-size: 26px; }
header.top .meta { color: #c9dcee; font-size: 14px; }
.badges { margin-top: 12px; }
.badge {
  display: inline-block;
  background: rgba(255,255,255,0.14);
  border: 1px solid rgba(255,255,255,0.28);
  color: #fff;
  border-radius: 999px;
  padding: 3px 12px;
  font-size: 12.5px;
  margin: 0 0 6px 6px;
}
section {
  background: var(--card);
  border: 1px solid var(--line);
  border-radius: 14px;
  padding: 18px 20px 20px;
  margin-bottom: 16px;
}
section > h2 {
  margin: 0 0 4px;
  font-size: 20px;
  display: flex;
  align-items: center;
  gap: 8px;
}
section > h2 .num {
  background: #eaf1fb;
  color: var(--blue);
  border-radius: 8px;
  font-size: 13px;
  padding: 1px 9px;
  font-weight: 700;
}
.sub { color: var(--muted); font-size: 13.5px; margin: 0 0 14px; }
.kpis { display: flex; flex-wrap: wrap; gap: 10px; margin: 0 0 6px; }
.kpi {
  flex: 1 1 150px;
  border: 1px solid var(--line);
  border-radius: 12px;
  padding: 10px 12px;
  background: #fbfcfd;
}
.kpi-cap { color: var(--muted); font-size: 12.5px; }
.kpi-val { font-size: 21px; font-weight: 700; margin-top: 2px; }
.kpi-sub { color: var(--muted); font-size: 12px; }
.tw { overflow-x: auto; margin: 10px 0 4px; }
table { width: 100%; border-collapse: collapse; font-size: 14px; }
th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid var(--line); vertical-align: top; }
th { background: #f7f9fb; color: #475467; font-weight: 600; font-size: 13px; white-space: nowrap; }
tbody tr:nth-child(even) { background: #fcfcfd; }
td.empty { color: var(--muted); text-align: center; }
.chip {
  display: inline-block;
  border-radius: 999px;
  padding: 1px 10px;
  font-size: 12.5px;
  font-weight: 600;
  white-space: nowrap;
}
.chip.red { background: #fee4e2; color: var(--red); }
.chip.amber { background: #fef0c7; color: var(--amber); }
.chip.green { background: #d1fadf; color: var(--green); }
.chip.info { background: #e0eaff; color: var(--blue); }
.bar { background: #eef1f5; border-radius: 999px; height: 9px; width: 100%; min-width: 90px; overflow: hidden; }
.bar i { display: block; height: 100%; background: var(--green); border-radius: 999px; }
.bar.amber i { background: var(--amber); }
.bar.red i { background: var(--red); }
.note { color: var(--muted); font-size: 13px; margin: 8px 0 0; }
.callout {
  border: 1px solid var(--line);
  border-left: 5px solid var(--blue);
  background: #f8fbff;
  border-radius: 10px;
  padding: 12px 14px;
  margin: 12px 0 0;
  font-size: 14px;
}
.callout.warn { border-left-color: var(--amber); background: #fffbf0; }
.callout a { color: var(--blue); }
.clean {
  border: 1px solid #abefc6;
  background: #ecfdf3;
  border-radius: 10px;
  padding: 14px 16px;
  color: #05603a;
  font-weight: 600;
}
footer { color: var(--muted); font-size: 12.5px; text-align: center; margin-top: 22px; }
@media print {
  body { background: #fff; }
  section { break-inside: avoid; }
}
'@

    $null = $p.Add('<!DOCTYPE html>')
    $null = $p.Add('<html lang="en" dir="ltr">')
    $null = $p.Add('<head>')
    $null = $p.Add('<meta charset="utf-8">')
    $null = $p.Add('<meta name="viewport" content="width=device-width, initial-scale=1">')
    $title = 'Computer status report'
    if ($sys -and $sys.ComputerName) { $title = $title + ' - ' + $sys.ComputerName }
    $null = $p.Add('<title>' + (Esc $title) + '</title>')
    $null = $p.Add('<style>')
    $null = $p.Add($css)
    $null = $p.Add('</style>')
    $null = $p.Add('</head>')
    $null = $p.Add('<body><div class="wrap">')

    # Header
    $null = $p.Add('<header class="top">')
    $null = $p.Add('<h1>Computer status report</h1>')
    $machine = ''
    if ($sys) { $machine = [string]$sys.ComputerName }
    $stamp = ''
    if ($d.Stamp) { $stamp = ([datetime]$d.Stamp).ToString('dd/MM/yyyy HH:mm') }
    $null = $p.Add('<div class="meta">' + (Esc $machine) + ' | ' + (Esc $stamp) + '</div>')
    $null = $p.Add('<div class="badges">')
    if ($sys) {
        $null = $p.Add('<span class="badge">' + (Esc ('User: ' + $sys.UserName)) + '</span>')
        $null = $p.Add('<span class="badge">' + (Esc ('Windows ' + $sys.OsCaption)) + '</span>')
        if ($sys.IsAdmin) {
            $null = $p.Add('<span class="badge">running as admin</span>')
        } else {
            $null = $p.Add('<span class="badge">no admin rights</span>')
        }
    }
    $null = $p.Add('<span class="badge">read-only</span>')
    $null = $p.Add('</div>')
    $null = $p.Add('</header>')

    # Bottom line
    $findings = @(Get-SortedFindings)
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">1</span> Bottom line</h2>')
    $null = $p.Add('<p class="sub">Things that need attention, most severe first. Everything else is fine.</p>')
    if ($findings.Count -eq 0) {
        $null = $p.Add('<div class="clean">No findings. Disks, memory, cooling and network look healthy.</div>')
    } else {
        $rows = @()
        foreach ($f in $findings) {
            $lvl = $f.Level
            $label = 'Info'
            if ($lvl -eq 'red') { $label = 'Urgent' }
            elseif ($lvl -eq 'amber') { $label = 'Check' }
            elseif ($lvl -eq 'green') { $label = 'OK' }
            $rows += , @((Chip $lvl $label), (Esc $f.Area), (Esc $f.Text))
        }
        $null = $p.Add((Html-Table -Headers @('Severity', 'Area', 'Finding') -Rows $rows))
    }
    $null = $p.Add('</section>')

    # Current metrics: two samples about a second apart, otherwise the network
    # rate has no previous counter to compare against and shows "-" on a fresh run.
    $null = Get-LiveSnapshot
    Start-Sleep -Milliseconds 1000
    $live = Get-LiveSnapshot
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">2</span> Status now</h2>')
    $null = $p.Add('<p class="sub">A snapshot taken while the report was generated.</p>')
    $null = $p.Add('<div class="kpis">')
    $cpuText = '-'
    if ($null -ne $live.CpuPct) { $cpuText = [string]$live.CpuPct + '%' }
    $ramText = '-'
    if ($null -ne $live.RamPct) { $ramText = [string]$live.RamPct + '%' }
    $diskText = '-'
    if ($null -ne $live.DiskPct) { $diskText = [string]$live.DiskPct + '%' }
    $netText = '-'
    if ($null -ne $live.NetRx) { $netText = (Ltr ('{0} / {1} KB/s' -f $live.NetRx, $live.NetTx)) }
    $null = $p.Add((Html-Kpi 'CPU load' $cpuText))
    $null = $p.Add((Html-Kpi 'Memory used' $ramText))
    $null = $p.Add((Html-Kpi 'Disk activity' $diskText))
    $null = $p.Add((Html-Kpi 'Network (download/upload)' $netText))
    if ($sys) {
        $null = $p.Add((Html-Kpi 'Uptime' (Fmt-UptimeShort $sys.UpTime)))
    }
    $null = $p.Add('</div>')
    $null = $p.Add('</section>')

    # System
    if ($sys) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">3</span> System</h2>')
        $rows = @()
        $rows += , @('Computer name', (Esc $sys.ComputerName))
        $rows += , @('User', (Esc ($sys.UserDomain + '\' + $sys.UserName)))
        $rows += , @('Operating system', (Esc ($sys.OsCaption + ' ' + $sys.DisplayVersion)))
        $rows += , @('Version and build', (Esc ('Windows ' + $sys.OsVersion + ' / ' + $sys.OsBuild)))
        $rows += , @('Architecture', (Esc $sys.OsArch))
        $rows += , @('Vendor and model', (Esc (([string]$sys.Manufacturer + ' ' + [string]$sys.Model).Trim())))
        $rows += , @('Logical processors', (Esc ([string]$sys.LogicalProcessors)))
        $rows += , @('Physical memory', (Esc (Fmt-Bytes $sys.TotalRam)))
        $rows += , @('Free memory', (Esc (Fmt-Bytes $sys.FreeRam)))
        $rows += , @('Uptime', (Esc (Fmt-Uptime $sys.UpTime)))
        $rows += , @('Install date', (Esc (Fmt-Date $sys.InstallDate)))
        $rows += , @('Time zone', (Esc $sys.TimeZone))
        $rows += , @('PowerShell version', (Esc $sys.PsVersion))
        $null = $p.Add((Html-Table -Headers @('Field', 'Value') -Rows $rows))
        $null = $p.Add('</section>')
    }

    # Storage
    if ($sto) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">4</span> Storage</h2>')
        $null = $p.Add('<p class="sub">Free space, health, wear and temperature of the disks.</p>')
        $rows = @()
        $hidden = 0
        foreach ($v in $sto.Volumes) {
            if (-not $v.HasLetter) { $hidden++; continue }
            $rows += , @(
                (Esc $v.Letter),
                (Esc $v.Label),
                (Esc $v.Fs),
                (Esc (Fmt-Bytes $v.Size)),
                (Esc (Fmt-Bytes $v.Free)),
                ((Esc ([string]$v.UsedPct + '%')) + (Bar $v.UsedPct))
            )
        }
        $null = $p.Add((Html-Table -Headers @('Drive', 'Label', 'File system', 'Size', 'Free', 'Used') -Rows $rows))
        if ($hidden -gt 0) {
            $null = $p.Add('<p class="sub">' + $hidden + ' system partitions without a drive letter (EFI/recovery) are not shown in the report.</p>')
        }
        $diskRows = @()
        foreach ($dk in $sto.Disks) {
            $wearText = '-'
            if ($null -ne $dk.Wear) { $wearText = [string]$dk.Wear + '%' }
            $tempText = '-'
            if ($null -ne $dk.Temp) { $tempText = (Ltr ([string]$dk.Temp + '°C')) }
            $hoursText = '-'
            if ($null -ne $dk.Hours) { $hoursText = (Fmt-Num $dk.Hours 0 'Hours') }
            $health = Get-HealthName $dk.Health
            $diskRows += , @(
                (Esc $dk.Name),
                (Esc $dk.Media),
                (Esc $dk.Bus),
                (Esc (Fmt-Bytes $dk.Size)),
                (Esc $health),
                (Esc $wearText),
                (Esc $tempText),
                (Esc $hoursText)
            )
        }
        $null = $p.Add((Html-Table -Headers @('Disk', 'Type', 'Bus', 'Size', 'Health', 'Wear', 'Temperature', 'Power-on hours') -Rows $diskRows -Note $sto.Note))
        if ($sto.Smart -and @($sto.Smart).Count -gt 0) {
            $srows = @()
            foreach ($sm in $sto.Smart) {
                $txt = 'No predicted failure'
                $lvl = 'green'
                if ($sm.PredictFailure) { $txt = 'Failure predicted'; $lvl = 'red' }
                $srows += , @((Esc $sm.Instance), (Chip $lvl $txt))
            }
            $null = $p.Add((Html-Table -Headers @('Device', 'SMART') -Rows $srows))
        }
        $null = $p.Add('</section>')
    }

    # Hardware
    if ($hw) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">5</span> Hardware</h2>')
        $rows = @()
        if ($hw.Cpu) {
            $rows += , @('CPU', (Esc $hw.Cpu.Name))
            $rows += , @('Cores / threads', (Esc ([string]$hw.Cpu.Cores + ' / ' + [string]$hw.Cpu.Threads)))
            $rows += , @('Max speed', (Esc (Ltr ([string]$hw.Cpu.MaxClockMHz + ' MHz'))))
            $rows += , @('Chassis', (Esc $hw.Cpu.Socket))
        }
        if ($hw.Board) {
            $rows += , @('Motherboard', (Esc ($hw.Board.Manufacturer + ' ' + $hw.Board.Product)))
        }
        if ($hw.Bios) {
            $rows += , @('BIOS', (Esc ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version)))
            $rows += , @('BIOS date', (Esc (Fmt-Date $hw.Bios.ReleaseDate)))
        }
        if ($hw.SystemModel) { $rows += , @('System model', (Esc $hw.SystemModel)) }
        if ($hw.RamSlotsTotal) {
            $rows += , @('Memory slots', (Esc ([string]$hw.RamSlotsUsed + ' used of ' + [string]$hw.RamSlotsTotal)))
        }
        if ($hw.Battery) {
            $wearText = 'Unavailable'
            if ($null -ne $hw.Battery.WearPct) { $wearText = [string]$hw.Battery.WearPct + '%' }
            $rows += , @('Battery', (Esc ('Charge ' + [string]$hw.Battery.ChargePct + '% | wear ' + $wearText)))
            if ($hw.Battery.Cycles) { $rows += , @('Charge cycles', (Esc ([string]$hw.Battery.Cycles))) }
        }
        $null = $p.Add((Html-Table -Headers @('Field', 'Value') -Rows $rows))

        $rrows = @()
        foreach ($m in $hw.RamModules) {
            $rrows += , @(
                (Esc $m.Slot),
                (Esc (Ltr ([string]$m.SizeGB + ' GB'))),
                (Esc $m.Type),
                (Esc (Ltr ([string]$m.SpeedMHz + ' MHz'))),
                (Esc $m.Manufacturer),
                (Esc $m.PartNumber)
            )
        }
        $null = $p.Add((Html-Table -Headers @('Slot', 'Size', 'Type', 'Speed', 'Vendor', 'Part number') -Rows $rrows))

        $grows = @()
        foreach ($g in $hw.Gpus) {
            $grows += , @(
                (Esc $g.Name),
                (Esc $g.DriverVersion),
                (Esc (Fmt-Date $g.DriverDate)),
                (Esc (Fmt-Bytes $g.AdapterRam)),
                (Esc (Ltr $g.Resolution))
            )
        }
        $null = $p.Add((Html-Table -Headers @('Graphics card', 'Driver version', 'Driver date', 'Memory', 'Resolution') -Rows $grows))

        $nrows = @()
        foreach ($nc in $hw.Nics) {
            $enabled = 'No'
            if ($nc.NetEnabled) { $enabled = 'Yes' }
            $nrows += , @(
                (Esc $nc.Name),
                (Esc $nc.Mac),
                (Esc $enabled),
                (Esc $nc.Type)
            )
        }
        $null = $p.Add((Html-Table -Headers @('Network card', 'MAC address', 'Connected', 'Type') -Rows $nrows))

        $prows = @()
        foreach ($pd in $hw.ProblemDevices) {
            $lvl = 'amber'
            if ($pd.Code -eq 28 -or $pd.Code -eq 43 -or $pd.Code -eq 10) { $lvl = 'red' }
            $prows += , @((Esc $pd.Name), (Esc $pd.Class), (Esc $pd.Meaning), (Chip $lvl ('Code ' + [string]$pd.Code)))
        }
        $null = $p.Add((Html-Table -Headers @('Device', 'Class', 'Meaning', 'Code') -Rows $prows -Note 'Devices report a non-zero error code. Usually that means a missing driver.'))
        $null = $p.Add('</section>')
    }

    # Cooling
    if ($coo) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">6</span> Cooling and fans</h2>')
        if ($coo.Available) {
            $null = $p.Add('<p class="sub">' + (Esc ('Data source: ' + $coo.Source)) + '</p>')
            $rows = @()
            foreach ($s in $coo.Sensors) {
                $typeName = $s.Type
                if ($typeName -eq 'Temperature') { $typeName = 'Temperature' }
                elseif ($typeName -eq 'Fan') { $typeName = 'Fan' }
                elseif ($typeName -eq 'Power') { $typeName = 'Power supply' }
                elseif ($typeName -eq 'Load') { $typeName = 'Load' }
                $unit = ''
                if ($s.Type -eq 'Temperature') { $unit = '°C' }
                elseif ($s.Type -eq 'Fan') { $unit = 'RPM' }
                elseif ($s.Type -eq 'Power') { $unit = 'W' }
                elseif ($s.Type -eq 'Load') { $unit = '%' }
                $rows += , @((Esc $typeName), (Esc $s.Name), (Esc (Fmt-SensorValue $s.Value $unit)))
            }
            $null = $p.Add((Html-Table -Headers @('Type', 'Sensor', 'Value') -Rows $rows))
        } else {
            $null = $p.Add('<p class="sub">Fan speeds and accurate temperatures need an external sensor tool.</p>')
            $null = $p.Add('<div class="callout warn">')
            $null = $p.Add('<strong>How to enable:</strong><br>')
            $null = $p.Add('1. Download LibreHardwareMonitor from the official source only: <a href="https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases">github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases</a><br>')
            $null = $p.Add('2. Run the software as admin and leave it open.<br>')
            $null = $p.Add('3. If the Options menu has a WMI Provider entry, enable it.<br>')
            $null = $p.Add('4. Run this tool again. The tool itself downloads and installs nothing.')
            $null = $p.Add('</div>')
        }
        $null = $p.Add('</section>')
    }

    # Network
    if ($net) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">7</span> Network</h2>')
        $crows = @()
        foreach ($chk in $net.Checks) {
            $lvl = 'red'
            $txt = 'Failed'
            if ($chk.Ok) { $lvl = 'green'; $txt = 'OK' }
            $crows += , @((Esc $chk.Name), (Esc $chk.Target), (Chip $lvl $txt), (Esc $chk.Detail))
        }
        $null = $p.Add((Html-Table -Headers @('Check', 'Target', 'Result', 'Details') -Rows $crows))

        $arows = @()
        foreach ($a in $net.Adapters) {
            $arows += , @(
                (Esc $a.Name),
                (Esc $a.Description),
                (Esc $a.Status),
                (Esc (Ltr $a.LinkSpeed)),
                (Esc $a.Mac)
            )
        }
        $null = $p.Add((Html-Table -Headers @('Adapter', 'Description', 'Status', 'Speed', 'MAC') -Rows $arows))

        $irows = @()
        foreach ($ic in $net.IpConfigs) {
            $irows += , @(
                (Esc $ic.Alias),
                (Esc $ic.IPv4),
                (Esc $ic.Gateway),
                (Esc $ic.Dns)
            )
        }
        $null = $p.Add((Html-Table -Headers @('Adapter', 'IP address', 'Gateway', 'DNS servers') -Rows $irows))

        if ($net.Wifi) {
            $null = $p.Add('<div class="callout">')
            $null = $p.Add('<strong>Wi-Fi:</strong> ' + (Esc $net.Wifi.Ssid) + ' | signal ' + (Esc ([string]$net.Wifi.Signal + '%')) + ' | ' + (Esc $net.Wifi.Radio) + ' | ' + (Esc $net.Wifi.Auth))
            $null = $p.Add('</div>')
        }
        $null = $p.Add('<p class="note">' + (Esc ('Cumulative traffic since boot: download ' + (Fmt-Bytes $net.TotalRx) + ', upload ' + (Fmt-Bytes $net.TotalTx))) + '</p>')
        $null = $p.Add('</section>')
    }

    # Apps
    if ($app) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">8</span> Apps</h2>')
        $null = $p.Add('<p class="sub">' + (Esc ('TCP connections now: ' + [string]$app.TotalTcp + ' (active ' + [string]$app.Established + ', listening ' + [string]$app.Listening + ')')) + '</p>')
        $rows = @()
        foreach ($r in $app.Cpu) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc ((Fmt-Num $r.Cpu 1) + '%')))
        }
        $null = $p.Add((Html-Table -Headers @('Process', 'PID', 'CPU') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Mem) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc (Ltr ((Fmt-Num $r.MemMB 0) + ' MB'))))
        }
        $null = $p.Add((Html-Table -Headers @('Process', 'PID', 'Memory') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Disk) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc (Ltr ((Fmt-Num $r.DiskMBs 2) + ' MB/s'))))
        }
        $null = $p.Add((Html-Table -Headers @('Process', 'PID', 'Disk') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Net) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc ([string]$r.Total)), (Esc ([string]$r.Established)), (Esc $r.Remote))
        }
        $null = $p.Add((Html-Table -Headers @('Process', 'PID', 'Connections', 'Active', 'Remote addresses') -Rows $rows -Note 'Connection counts per process, not traffic volume. Per-process traffic volume needs a separate measurement tool.'))
        $null = $p.Add('</section>')
    }

    # What was not collected
    $errs = @($script:Errors)
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">9</span> What was not collected</h2>')
    if ($errs.Count -eq 0) {
        $null = $p.Add('<p class="sub">All checks completed.</p>')
    } else {
        $null = $p.Add('<p class="sub">The following items were not available in this environment. The tool continues without them.</p>')
        $rows = @()
        foreach ($e in $errs) { $rows += , @((Esc $e)) }
        $null = $p.Add((Html-Table -Headers @('Item') -Rows $rows))
    }
    $null = $p.Add('</section>')

    $null = $p.Add('<footer>')
    $null = $p.Add((Esc ('Generated by Win11Toolbox ' + $script:Version + ' | ' + $script:ReadOnlyNote)))
    $null = $p.Add('</footer>')
    $null = $p.Add('</div></body></html>')

    return ($p -join "`n")
}

function Save-Report {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $script:OutDir)) {
        New-Item -ItemType Directory -Path $script:OutDir -Force | Out-Null
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $name = 'Win11-{0}-{1}.html' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd-HHmm')
        $Path = Join-Path -Path $script:OutDir -ChildPath $name
    }
    $html = Build-ReportHtml
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($Path, $html, $enc)
    Write-Log ('report written: ' + $Path)
    return $Path
}


# ============================================================
#  Text mode (no UI)
# ============================================================

function Invoke-CliMode {
    try { & chcp.com 65001 | Out-Null } catch { }
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [Console]::OutputEncoding = $utf8
        $OutputEncoding = $utf8
    } catch { }

    Write-Host ''
    Write-Host ('  ' + $script:AppTitle + ' ' + $script:Version + '  |  ' + $script:ReadOnlyNote) -ForegroundColor Cyan
    Write-Host '  Collecting data...' -ForegroundColor Gray
    Collect-All

    $sys = $script:Data.System
    if ($sys) {
        Write-Host ''
        Write-Host ('  Computer: ' + $sys.ComputerName + '  |  ' + $sys.OsCaption + ' ' + $sys.DisplayVersion + '  |  ' + $sys.Model)
        Write-Host ('  Memory: ' + (Fmt-Bytes $sys.TotalRam) + '  |  used ' + [string]$sys.RamUsedPct + '%  |  up ' + (Fmt-Uptime $sys.UpTime))
    }

    $findings = @(Get-SortedFindings)
    Write-Host ''
    if ($findings.Count -eq 0) {
        Write-Host '  No findings.' -ForegroundColor Green
    } else {
        Write-Host ('  Findings (' + $findings.Count + '):') -ForegroundColor Yellow
        foreach ($f in $findings) {
            $color = 'Gray'
            if ($f.Level -eq 'red') { $color = 'Red' }
            elseif ($f.Level -eq 'amber') { $color = 'Yellow' }
            elseif ($f.Level -eq 'green') { $color = 'Green' }
            Write-Host ('   - [' + $f.Area + '] ' + $f.Text) -ForegroundColor $color
        }
    }

    $path = Save-Report
    Write-Host ''
    Write-Host ('  Report saved: ' + $path) -ForegroundColor Cyan
    if (-not $NoOpen) {
        try { Start-Process -FilePath $path | Out-Null } catch { }
    }
}

# ============================================================
#  Graphical UI
# ============================================================

function New-Grid {
    param(
        [string[]]$Columns,
        [int[]]$Weights = @()
    )
    $g = New-Object System.Windows.Forms.DataGridView
    $g.Dock = 'Fill'
    $g.ReadOnly = $true
    $g.AllowUserToAddRows = $false
    $g.AllowUserToDeleteRows = $false
    $g.AllowUserToResizeRows = $false
    $g.RowHeadersVisible = $false
    $g.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
    $g.MultiSelect = $false
    $g.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
    $g.BackgroundColor = [System.Drawing.Color]::White
    $g.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $g.GridColor = [System.Drawing.Color]::FromArgb(233, 236, 240)
    $g.EnableHeadersVisualStyles = $false
    $g.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(246, 248, 250)
    $g.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(71, 84, 103)
    $g.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $g.ColumnHeadersHeightSizeMode = [System.Windows.Forms.DataGridViewColumnHeadersHeightSizeMode]::DisableResizing
    $g.ColumnHeadersHeight = 30
    $g.RowTemplate.Height = 25
    $g.DefaultCellStyle.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $g.DefaultCellStyle.Alignment = [System.Windows.Forms.DataGridViewContentAlignment]::MiddleRight
    $g.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(251, 252, 253)
    $g.RightToLeft = [System.Windows.Forms.RightToLeft]::Yes

    $i = 0
    foreach ($c in $Columns) {
        $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $col.HeaderText = $c
        $col.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::Automatic
        if ($Weights.Count -gt $i -and $Weights[$i] -gt 0) { $col.FillWeight = [single]$Weights[$i] }
        [void]$g.Columns.Add($col)
        $i++
    }
    return $g
}

function Set-GridRows {
    param($Grid, $Rows)
    try {
        $Grid.SuspendLayout()
        $Grid.Rows.Clear()
        if ($Rows) {
            foreach ($r in $Rows) {
                [void]$Grid.Rows.Add([object[]]$r)
            }
        }
    } finally {
        $Grid.ResumeLayout()
    }
}

function New-Card {
    param([string]$Name, [string]$Caption)
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Dock = 'Fill'
    $panel.Margin = New-Object System.Windows.Forms.Padding(4)
    $panel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $panel.BackColor = [System.Drawing.Color]::White

    $inner = New-Object System.Windows.Forms.TableLayoutPanel
    $inner.Dock = 'Fill'
    $inner.ColumnCount = 1
    $inner.RowCount = 2
    $rs1 = New-Object System.Windows.Forms.RowStyle
    $rs1.SizeType = [System.Windows.Forms.SizeType]::AutoSize
    [void]$inner.RowStyles.Add($rs1)
    $rs2 = New-Object System.Windows.Forms.RowStyle
    $rs2.SizeType = [System.Windows.Forms.SizeType]::Percent
    $rs2.Height = 100
    [void]$inner.RowStyles.Add($rs2)

    $cap = New-Object System.Windows.Forms.Label
    $cap.Text = $Caption
    $cap.AutoSize = $true
    $cap.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $cap.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $cap.Margin = New-Object System.Windows.Forms.Padding(10, 8, 10, 0)

    $val = New-Object System.Windows.Forms.Label
    $val.Text = '-'
    $val.Dock = 'Fill'
    $val.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
    $val.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $val.ForeColor = [System.Drawing.Color]::FromArgb(29, 35, 48)

    [void]$inner.Controls.Add($cap, 0, 0)
    [void]$inner.Controls.Add($val, 0, 1)
    [void]$panel.Controls.Add($inner)
    $script:UI.Cards[$Name] = $val
    return $panel
}

function New-Page {
    param([object[]]$Blocks)
    $tlp = New-Object System.Windows.Forms.TableLayoutPanel
    $tlp.Dock = 'Fill'
    $tlp.ColumnCount = 1
    $tlp.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 8)
    $tlp.RowCount = ($Blocks.Count * 2)

    foreach ($b in $Blocks) {
        $r1 = New-Object System.Windows.Forms.RowStyle
        $r1.SizeType = [System.Windows.Forms.SizeType]::AutoSize
        [void]$tlp.RowStyles.Add($r1)
        $r2 = New-Object System.Windows.Forms.RowStyle
        if ($b.Weight -gt 0) {
            $r2.SizeType = [System.Windows.Forms.SizeType]::Percent
            $r2.Height = [single]$b.Weight
        } else {
            $r2.SizeType = [System.Windows.Forms.SizeType]::AutoSize
        }
        [void]$tlp.RowStyles.Add($r2)
    }

    $i = 0
    foreach ($b in $Blocks) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = [string]$b.Caption
        $lbl.AutoSize = $true
        $lbl.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
        $lbl.ForeColor = [System.Drawing.Color]::FromArgb(52, 64, 84)
        $lbl.Margin = New-Object System.Windows.Forms.Padding(2, 6, 2, 4)
        [void]$tlp.Controls.Add($lbl, 0, $i)
        $i++
        if ($b.Control) {
            $b.Control.Dock = 'Fill'
            [void]$tlp.Controls.Add($b.Control, 0, $i)
        }
        $i++
    }
    return $tlp
}

function Update-Overview {
    $sys = $script:Data.System
    if ($sys) {
        if ($script:UI.Cards.ContainsKey('Uptime')) {
            $script:UI.Cards['Uptime'].Text = (Fmt-UptimeShort $sys.UpTime)
        }
        if ($script:UI.Cards.ContainsKey('Machine')) {
            $script:UI.Cards['Machine'].Text = [string]$sys.ComputerName
        }
    }

    $sto = $script:Data.Storage
    if ($sto -and $script:UI.Cards.ContainsKey('Storage')) {
        $worst = 'OK'
        foreach ($dk in $sto.Disks) {
            if ($dk.Health -and $dk.Health -ne 'Healthy' -and $dk.Health -ne 'Unknown') { $worst = Get-HealthName $dk.Health }
            if ($null -ne $dk.Wear -and $dk.Wear -ge 80) { $worst = 'Wear ' + [string]$dk.Wear + '%' }
        }
        $script:UI.Cards['Storage'].Text = $worst
    }

    $hw = $script:Data.Hardware
    if ($hw -and $script:UI.Cards.ContainsKey('Devices')) {
        $n = 0
        if ($hw.ProblemDevices) { $n = @($hw.ProblemDevices).Count }
        if ($n -eq 0) { $script:UI.Cards['Devices'].Text = 'OK' } else { $script:UI.Cards['Devices'].Text = [string]$n + ' problem' }
    }

    $coo = $script:Data.Cooling
    if ($script:UI.Cards.ContainsKey('Temp')) {
        if ($coo -and $coo.Available) {
            $max = 0
            foreach ($s in $coo.Sensors) {
                if ($s.Type -eq 'Temperature' -and $null -ne $s.Value -and [double]$s.Value -gt $max) { $max = [double]$s.Value }
            }
            if ($max -gt 0) { $script:UI.Cards['Temp'].Text = (Ltr ([string][math]::Round($max, 0) + '°C')) } else { $script:UI.Cards['Temp'].Text = 'No sensor' }
        } else {
            $script:UI.Cards['Temp'].Text = 'Unavailable'
        }
    }

    $net = $script:Data.Network
    if ($net -and $script:UI.Cards.ContainsKey('Link')) {
        $up = 0
        foreach ($a in $net.Adapters) { if ($a.Status -eq 'Up') { $up++ } }
        $script:UI.Cards['Link'].Text = [string]$up + ' active'
    }

    # Findings
    $rows = @()
    foreach ($f in @(Get-SortedFindings)) {
        $rows += , @($f.Area, $f.Text, $f.Level)
    }
    Set-GridRows -Grid $script:UI.FindingsGrid -Rows $rows
    $idx = 0
    foreach ($f in @(Get-SortedFindings)) {
        $color = [System.Drawing.Color]::White
        if ($f.Level -eq 'red') { $color = [System.Drawing.Color]::FromArgb(254, 228, 226) }
        elseif ($f.Level -eq 'amber') { $color = [System.Drawing.Color]::FromArgb(254, 240, 199) }
        elseif ($f.Level -eq 'green') { $color = [System.Drawing.Color]::FromArgb(209, 250, 223) }
        if ($idx -lt $script:UI.FindingsGrid.Rows.Count) {
            $script:UI.FindingsGrid.Rows[$idx].DefaultCellStyle.BackColor = $color
        }
        $idx++
    }
}

function Update-Storage {
    $sto = $script:Data.Storage
    if (-not $sto) { return }
    $rows = @()
    foreach ($v in $sto.Volumes) {
        if (-not $v.HasLetter) { continue }
        $free = (Fmt-Bytes $v.Free)
        $rows += , @($v.Letter, $v.Label, $v.Fs, (Fmt-Bytes $v.Size), $free, ([string]$v.UsedPct + '%'), (Get-HealthName $v.Health))
    }
    Set-GridRows -Grid $script:UI.VolGrid -Rows $rows

    $rows = @()
    foreach ($dk in $sto.Disks) {
        $wear = '-'
        if ($null -ne $dk.Wear) { $wear = [string]$dk.Wear + '%' }
        $temp = '-'
        if ($null -ne $dk.Temp) { $temp = (Ltr ([string]$dk.Temp + '°C')) }
        $hours = '-'
        if ($null -ne $dk.Hours) { $hours = (Fmt-Num $dk.Hours 0) }
        $rows += , @($dk.Name, $dk.Media, $dk.Bus, (Fmt-Bytes $dk.Size), (Get-HealthName $dk.Health), $wear, $temp, $hours)
    }
    Set-GridRows -Grid $script:UI.DiskGrid -Rows $rows
}

function Update-Hardware {
    $hw = $script:Data.Hardware
    if (-not $hw) { return }
    $rows = @()
    if ($hw.Cpu) {
        $rows += , @('CPU', $hw.Cpu.Name)
        $rows += , @('Cores / threads', ([string]$hw.Cpu.Cores + ' / ' + [string]$hw.Cpu.Threads))
        $rows += , @('Max speed', (Ltr ([string]$hw.Cpu.MaxClockMHz + ' MHz')))
    }
    if ($hw.Board) { $rows += , @('Motherboard', ($hw.Board.Manufacturer + ' ' + $hw.Board.Product)) }
    if ($hw.Bios) {
        $rows += , @('BIOS', ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version))
        $rows += , @('BIOS date', (Fmt-Date $hw.Bios.ReleaseDate))
    }
    if ($hw.RamSlotsTotal) {
        $rows += , @('Memory slots', ([string]$hw.RamSlotsUsed + ' used of ' + [string]$hw.RamSlotsTotal))
    }
    if ($hw.Battery) {
        $wear = 'Unavailable'
        if ($null -ne $hw.Battery.WearPct) { $wear = [string]$hw.Battery.WearPct + '%' }
        $rows += , @('Battery', ('Charge ' + [string]$hw.Battery.ChargePct + '% | wear ' + $wear))
        if ($hw.Battery.Cycles) { $rows += , @('Charge cycles', [string]$hw.Battery.Cycles) }
    }
    Set-GridRows -Grid $script:UI.KvGrid -Rows $rows

    $rows = @()
    foreach ($m in $hw.RamModules) {
        $rows += , @($m.Slot, (Ltr ([string]$m.SizeGB + ' GB')), $m.Type, (Ltr ([string]$m.SpeedMHz + ' MHz')), $m.Manufacturer, $m.PartNumber)
    }
    Set-GridRows -Grid $script:UI.RamGrid -Rows $rows

    $rows = @()
    foreach ($g in $hw.Gpus) {
        $rows += , @($g.Name, $g.DriverVersion, (Fmt-Date $g.DriverDate), (Fmt-Bytes $g.AdapterRam), (Ltr $g.Resolution))
    }
    Set-GridRows -Grid $script:UI.GpuGrid -Rows $rows

    $rows = @()
    foreach ($pd in $hw.ProblemDevices) {
        $rows += , @($pd.Name, $pd.Class, $pd.Meaning, ('Code ' + [string]$pd.Code))
    }
    Set-GridRows -Grid $script:UI.DevGrid -Rows $rows
    $idx = 0
    foreach ($pd in $hw.ProblemDevices) {
        $color = [System.Drawing.Color]::FromArgb(254, 240, 199)
        if ($pd.Code -eq 28 -or $pd.Code -eq 43 -or $pd.Code -eq 10) { $color = [System.Drawing.Color]::FromArgb(254, 228, 226) }
        if ($idx -lt $script:UI.DevGrid.Rows.Count) { $script:UI.DevGrid.Rows[$idx].DefaultCellStyle.BackColor = $color }
        $idx++
    }
}

function Update-Cooling {
    $coo = $script:Data.Cooling
    if (-not $coo) { return }
    if ($coo.Available) {
        $rows = @()
        foreach ($s in $coo.Sensors) {
            $typeName = $s.Type
            if ($typeName -eq 'Temperature') { $typeName = 'Temperature' }
            elseif ($typeName -eq 'Fan') { $typeName = 'Fan' }
            elseif ($typeName -eq 'Power') { $typeName = 'Power supply' }
            elseif ($typeName -eq 'Load') { $typeName = 'Load' }
            $unit = ''
            if ($s.Type -eq 'Temperature') { $unit = '°C' }
            elseif ($s.Type -eq 'Fan') { $unit = 'RPM' }
            elseif ($s.Type -eq 'Power') { $unit = 'W' }
            elseif ($s.Type -eq 'Load') { $unit = '%' }
            $rows += , @($typeName, $s.Name, (Fmt-SensorValue $s.Value $unit))
        }
        Set-GridRows -Grid $script:UI.SensorGrid -Rows $rows
        $script:UI.CoolingNote.Text = 'Source: ' + $coo.Source
        $script:UI.CoolingNote.Visible = $true
    } else {
        Set-GridRows -Grid $script:UI.SensorGrid -Rows @()
        $script:UI.CoolingNote.Text = 'Fans and temperatures are unavailable. Details and the official download link are on the Cooling tab.'
        $script:UI.CoolingNote.Visible = $true
    }
}

function Update-Network {
    $net = $script:Data.Network
    if (-not $net) { return }
    $rows = @()
    foreach ($c in $net.Checks) {
        $res = 'Failed'
        if ($c.Ok) { $res = 'OK' }
        $rows += , @($c.Name, $c.Target, $res, $c.Detail)
    }
    Set-GridRows -Grid $script:UI.CheckGrid -Rows $rows
    $idx = 0
    foreach ($c in $net.Checks) {
        $color = [System.Drawing.Color]::FromArgb(254, 228, 226)
        if ($c.Ok) { $color = [System.Drawing.Color]::FromArgb(209, 250, 223) }
        if ($idx -lt $script:UI.CheckGrid.Rows.Count) { $script:UI.CheckGrid.Rows[$idx].DefaultCellStyle.BackColor = $color }
        $idx++
    }

    $rows = @()
    foreach ($a in $net.Adapters) {
        $rows += , @($a.Name, $a.Description, $a.Status, (Ltr $a.LinkSpeed), $a.Mac)
    }
    Set-GridRows -Grid $script:UI.AdapterGrid -Rows $rows

    $rows = @()
    foreach ($ic in $net.IpConfigs) {
        $rows += , @($ic.Alias, $ic.IPv4, $ic.Gateway, $ic.Dns)
    }
    Set-GridRows -Grid $script:UI.IpGrid -Rows $rows

    $txt = 'Wi-Fi: not connected'
    if ($net.Wifi) {
        $txt = ('Wi-Fi: {0} | signal {1}% | {2} | {3}' -f $net.Wifi.Ssid, $net.Wifi.Signal, $net.Wifi.Radio, $net.Wifi.Auth)
    }
    $txt = $txt + ('   |   traffic since boot: download {0}, upload {1}' -f (Fmt-Bytes $net.TotalRx), (Fmt-Bytes $net.TotalTx))
    $script:UI.NetNote.Text = $txt
}

function Update-Apps {
    $app = $script:Data.Apps
    if (-not $app) { return }
    $rows = @()
    foreach ($r in $app.Cpu) {
        $rows += , @($r.Name, [string]$r.Pid, ((Fmt-Num $r.Cpu 1) + '%'), (Ltr ((Fmt-Num $r.MemMB 0) + ' MB')), (Ltr ((Fmt-Num $r.DiskMBs 2) + ' MB/s')))
    }
    Set-GridRows -Grid $script:UI.AppGrid -Rows $rows

    $rows = @()
    foreach ($r in $app.Net) {
        $rows += , @($r.Name, [string]$r.Pid, [string]$r.Total, [string]$r.Established, $r.Remote)
    }
    Set-GridRows -Grid $script:UI.ConnGrid -Rows $rows

    $script:UI.AppNote.Text = ('TCP connections: {0} | active: {1} | listening: {2}   (connection counts per process, not traffic volume)' -f $app.TotalTcp, $app.Established, $app.Listening)
}

function Update-AllViews {
    Update-Overview
    Update-Storage
    Update-Hardware
    Update-Cooling
    Update-Network
    Update-Apps
}

function Update-LiveTick {
    if ($script:UI.Busy) { return }
    if (-not $script:UI.LiveEnabled) { return }
    try {
        $snap = Get-LiveSnapshot
        if ($snap.CpuPct -ne $null -and $script:UI.Cards.ContainsKey('Cpu')) {
            $script:UI.Cards['Cpu'].Text = [string]$snap.CpuPct + '%'
        }
        if ($snap.RamPct -ne $null -and $script:UI.Cards.ContainsKey('Ram')) {
            $script:UI.Cards['Ram'].Text = [string]$snap.RamPct + '%'
        }
        if ($snap.DiskPct -ne $null -and $script:UI.Cards.ContainsKey('Disk')) {
            $text = [string]$snap.DiskPct + '%'
            if ($snap.DiskRead -ne $null) {
                $text = $text + '  ' + (Ltr ('(' + (Fmt-Num $snap.DiskRead 1) + ' / ' + (Fmt-Num $snap.DiskWrite 1) + ' MB/s)'))
            }
            $script:UI.Cards['Disk'].Text = $text
        }
        if ($snap.NetRx -ne $null -and $script:UI.Cards.ContainsKey('Net')) {
            $script:UI.Cards['Net'].Text = (Ltr ('{0} / {1} KB/s' -f $snap.NetRx, $snap.NetTx))
        }
        $script:UI.TickCount = $script:UI.TickCount + 1
        if (($script:UI.TickCount % 2) -eq 0 -and $script:UI.Tabs.SelectedTab -eq $script:UI.TabApps) {
            $script:Data.Apps = Collect-Apps
            Update-Apps
        }
        $script:UI.Status.Text = ('Last update: ' + (Get-Date -Format 'HH:mm:ss') + '  |  ' + $script:ReadOnlyNote)
    } catch {
        Write-Log ('live tick: ' + $_.Exception.Message)
    }
}

function Show-MainWindow {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $script:UI = @{}
    $script:UI.Cards = @{}
    $script:UI.TickCount = 0
    $script:UI.LiveEnabled = $true
    $script:UI.Busy = $false

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Windows 11 Toolbox  |  read-only'
    $form.Width = 1200
    $form.Height = 780
    $form.MinimumSize = New-Object System.Drawing.Size(1000, 640)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.RightToLeft = [System.Windows.Forms.RightToLeft]::Yes
    $form.RightToLeftLayout = $true
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $form.BackColor = [System.Drawing.Color]::FromArgb(244, 245, 247)
    $form.ShowIcon = $false

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'
    $root.ColumnCount = 1
    $root.RowCount = 3
    $rsTop = New-Object System.Windows.Forms.RowStyle
    $rsTop.SizeType = [System.Windows.Forms.SizeType]::Absolute
    $rsTop.Height = 60
    [void]$root.RowStyles.Add($rsTop)
    $rsMid = New-Object System.Windows.Forms.RowStyle
    $rsMid.SizeType = [System.Windows.Forms.SizeType]::Percent
    $rsMid.Height = 100
    [void]$root.RowStyles.Add($rsMid)
    $rsBot = New-Object System.Windows.Forms.RowStyle
    $rsBot.SizeType = [System.Windows.Forms.SizeType]::Absolute
    $rsBot.Height = 26
    [void]$root.RowStyles.Add($rsBot)

    # Top bar
    $top = New-Object System.Windows.Forms.TableLayoutPanel
    $top.Dock = 'Fill'
    $top.ColumnCount = 2
    $top.RowCount = 1
    $tc1 = New-Object System.Windows.Forms.ColumnStyle
    $tc1.SizeType = [System.Windows.Forms.SizeType]::Percent
    $tc1.Width = 100
    [void]$top.ColumnStyles.Add($tc1)
    $tc2 = New-Object System.Windows.Forms.ColumnStyle
    $tc2.SizeType = [System.Windows.Forms.SizeType]::AutoSize
    [void]$top.ColumnStyles.Add($tc2)

    $titleBox = New-Object System.Windows.Forms.TableLayoutPanel
    $titleBox.Dock = 'Fill'
    $titleBox.ColumnCount = 1
    $titleBox.RowCount = 2
    $tr1 = New-Object System.Windows.Forms.RowStyle
    $tr1.SizeType = [System.Windows.Forms.SizeType]::AutoSize
    [void]$titleBox.RowStyles.Add($tr1)
    $tr2 = New-Object System.Windows.Forms.RowStyle
    $tr2.SizeType = [System.Windows.Forms.SizeType]::Percent
    $tr2.Height = 100
    [void]$titleBox.RowStyles.Add($tr2)

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text = 'Windows 11 Toolbox'
    $lblTitle.AutoSize = $true
    $lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(18, 50, 79)
    $lblTitle.Margin = New-Object System.Windows.Forms.Padding(12, 8, 4, 0)

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text = $script:ReadOnlyNote
    $lblSub.AutoSize = $true
    $lblSub.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $lblSub.Margin = New-Object System.Windows.Forms.Padding(14, 0, 4, 6)

    [void]$titleBox.Controls.Add($lblTitle, 0, 0)
    [void]$titleBox.Controls.Add($lblSub, 0, 1)

    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel
    $buttons.Dock = 'Fill'
    $buttons.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
    $buttons.WrapContents = $false
    $buttons.Padding = New-Object System.Windows.Forms.Padding(4, 12, 8, 4)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = 'Refresh data'
    $btnRefresh.AutoSize = $true
    $btnRefresh.Height = 30
    $btnRefresh.Margin = New-Object System.Windows.Forms.Padding(4)
    $btnRefresh.FlatStyle = [System.Windows.Forms.FlatStyle]::System

    $btnReport = New-Object System.Windows.Forms.Button
    $btnReport.Text = 'Create HTML report'
    $btnReport.AutoSize = $true
    $btnReport.Height = 30
    $btnReport.Margin = New-Object System.Windows.Forms.Padding(4)
    $btnReport.FlatStyle = [System.Windows.Forms.FlatStyle]::System

    $chkLive = New-Object System.Windows.Forms.CheckBox
    $chkLive.Text = 'Live refresh'
    $chkLive.Checked = $true
    $chkLive.AutoSize = $true
    $chkLive.Margin = New-Object System.Windows.Forms.Padding(8, 9, 4, 4)

    [void]$buttons.Controls.Add($btnReport)
    [void]$buttons.Controls.Add($btnRefresh)
    [void]$buttons.Controls.Add($chkLive)

    [void]$top.Controls.Add($titleBox, 0, 0)
    [void]$top.Controls.Add($buttons, 1, 0)

    # Tabs
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $tabs.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $tabs.RightToLeftLayout = $true

    # --- Overview
    $tabOverview = New-Object System.Windows.Forms.TabPage
    $tabOverview.Text = 'Overview'

    $cards = New-Object System.Windows.Forms.TableLayoutPanel
    $cards.ColumnCount = 4
    $cards.RowCount = 2
    $cards.Height = 180
    $cards.Dock = 'Fill'
    for ($i = 0; $i -lt 4; $i++) {
        $ccs = New-Object System.Windows.Forms.ColumnStyle
        $ccs.SizeType = [System.Windows.Forms.SizeType]::Percent
        $ccs.Width = 25
        [void]$cards.ColumnStyles.Add($ccs)
    }
    for ($i = 0; $i -lt 2; $i++) {
        $crs = New-Object System.Windows.Forms.RowStyle
        $crs.SizeType = [System.Windows.Forms.SizeType]::Percent
        $crs.Height = 50
        [void]$cards.RowStyles.Add($crs)
    }

    [void]$cards.Controls.Add((New-Card 'Cpu' 'CPU load'), 0, 0)
    [void]$cards.Controls.Add((New-Card 'Ram' 'Memory used'), 1, 0)
    [void]$cards.Controls.Add((New-Card 'Disk' 'Disk activity'), 2, 0)
    [void]$cards.Controls.Add((New-Card 'Net' 'Network (download / upload)'), 3, 0)
    [void]$cards.Controls.Add((New-Card 'Uptime' 'Uptime'), 0, 1)
    [void]$cards.Controls.Add((New-Card 'Storage' 'Storage health'), 1, 1)
    [void]$cards.Controls.Add((New-Card 'Temp' 'Max temperature'), 2, 1)
    [void]$cards.Controls.Add((New-Card 'Devices' 'Devices with a problem'), 3, 1)

    $findingsGrid = New-Grid -Columns @('Area', 'Finding', 'Hardware') -Weights @(18, 70, 12)
    $script:UI.FindingsGrid = $findingsGrid

    $tabOverview.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'Live metrics'; Control = $cards; Weight = 0 },
        @{ Caption = 'Findings - most severe first'; Control = $findingsGrid; Weight = 100 }
    )))

    # --- Storage
    $tabStorage = New-Object System.Windows.Forms.TabPage
    $tabStorage.Text = 'Storage'
    $volGrid = New-Grid -Columns @('Drive', 'Label', 'File system', 'Size', 'Free', 'Used', 'Health') -Weights @(10, 18, 14, 14, 14, 12, 18)
    $diskGrid = New-Grid -Columns @('Disk', 'Type', 'Bus', 'Size', 'Health', 'Wear', 'Temperature', 'Power-on hours') -Weights @(30, 10, 10, 12, 12, 8, 10, 8)
    $script:UI.VolGrid = $volGrid
    $script:UI.DiskGrid = $diskGrid
    $tabStorage.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'Volumes'; Control = $volGrid; Weight = 45 },
        @{ Caption = 'Physical disks: health, wear, temperature'; Control = $diskGrid; Weight = 55 }
    )))

    # --- Hardware
    $tabHardware = New-Object System.Windows.Forms.TabPage
    $tabHardware.Text = 'Hardware'
    $kvGrid = New-Grid -Columns @('Field', 'Value') -Weights @(25, 75)
    $ramGrid = New-Grid -Columns @('Slot', 'Size', 'Type', 'Speed', 'Vendor', 'Part number') -Weights @(12, 10, 12, 14, 24, 28)
    $gpuGrid = New-Grid -Columns @('Graphics card', 'Driver version', 'Date', 'Memory', 'Resolution') -Weights @(34, 18, 16, 14, 18)
    $devGrid = New-Grid -Columns @('Device', 'Class', 'Meaning', 'Code') -Weights @(40, 16, 30, 14)
    $script:UI.KvGrid = $kvGrid
    $script:UI.RamGrid = $ramGrid
    $script:UI.GpuGrid = $gpuGrid
    $script:UI.DevGrid = $devGrid
    $tabHardware.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'CPU, motherboard, BIOS, battery'; Control = $kvGrid; Weight = 30 },
        @{ Caption = 'Memory modules'; Control = $ramGrid; Weight = 22 },
        @{ Caption = 'Graphics cards'; Control = $gpuGrid; Weight = 22 },
        @{ Caption = 'Devices with an error code (missing driver or fault)'; Control = $devGrid; Weight = 26 }
    )))

    # --- Cooling
    $tabCooling = New-Object System.Windows.Forms.TabPage
    $tabCooling.Text = 'Cooling'
    $sensorGrid = New-Grid -Columns @('Type', 'Sensor', 'Value') -Weights @(15, 65, 20)
    $script:UI.SensorGrid = $sensorGrid

    $coolingNote = New-Object System.Windows.Forms.Label
    $coolingNote.AutoSize = $true
    $coolingNote.Text = ''
    $coolingNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $coolingNote.MaximumSize = New-Object System.Drawing.Size(900, 0)
    $script:UI.CoolingNote = $coolingNote

    $btnLhm = New-Object System.Windows.Forms.Button
    $btnLhm.Text = 'Open the official LibreHardwareMonitor download page'
    $btnLhm.AutoSize = $true
    $btnLhm.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $btnLhm.Add_Click({
        try { Start-Process 'https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases' } catch { }
    })

    $coolingInfo = New-Object System.Windows.Forms.TableLayoutPanel
    $coolingInfo.ColumnCount = 1
    $coolingInfo.RowCount = 3
    for ($i = 0; $i -lt 3; $i++) {
        $crs2 = New-Object System.Windows.Forms.RowStyle
        $crs2.SizeType = [System.Windows.Forms.SizeType]::AutoSize
        [void]$coolingInfo.RowStyles.Add($crs2)
    }
    [void]$coolingInfo.Controls.Add($coolingNote, 0, 0)
    [void]$coolingInfo.Controls.Add($btnLhm, 0, 1)

    $tabCooling.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'Sensors'; Control = $sensorGrid; Weight = 100 },
        @{ Caption = 'If there is no fan data'; Control = $coolingInfo; Weight = 0 }
    )))

    # --- Network
    $tabNetwork = New-Object System.Windows.Forms.TabPage
    $tabNetwork.Text = 'Network'
    $checkGrid = New-Grid -Columns @('Check', 'Target', 'Result', 'Details') -Weights @(26, 34, 14, 26)
    $adapterGrid = New-Grid -Columns @('Adapter', 'Description', 'Status', 'Speed', 'MAC') -Weights @(18, 34, 12, 14, 22)
    $ipGrid = New-Grid -Columns @('Adapter', 'IP address', 'Gateway', 'DNS servers') -Weights @(22, 26, 22, 30)
    $script:UI.CheckGrid = $checkGrid
    $script:UI.AdapterGrid = $adapterGrid
    $script:UI.IpGrid = $ipGrid

    $netNote = New-Object System.Windows.Forms.Label
    $netNote.AutoSize = $true
    $netNote.Text = ''
    $netNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $script:UI.NetNote = $netNote

    $tabNetwork.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'Troubleshooting: router, DNS, internet'; Control = $checkGrid; Weight = 28 },
        @{ Caption = 'Adapters'; Control = $adapterGrid; Weight = 32 },
        @{ Caption = 'Addresses, gateway and DNS'; Control = $ipGrid; Weight = 30 },
        @{ Caption = 'Summary'; Control = $netNote; Weight = 0 }
    )))

    # --- Apps
    $tabApps = New-Object System.Windows.Forms.TabPage
    $tabApps.Text = 'Apps'
    $appGrid = New-Grid -Columns @('Process', 'PID', 'CPU', 'Memory', 'Disk') -Weights @(40, 10, 14, 16, 20)
    $connGrid = New-Grid -Columns @('Process', 'PID', 'Connections', 'Active', 'Remote addresses') -Weights @(22, 8, 12, 10, 48)
    $script:UI.AppGrid = $appGrid
    $script:UI.ConnGrid = $connGrid

    $appNote = New-Object System.Windows.Forms.Label
    $appNote.AutoSize = $true
    $appNote.Text = ''
    $appNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $script:UI.AppNote = $appNote

    $tabApps.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'CPU, memory and disk use per process'; Control = $appGrid; Weight = 50 },
        @{ Caption = 'Network connections by process'; Control = $connGrid; Weight = 42 },
        @{ Caption = 'Summary'; Control = $appNote; Weight = 0 }
    )))

    [void]$tabs.TabPages.Add($tabOverview)
    [void]$tabs.TabPages.Add($tabStorage)
    [void]$tabs.TabPages.Add($tabHardware)
    [void]$tabs.TabPages.Add($tabCooling)
    [void]$tabs.TabPages.Add($tabNetwork)
    [void]$tabs.TabPages.Add($tabApps)

    $status = New-Object System.Windows.Forms.Label
    $status.Text = 'Ready'
    $status.Dock = 'Fill'
    $status.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $status.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $status.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $status.Padding = New-Object System.Windows.Forms.Padding(8, 0, 8, 0)

    [void]$root.Controls.Add($top, 0, 0)
    [void]$root.Controls.Add($tabs, 0, 1)
    [void]$root.Controls.Add($status, 0, 2)
    [void]$form.Controls.Add($root)

    $script:UI.Form      = $form
    $script:UI.Tabs      = $tabs
    $script:UI.TabApps   = $tabApps
    $script:UI.Status    = $status
    $script:UI.ChkLive   = $chkLive

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.Add_Tick({ Update-LiveTick })
    $script:UI.Timer = $timer

    $chkLive.Add_CheckedChanged({
        $script:UI.LiveEnabled = $script:UI.ChkLive.Checked
        if ($script:UI.LiveEnabled) { $script:UI.Timer.Start() } else { $script:UI.Timer.Stop() }
    })

    $btnRefresh.Add_Click({
        if ($script:UI.Busy) { return }
        $script:UI.Busy = $true
        $script:UI.Status.Text = 'Rescanning...'
        $script:UI.Form.Refresh()
        try {
            Collect-All
            Update-AllViews
            $script:UI.Status.Text = ('Last update: ' + (Get-Date -Format 'HH:mm:ss'))
        } catch {
            Write-Log ('refresh: ' + $_.Exception.Message)
            $script:UI.Status.Text = 'Refresh failed, details in the log file'
        } finally {
            $script:UI.Busy = $false
        }
    })

    $btnReport.Add_Click({
        try {
            $script:UI.Status.Text = 'Building report...'
            $script:UI.Form.Refresh()
            $path = Save-Report
            $script:UI.Status.Text = ('Report saved: ' + $path)
            Start-Process -FilePath $path
        } catch {
            Write-Log ('report: ' + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show('Report creation failed. Details in toolbox.log', 'Error', 'OK', 'Warning') | Out-Null
        }
    })

    $tabs.Add_SelectedIndexChanged({
        try {
            if ($script:UI.Tabs.SelectedTab -eq $script:UI.TabApps) { Update-Apps }
        } catch { }
    })

    $form.Add_Shown({
        $script:UI.Status.Text = 'Scanning the machine for the first time, this takes a few seconds...'
        $script:UI.Form.Refresh()
        $script:UI.Busy = $true
        try {
            Collect-All
            Update-AllViews
        } catch {
            Write-Log ('initial scan: ' + $_.Exception.Message)
        } finally {
            $script:UI.Busy = $false
        }
        $script:UI.Status.Text = ('Last update: ' + (Get-Date -Format 'HH:mm:ss') + '  |  ' + $script:ReadOnlyNote)
        $script:UI.Timer.Start()
    })

    $form.Add_FormClosing({
        try { $script:UI.Timer.Stop() } catch { }
    })

    [void]$form.ShowDialog()
}

# ============================================================
#  Entry point
# ============================================================
if ($env:WIN11TOOLBOX_MODE -eq 'lib') { return }

if ($Cli -or $env:WIN11TOOLBOX_MODE -eq 'cli') {
    Invoke-CliMode
    return
}

try {
    Show-MainWindow
} catch {
    Write-Log ('gui failed: ' + $_.Exception.Message)
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $msg = 'The graphical interface could not be opened.' + [Environment]::NewLine + [Environment]::NewLine +
               $_.Exception.Message + [Environment]::NewLine + [Environment]::NewLine +
               'You can produce an HTML report without the UI: Start-CLI.bat' + [Environment]::NewLine +
               ('Log file: ' + $script:LogPath)
        [System.Windows.Forms.MessageBox]::Show($msg, 'Windows 11 Toolbox', 'OK', 'Error') | Out-Null
    } catch { }
    Invoke-CliMode
}
