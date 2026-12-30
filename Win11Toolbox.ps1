#requires -Version 5.1
<#
    Win11Toolbox 1.0  -  ערכת בדיקה לקריאה בלבד ל-Windows 11

    מה זה עושה: קורא מידע מהמערכת ומציג אותו בממשק עם לשוניות וערכים חיים,
                ובנוסף יודע להפיק דוח HTML בעברית.
    מה זה לא עושה: לא משנה הגדרות, לא מוחק, לא מתקין, לא מוריד, לא שולח מידע לשום מקום.

    הרצה:
        Start.bat                                  ממשק גרפי
        powershell -File Win11Toolbox.ps1 -Cli     איסוף מלא + דוח HTML (ללא ממשק)

    הערה: החלקים שקוראים WMI/CIM עטופים ב-try/catch. אם משהו לא זמין (למשל הרשאת מנהל,
          או חומרה שלא חושפת חיישן), הכלי ממשיך ומסמן "לא זמין" במקום ליפול.
#>

[CmdletBinding()]
param(
    [switch]$Cli,
    [string]$OutDir,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:AppTitle     = 'ערכת כלים ל-Windows 11'
$script:Version      = '2.0'
$script:ReadOnlyNote = 'קריאה בלבד: הכלי לא משנה הגדרות, לא מוחק קבצים ולא מתקין דבר.'
$script:Data         = @{}
$script:Findings     = New-Object System.Collections.ArrayList
$script:Errors       = New-Object System.Collections.ArrayList
$script:Collected    = @{}
$script:LogPath      = $null
$script:UI           = @{}

# כשמריצים מתוך ה-EXE, נתיב הדוחות מגיע ממשתנה סביבה
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:WIN11TOOLBOX_OUTDIR)) { $OutDir = $env:WIN11TOOLBOX_OUTDIR }
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { $OutDir = (Get-Location).Path } else { $OutDir = $PSScriptRoot }
    $OutDir = Join-Path -Path $OutDir -ChildPath 'Reports'
}
$script:OutDir = $OutDir

# ============================================================
#  עזרים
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

# תו LRM (U+200E) לפני ערך מספרי עם יחידה באנגלית, כדי שיוצג נכון בסביבה RTL
function Ltr {
    param($Text)
    if ($null -eq $Text) { return '' }
    return ([string][char]0x200E + [string]$Text)
}

function Get-HealthName {
    param($Value)
    $v = [string]$Value
    if ([string]::IsNullOrWhiteSpace($v)) { return 'לא ידוע' }
    switch ($v) {
        'Healthy'   { return 'תקין' }
        'Warning'   { return 'אזהרה' }
        'Unhealthy' { return 'תקול' }
        'Unknown'   { return 'לא ידוע' }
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
        if ($t.TotalDays -ge 1) { return ('{0} ימים {1} שעות' -f $t.Days, $t.Hours) }
        return ('{0} שעות {1} דקות' -f $t.Hours, $t.Minutes)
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
    # פורמט WMI/CIM: yyyyMMddHHmmss.ffffff+zzz
    if ($txt -match '^(\d{4})(\d{2})(\d{2})') { return ($Matches[3] + '/' + $Matches[2] + '/' + $Matches[1]) }
    try { return ([datetime]$Value).ToString('dd/MM/yyyy') } catch { return '-' }
}

function Fmt-Uptime {
    param($Span)
    if ($null -eq $Span) { return '-' }
    try {
        $t = [TimeSpan]$Span
        return ('{0} ימים, {1} שעות, {2} דקות' -f $t.Days, $t.Hours, $t.Minutes)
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
#  הרחבה עתידית: פעולות (לא בשימוש בגרסה 1)
#  גרסה 1 היא קריאה בלבד. כל פעולה שתתווסף בהמשך (סיום תהליך,
#  ניקוי קבצים, ניטרול פריט אתחול) צריכה לעבור דרך הפונקציה הזו:
#  היא מבקשת אישור מפורש מהמשתמש ומחזירה $true רק אם הוא אישר.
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
        ($Message + "`r`n`r`nהפעולה תשנה משהו במחשב. להמשיך?"),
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
#  איסוף: מערכת
# ============================================================

# מטמון קצר-טווח לסריקה אחת: מונע שאילתות WMI כפולות על אותם אובייקטים
# (Win32_ComputerSystem נקרא בשלושה מקומות, Win32_OperatingSystem בשניים).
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
            Add-Finding 'red' 'מערכת' ('זיכרון ה-RAM כמעט מלא: {0}% בשימוש' -f $s.RamUsedPct)
        } elseif ($s.RamUsedPct -ge 80) {
            Add-Finding 'amber' 'מערכת' ('זיכרון ה-RAM בשימוש גבוה: {0}%' -f $s.RamUsedPct)
        }
    }

    if ($s.UpTime -and $s.UpTime.TotalDays -ge 30) {
        Add-Finding 'info' 'מערכת' ('המחשב דלוק ברצף {0} ימים, כדאי אתחול' -f $s.UpTime.Days)
    }

    if (-not $s.IsAdmin) {
        Add-Finding 'info' 'הרשאות' 'הכלי רץ ללא הרשאת מנהל: חלק מנתוני החומרה, ה-SMART והמאווררים לא יהיו זמינים'
    }

    return $s
}

# ============================================================
#  איסוף: אחסון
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

    # ממצאים
    foreach ($v in $r.Volumes) {
        if ($v.Size -le 0) { continue }
        # מחיצות מערכת ללא אות כונן (EFI/שחזור) אינן מעניינות את המשתמש ואינן ממצא
        if (-not $v.HasLetter) { continue }
        if ($v.UsedPct -ge 92) {
            Add-Finding 'red' 'אחסון' ('כונן {0} כמעט מלא: {1}% בשימוש, פנוי {2}' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        } elseif ($v.UsedPct -ge 85) {
            Add-Finding 'amber' 'אחסון' ('כונן {0} מתמלא: {1}% בשימוש, פנוי {2}' -f $v.Letter, $v.UsedPct, (Fmt-Bytes $v.Free))
        }
        if ($v.Health -and $v.Health -ne 'Healthy' -and $v.Health -ne 'Unknown') {
            Add-Finding 'red' 'אחסון' ('כונן {0} מדווח על מצב {1}' -f $v.Letter, $v.Health)
        }
    }

    foreach ($d in $r.Disks) {
        if ($d.Health -and $d.Health -ne 'Healthy' -and $d.Health -ne 'Unknown') {
            Add-Finding 'red' 'אחסון' ('דיסק {0} מדווח על מצב {1} ({2})' -f $d.Name, $d.Health, $d.OpStatus)
        }
        if ($null -ne $d.Wear) {
            if ($d.Wear -ge 80) {
                Add-Finding 'red' 'אחסון' ('דיסק {0}: שחיקה {1}% - הגיע לזמן החלפה' -f $d.Name, $d.Wear)
            } elseif ($d.Wear -ge 60) {
                Add-Finding 'amber' 'אחסון' ('דיסק {0}: שחיקה {1}% - כדאי לתכנן החלפה' -f $d.Name, $d.Wear)
            }
        }
        if ($null -ne $d.Temp -and $d.Temp -ge 70) {
            Add-Finding 'amber' 'אחסון' ('דיסק {0} חם: {1}°C' -f $d.Name, $d.Temp)
        }
        if ($null -ne $d.ReadErr -and $d.ReadErr -gt 0) {
            Add-Finding 'amber' 'אחסון' ('דיסק {0}: {1} שגיאות קריאה' -f $d.Name, $d.ReadErr)
        }
    }

    foreach ($sm in $r.Smart) {
        if ($sm.PredictFailure) {
            Add-Finding 'red' 'אחסון' ('SMART מדווח על כשל צפוי בדיסק ({0})' -f $sm.Instance)
        }
    }

    if ($r.Disks.Count -gt 0 -and $null -eq $r.Disks[0].Wear) {
        $r.Note = 'נתוני שחיקה וטמפרטורה (Wear/Temperature) זמינים רק בהרצה כמנהל ועל דיסקים שחושפים את הנתון.'
    } else {
        $r.Note = ''
    }

    return $r
}

# ============================================================
#  איסוף: חומרה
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
        0  = 'לא ידוע'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('סוג {0}' -f $k)
}

function Get-FormFactorName {
    param($Code)
    if ($null -eq $Code) { return '-' }
    $map = @{
        8  = 'DIMM'
        12 = 'SODIMM'
        13 = 'SRIMM'
        11 = 'RIMM'
        0  = 'לא ידוע'
    }
    $k = [int]$Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    return ('צורה {0}' -f $k)
}

function Get-PnpErrorName {
    param($Code)
    $map = @{
        1  = 'התקן לא מוגדר נכון'
        3  = 'דרייבר פגום'
        10 = 'התקן לא מצליח לעלות'
        12 = 'אין משאבים פנויים'
        14 = 'צריך הפעלה מחדש'
        18 = 'יש להתקין את הדרייבר מחדש'
        19 = 'רישום פגום'
        21 = 'מערכת ממתינה להסרה'
        22 = 'התקן מושבת'
        24 = 'התקן חסר או פגום'
        28 = 'לא הותקן דרייבר'
        31 = 'טעינת הדרייבר נכשלה'
        32 = 'שירות הדרייבר מושבת'
        37 = 'הדרייבר לא אותחל'
        39 = 'הדרייבר פגום או חסר'
        43 = 'התקן דיווח על תקלה'
        45 = 'התקן לא מחובר כרגע'
    }
    $k = 0
    try { $k = [int]$Code } catch { return [string]$Code }
    if ($map.ContainsKey($k)) { return ('{0} ({1})' -f $map[$k], $k) }
    return ('קוד שגיאה {0}' -f $k)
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
        foreach ($g in $gpus) {
            $h.Gpus += [pscustomobject]@{
                Name         = [string]$g.Name
                DriverVersion = [string]$g.DriverVersion
                DriverDate   = $g.DriverDate
                AdapterRam   = $g.AdapterRAM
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
            Add-Finding 'amber' 'חומרה' ('בלאי סוללה {0}% - זמן הסוללה התקצר' -f $wear)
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
            Add-Finding $lvl 'התקנים' ('{0}: {1}' -f $p.Name, $p.Meaning)
        }
    }

    if ($h.RamSlotsTotal -and $h.RamSlotsUsed -and $h.RamSlotsTotal -gt $h.RamSlotsUsed) {
        Add-Finding 'info' 'חומרה' ('יש {0} חריצי זיכרון פנויים מתוך {1} - אפשר להרחיב RAM' -f ($h.RamSlotsTotal - $h.RamSlotsUsed), $h.RamSlotsTotal)
    }

    return $h
}


# ============================================================
#  איסוף: קירור ומאווררים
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
        # גיבוי: אזור טרמי של ACPI, לרוב לא מדויק אבל עדיף מכלום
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
                        Name  = ('אזור טרמי ACPI {0}' -f $i)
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
            Add-Finding 'red' 'קירור' ('טמפרטורה גבוהה מאוד: {0}°C' -f $max)
        } elseif ($max -ge 85) {
            Add-Finding 'amber' 'קירור' ('טמפרטורה גבוהה: {0}°C' -f $max)
        }
        $fans = @($c.Sensors | Where-Object { $_.Type -eq 'Fan' })
        if ($fans.Count -gt 0) {
            $running = @($fans | Where-Object { $_.Value -and [double]$_.Value -gt 0 })
            if ($running.Count -eq 0 -and $max -ge 70) {
                Add-Finding 'red' 'קירור' 'הטמפרטורה גבוהה ואף מאוורר לא מסתובב - לבדוק קירור'
            }
        }
    } else {
        $c.Note = 'חיישני מאווררים וטמפרטורות לא זמינים. LibreHardwareMonitor לא רץ או שלא הופעל בו ספק WMI.'
        Add-Finding 'info' 'קירור' 'מהירות מאווררים וטמפרטורות לא זמינות ללא LibreHardwareMonitor (אופציונלי)'
    }

    return $c
}

# ============================================================
#  איסוף: רשת
# ============================================================

# מפענח את הפלט של "netsh wlan show interfaces".
# מחפש לפי צורת הערך (אחוז, MAC, GHz, 802.11, Mbps) ולא לפי תווית,
# כדי לעבוד גם כשה-Windows מציג תוויות בעברית.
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

    $ssid = ''
    foreach ($p in $pairs) { if ($p.Key -match '^(SSID|שם הרשת|שם)$') { $ssid = $p.Val; break } }

    $signal = $null
    foreach ($p in $pairs) { if ($p.Val -match '^(\d{1,3})\s*%$') { $signal = [int]$Matches[1]; break } }

    $bssid = ''
    foreach ($p in $pairs) { if ($p.Val -match '^([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}$') { $bssid = $p.Val; break } }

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

    # Wi-Fi: פלט netsh מפוענח לפי צורת הערך, לא לפי תווית - עובד גם ב-Windows עברי
    $wlan = Try-Collect { & netsh wlan show interfaces } 'netsh wlan'
    if ($wlan) {
        $wifi = ConvertFrom-NetshWlan -Lines @($wlan)
        if ($wifi) {
            $n.Wifi = $wifi
            if ($null -ne $wifi.Signal -and $wifi.Signal -lt 40) {
                Add-Finding 'amber' 'רשת' ('קליטת Wi-Fi חלשה: {0}% ({1})' -f $wifi.Signal, $wifi.Ssid)
            }
        }
    }

    # בדיקות תקלות
    $gateway = ''
    foreach ($cfg in $n.IpConfigs) {
        if ($cfg.Gateway -and $cfg.Gateway -ne '') { $gateway = ($cfg.Gateway -split ',')[0].Trim(); break }
    }

    if ($gateway) {
        $ok = $false
        try { $ok = [bool](Test-Connection -ComputerName $gateway -Count 1 -Quiet -ErrorAction Stop) } catch { $ok = $false }
        $n.Checks += [pscustomobject]@{
            Name   = 'שער ברירת מחדל'
            Target = $gateway
            Ok     = $ok
            Detail = 'ping'
        }
        if (-not $ok) { Add-Finding 'red' 'רשת' ('אין תגובה מהראוטר/שער ({0})' -f $gateway) }
    } else {
        $n.Checks += [pscustomobject]@{ Name = 'שער ברירת מחדל'; Target = '-'; Ok = $false; Detail = 'לא הוגדר שער' }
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
        Name   = 'פתרון שמות (DNS)'
        Target = 'www.microsoft.com'
        Ok     = $dnsOk
        Detail = ('{0} מ"ש' -f $dnsMs)
    }
    if (-not $dnsOk) { Add-Finding 'red' 'רשת' 'פתרון שמות DNS נכשל - אין גלישה גם אם יש חיבור' }

    $tcp = Test-TcpPort -TargetHost '1.1.1.1' -Port 443 -TimeoutMs 2000
    $n.Checks += [pscustomobject]@{
        Name   = 'יציאה לאינטרנט'
        Target = '1.1.1.1:443'
        Ok     = $tcp.Ok
        Detail = ('{0} מ"ש' -f $tcp.Ms)
    }
    if (-not $tcp.Ok) { Add-Finding 'red' 'רשת' 'אין יציאה לאינטרנט (TCP 443 ל-1.1.1.1 נכשל)' }

    return $n
}

# ============================================================
#  איסוף: שימוש יישומים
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

# איסוף מדורג: כל שלב נאסף בנפרד כדי שהממשק יראה כרטיסים מוכנים תוך כדי,
# במקום מסך ריק עד סוף האיסוף.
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
#  מודל JSON לממשק
# ============================================================

function Get-AreaStatus {
    $areas = @('מערכת', 'אחסון', 'חומרה', 'התקנים', 'קירור', 'רשת', 'אבטחה', 'עדכונים', 'אתחול', 'שירותים')
    $out = @()
    foreach ($a in $areas) {
        $lvl = 'green'
        $label = 'תקין'
        foreach ($f in @($script:Findings)) {
            if ($f.Area -ne $a) { continue }
            if ($f.Level -eq 'red') { $lvl = 'red' }
            elseif ($f.Level -eq 'amber' -and $lvl -ne 'red') { $lvl = 'amber' }
        }
        if ($lvl -eq 'red') { $label = 'דחוף' }
        elseif ($lvl -eq 'amber') { $label = 'לבדיקה' }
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
        $worst = 'תקין'
        foreach ($dk in $sto.Disks) {
            $h = Get-HealthName $dk.Health
            if ($h -ne 'תקין' -and $h -ne 'לא ידוע') { $worst = $h }
            if ($null -ne $dk.Wear -and $dk.Wear -ge 60) { $worst = ('שחיקה ' + [string]$dk.Wear + '%') }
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
            $hwo.cores = ([string]$hw.Cpu.Cores + ' ליבות / ' + [string]$hw.Cpu.Threads + ' תהליכונים')
            $hwo.mhz = $hw.Cpu.MaxClockMHz
        }
        if ($hw.Board) { $hwo.board = ($hw.Board.Manufacturer + ' ' + $hw.Board.Product) }
        if ($hw.Bios) {
            $hwo.bios = ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version)
            $hwo.biosDate = (Fmt-DateOnly $hw.Bios.ReleaseDate)
        }
        if ($hw.RamSlotsTotal) { $hwo.ramSlots = ([string]$hw.RamSlotsUsed + ' בשימוש מתוך ' + [string]$hw.RamSlotsTotal) }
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

# מפענח פלט tracert לפי צורה: מספר קפיצה, זמנים ב-ms, כתובת IPv4/IPv6 או שם.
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
#  מדדים חיים (לממשק)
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
#  דוח HTML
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
        $null = $out.Add('<tr><td class="empty" colspan="' + [string]$Headers.Count + '">אין נתונים להצגה</td></tr>')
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
  direction: rtl;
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
th, td { text-align: right; padding: 8px 10px; border-bottom: 1px solid var(--line); vertical-align: top; }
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
  border-right: 5px solid var(--blue);
  background: #f8fbff;
  border-radius: 10px;
  padding: 12px 14px;
  margin: 12px 0 0;
  font-size: 14px;
}
.callout.warn { border-right-color: var(--amber); background: #fffbf0; }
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
    $null = $p.Add('<html lang="he" dir="rtl">')
    $null = $p.Add('<head>')
    $null = $p.Add('<meta charset="utf-8">')
    $null = $p.Add('<meta name="viewport" content="width=device-width, initial-scale=1">')
    $title = 'דוח מצב מחשב'
    if ($sys -and $sys.ComputerName) { $title = $title + ' - ' + $sys.ComputerName }
    $null = $p.Add('<title>' + (Esc $title) + '</title>')
    $null = $p.Add('<style>')
    $null = $p.Add($css)
    $null = $p.Add('</style>')
    $null = $p.Add('</head>')
    $null = $p.Add('<body><div class="wrap">')

    # כותרת
    $null = $p.Add('<header class="top">')
    $null = $p.Add('<h1>דוח מצב מחשב</h1>')
    $machine = ''
    if ($sys) { $machine = [string]$sys.ComputerName }
    $stamp = ''
    if ($d.Stamp) { $stamp = ([datetime]$d.Stamp).ToString('dd/MM/yyyy HH:mm') }
    $null = $p.Add('<div class="meta">' + (Esc $machine) + ' | ' + (Esc $stamp) + '</div>')
    $null = $p.Add('<div class="badges">')
    if ($sys) {
        $null = $p.Add('<span class="badge">' + (Esc ('משתמש: ' + $sys.UserName)) + '</span>')
        $null = $p.Add('<span class="badge">' + (Esc ('Windows ' + $sys.OsCaption)) + '</span>')
        if ($sys.IsAdmin) {
            $null = $p.Add('<span class="badge">רץ כמנהל</span>')
        } else {
            $null = $p.Add('<span class="badge">ללא הרשאת מנהל</span>')
        }
    }
    $null = $p.Add('<span class="badge">קריאה בלבד</span>')
    $null = $p.Add('</div>')
    $null = $p.Add('</header>')

    # שורה תחתונה
    $findings = @(Get-SortedFindings)
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">1</span> שורה תחתונה</h2>')
    $null = $p.Add('<p class="sub">הדברים שדורשים תשומת לב, מהחמור לקל. כל השאר תקין.</p>')
    if ($findings.Count -eq 0) {
        $null = $p.Add('<div class="clean">לא נמצאו ממצאים. הכוננים, הזיכרון, הקירור והרשת נראים תקינים.</div>')
    } else {
        $rows = @()
        foreach ($f in $findings) {
            $lvl = $f.Level
            $label = 'מידע'
            if ($lvl -eq 'red') { $label = 'דחוף' }
            elseif ($lvl -eq 'amber') { $label = 'לבדיקה' }
            elseif ($lvl -eq 'green') { $label = 'תקין' }
            $rows += , @((Chip $lvl $label), (Esc $f.Area), (Esc $f.Text))
        }
        $null = $p.Add((Html-Table -Headers @('דחיפות', 'נושא', 'ממצא') -Rows $rows))
    }
    $null = $p.Add('</section>')

    # מדדים עכשיווייים
    $live = Get-LiveSnapshot
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">2</span> מצב עכשיו</h2>')
    $null = $p.Add('<p class="sub">דגימה רגעית בזמן יצירת הדוח.</p>')
    $null = $p.Add('<div class="kpis">')
    $cpuText = '-'
    if ($null -ne $live.CpuPct) { $cpuText = [string]$live.CpuPct + '%' }
    $ramText = '-'
    if ($null -ne $live.RamPct) { $ramText = [string]$live.RamPct + '%' }
    $diskText = '-'
    if ($null -ne $live.DiskPct) { $diskText = [string]$live.DiskPct + '%' }
    $netText = '-'
    if ($null -ne $live.NetRx) { $netText = (Ltr ('{0} / {1} KB/s' -f $live.NetRx, $live.NetTx)) }
    $null = $p.Add((Html-Kpi 'עומס מעבד' $cpuText))
    $null = $p.Add((Html-Kpi 'זיכרון בשימוש' $ramText))
    $null = $p.Add((Html-Kpi 'פעילות דיסק' $diskText))
    $null = $p.Add((Html-Kpi 'רשת (הורדה/העלאה)' $netText))
    if ($sys) {
        $null = $p.Add((Html-Kpi 'זמן מאתחול' (Fmt-UptimeShort $sys.UpTime)))
    }
    $null = $p.Add('</div>')
    $null = $p.Add('</section>')

    # מערכת
    if ($sys) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">3</span> מערכת</h2>')
        $rows = @()
        $rows += , @('שם מחשב', (Esc $sys.ComputerName))
        $rows += , @('משתמש', (Esc ($sys.UserDomain + '\' + $sys.UserName)))
        $rows += , @('מערכת הפעלה', (Esc ($sys.OsCaption + ' ' + $sys.DisplayVersion)))
        $rows += , @('גרסה ובנייה', (Esc ('Windows ' + $sys.OsVersion + ' / ' + $sys.OsBuild)))
        $rows += , @('ארכיטקטורה', (Esc $sys.OsArch))
        $rows += , @('יצרן ודגם', (Esc (([string]$sys.Manufacturer + ' ' + [string]$sys.Model).Trim())))
        $rows += , @('מעבדים לוגיים', (Esc ([string]$sys.LogicalProcessors)))
        $rows += , @('זיכרון פיזי', (Esc (Fmt-Bytes $sys.TotalRam)))
        $rows += , @('זיכרון פנוי', (Esc (Fmt-Bytes $sys.FreeRam)))
        $rows += , @('זמן מאתחול', (Esc (Fmt-Uptime $sys.UpTime)))
        $rows += , @('תאריך התקנה', (Esc (Fmt-Date $sys.InstallDate)))
        $rows += , @('אזור זמן', (Esc $sys.TimeZone))
        $rows += , @('גרסת PowerShell', (Esc $sys.PsVersion))
        $null = $p.Add((Html-Table -Headers @('שדה', 'ערך') -Rows $rows))
        $null = $p.Add('</section>')
    }

    # אחסון
    if ($sto) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">4</span> אחסון</h2>')
        $null = $p.Add('<p class="sub">נפח פנוי, מצב בריאות, שחיקה וטמפרטורה של הכוננים.</p>')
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
        $null = $p.Add((Html-Table -Headers @('כונן', 'תווית', 'מערכת קבצים', 'נפח', 'פנוי', 'בשימוש') -Rows $rows))
        if ($hidden -gt 0) {
            $null = $p.Add('<p class="sub">' + $hidden + ' מחיצות מערכת ללא אות כונן (EFI/שחזור) אינן מוצגות בדוח.</p>')
        }
        $diskRows = @()
        foreach ($dk in $sto.Disks) {
            $wearText = '-'
            if ($null -ne $dk.Wear) { $wearText = [string]$dk.Wear + '%' }
            $tempText = '-'
            if ($null -ne $dk.Temp) { $tempText = (Ltr ([string]$dk.Temp + '°C')) }
            $hoursText = '-'
            if ($null -ne $dk.Hours) { $hoursText = (Fmt-Num $dk.Hours 0 'שעות') }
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
        $null = $p.Add((Html-Table -Headers @('דיסק', 'סוג', 'ממשק', 'נפח', 'בריאות', 'שחיקה', 'טמפרטורה', 'שעות עבודה') -Rows $diskRows -Note $sto.Note))
        if ($sto.Smart -and @($sto.Smart).Count -gt 0) {
            $srows = @()
            foreach ($sm in $sto.Smart) {
                $txt = 'לא צפוי כשל'
                $lvl = 'green'
                if ($sm.PredictFailure) { $txt = 'צפוי כשל'; $lvl = 'red' }
                $srows += , @((Esc $sm.Instance), (Chip $lvl $txt))
            }
            $null = $p.Add((Html-Table -Headers @('התקן', 'SMART') -Rows $srows))
        }
        $null = $p.Add('</section>')
    }

    # חומרה
    if ($hw) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">5</span> חומרה</h2>')
        $rows = @()
        if ($hw.Cpu) {
            $rows += , @('מעבד', (Esc $hw.Cpu.Name))
            $rows += , @('ליבות / תהליכונים', (Esc ([string]$hw.Cpu.Cores + ' / ' + [string]$hw.Cpu.Threads)))
            $rows += , @('מהירות מקסימלית', (Esc (Ltr ([string]$hw.Cpu.MaxClockMHz + ' MHz'))))
            $rows += , @('מארז', (Esc $hw.Cpu.Socket))
        }
        if ($hw.Board) {
            $rows += , @('לוח אם', (Esc ($hw.Board.Manufacturer + ' ' + $hw.Board.Product)))
        }
        if ($hw.Bios) {
            $rows += , @('BIOS', (Esc ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version)))
            $rows += , @('תאריך BIOS', (Esc (Fmt-Date $hw.Bios.ReleaseDate)))
        }
        if ($hw.SystemModel) { $rows += , @('דגם המערכת', (Esc $hw.SystemModel)) }
        if ($hw.RamSlotsTotal) {
            $rows += , @('חריצי זיכרון', (Esc ([string]$hw.RamSlotsUsed + ' בשימוש מתוך ' + [string]$hw.RamSlotsTotal)))
        }
        if ($hw.Battery) {
            $wearText = 'לא זמין'
            if ($null -ne $hw.Battery.WearPct) { $wearText = [string]$hw.Battery.WearPct + '%' }
            $rows += , @('סוללה', (Esc ('טעינה ' + [string]$hw.Battery.ChargePct + '% | בלאי ' + $wearText)))
            if ($hw.Battery.Cycles) { $rows += , @('מחזורי טעינה', (Esc ([string]$hw.Battery.Cycles))) }
        }
        $null = $p.Add((Html-Table -Headers @('שדה', 'ערך') -Rows $rows))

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
        $null = $p.Add((Html-Table -Headers @('חריץ', 'נפח', 'סוג', 'מהירות', 'יצרן', 'מק"ט') -Rows $rrows))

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
        $null = $p.Add((Html-Table -Headers @('כרטיס גרפי', 'גרסת דרייבר', 'תאריך דרייבר', 'זיכרון', 'רזולוציה') -Rows $grows))

        $nrows = @()
        foreach ($nc in $hw.Nics) {
            $enabled = 'לא'
            if ($nc.NetEnabled) { $enabled = 'כן' }
            $nrows += , @(
                (Esc $nc.Name),
                (Esc $nc.Mac),
                (Esc $enabled),
                (Esc $nc.Type)
            )
        }
        $null = $p.Add((Html-Table -Headers @('כרטיס רשת', 'כתובת MAC', 'מחובר', 'סוג') -Rows $nrows))

        $prows = @()
        foreach ($pd in $hw.ProblemDevices) {
            $lvl = 'amber'
            if ($pd.Code -eq 28 -or $pd.Code -eq 43 -or $pd.Code -eq 10) { $lvl = 'red' }
            $prows += , @((Esc $pd.Name), (Esc $pd.Class), (Esc $pd.Meaning), (Chip $lvl ('קוד ' + [string]$pd.Code)))
        }
        $null = $p.Add((Html-Table -Headers @('התקן', 'מחלקה', 'משמעות', 'קוד') -Rows $prows -Note 'התקנים עם קוד שגיאה שונים מאפס. לרוב מדובר בדרייבר חסר.'))
        $null = $p.Add('</section>')
    }

    # קירור
    if ($coo) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">6</span> קירור ומאווררים</h2>')
        if ($coo.Available) {
            $null = $p.Add('<p class="sub">' + (Esc ('מקור הנתונים: ' + $coo.Source)) + '</p>')
            $rows = @()
            foreach ($s in $coo.Sensors) {
                $typeName = $s.Type
                if ($typeName -eq 'Temperature') { $typeName = 'טמפרטורה' }
                elseif ($typeName -eq 'Fan') { $typeName = 'מאוורר' }
                elseif ($typeName -eq 'Power') { $typeName = 'הספק' }
                elseif ($typeName -eq 'Load') { $typeName = 'עומס' }
                $unit = ''
                if ($s.Type -eq 'Temperature') { $unit = '°C' }
                elseif ($s.Type -eq 'Fan') { $unit = 'RPM' }
                elseif ($s.Type -eq 'Power') { $unit = 'W' }
                elseif ($s.Type -eq 'Load') { $unit = '%' }
                $rows += , @((Esc $typeName), (Esc $s.Name), (Esc (Fmt-SensorValue $s.Value $unit)))
            }
            $null = $p.Add((Html-Table -Headers @('סוג', 'חיישן', 'ערך') -Rows $rows))
        } else {
            $null = $p.Add('<p class="sub">מהירות מאווררים וטמפרטורות מדויקות דורשות כלי חיישנים חיצוני.</p>')
            $null = $p.Add('<div class="callout warn">')
            $null = $p.Add('<strong>איך מפעילים:</strong><br>')
            $null = $p.Add('1. מורידים את LibreHardwareMonitor מהמקור הרשמי בלבד: <a href="https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases">github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases</a><br>')
            $null = $p.Add('2. מריצים את התוכנה כמנהל ומשאירים אותה פתוחה.<br>')
            $null = $p.Add('3. אם יש בתפריט Options אפשרות WMI Provider, מפעילים אותה.<br>')
            $null = $p.Add('4. מריצים את הכלי הזה שוב. אין הורדה או התקנה מצד הכלי.')
            $null = $p.Add('</div>')
        }
        $null = $p.Add('</section>')
    }

    # רשת
    if ($net) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">7</span> רשת</h2>')
        $crows = @()
        foreach ($chk in $net.Checks) {
            $lvl = 'red'
            $txt = 'נכשל'
            if ($chk.Ok) { $lvl = 'green'; $txt = 'תקין' }
            $crows += , @((Esc $chk.Name), (Esc $chk.Target), (Chip $lvl $txt), (Esc $chk.Detail))
        }
        $null = $p.Add((Html-Table -Headers @('בדיקה', 'יעד', 'תוצאה', 'פירוט') -Rows $crows))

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
        $null = $p.Add((Html-Table -Headers @('מתאם', 'תיאור', 'מצב', 'מהירות', 'MAC') -Rows $arows))

        $irows = @()
        foreach ($ic in $net.IpConfigs) {
            $irows += , @(
                (Esc $ic.Alias),
                (Esc $ic.IPv4),
                (Esc $ic.Gateway),
                (Esc $ic.Dns)
            )
        }
        $null = $p.Add((Html-Table -Headers @('מתאם', 'כתובת IP', 'שער', 'שרתי DNS') -Rows $irows))

        if ($net.Wifi) {
            $null = $p.Add('<div class="callout">')
            $null = $p.Add('<strong>Wi-Fi:</strong> ' + (Esc $net.Wifi.Ssid) + ' | קליטה ' + (Esc ([string]$net.Wifi.Signal + '%')) + ' | ' + (Esc $net.Wifi.Radio) + ' | ' + (Esc $net.Wifi.Auth))
            $null = $p.Add('</div>')
        }
        $null = $p.Add('<p class="note">' + (Esc ('תעבורה מצטברת מאז האתחול: הורדה ' + (Fmt-Bytes $net.TotalRx) + ', העלאה ' + (Fmt-Bytes $net.TotalTx))) + '</p>')
        $null = $p.Add('</section>')
    }

    # יישומים
    if ($app) {
        $null = $p.Add('<section>')
        $null = $p.Add('<h2><span class="num">8</span> יישומים</h2>')
        $null = $p.Add('<p class="sub">' + (Esc ('חיבורי TCP כרגע: ' + [string]$app.TotalTcp + ' (פעילים ' + [string]$app.Established + ', בהאזנה ' + [string]$app.Listening + ')')) + '</p>')
        $rows = @()
        foreach ($r in $app.Cpu) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc ((Fmt-Num $r.Cpu 1) + '%')))
        }
        $null = $p.Add((Html-Table -Headers @('תהליך', 'PID', 'מעבד') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Mem) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc (Ltr ((Fmt-Num $r.MemMB 0) + ' MB'))))
        }
        $null = $p.Add((Html-Table -Headers @('תהליך', 'PID', 'זיכרון') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Disk) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc (Ltr ((Fmt-Num $r.DiskMBs 2) + ' MB/s'))))
        }
        $null = $p.Add((Html-Table -Headers @('תהליך', 'PID', 'דיסק') -Rows $rows))

        $rows = @()
        foreach ($r in $app.Net) {
            $rows += , @((Esc $r.Name), (Esc ([string]$r.Pid)), (Esc ([string]$r.Total)), (Esc ([string]$r.Established)), (Esc $r.Remote))
        }
        $null = $p.Add((Html-Table -Headers @('תהליך', 'PID', 'חיבורים', 'פעילים', 'כתובות מרוחקות') -Rows $rows -Note 'מספר חיבורים לכל תהליך, לא נפח תעבורה. נפח תעבורה לפי תהליך דורש כלי מדידה נפרד.'))
        $null = $p.Add('</section>')
    }

    # מה לא נאסף
    $errs = @($script:Errors)
    $null = $p.Add('<section>')
    $null = $p.Add('<h2><span class="num">9</span> מה לא נאסף</h2>')
    if ($errs.Count -eq 0) {
        $null = $p.Add('<p class="sub">כל הבדיקות הושלמו.</p>')
    } else {
        $null = $p.Add('<p class="sub">הפריטים הבאים לא היו זמינים בסביבה הזו. הכלי ממשיך בלעדיהם.</p>')
        $rows = @()
        foreach ($e in $errs) { $rows += , @((Esc $e)) }
        $null = $p.Add((Html-Table -Headers @('פריט') -Rows $rows))
    }
    $null = $p.Add('</section>')

    $null = $p.Add('<footer>')
    $null = $p.Add((Esc ('הופק על ידי Win11Toolbox ' + $script:Version + ' | ' + $script:ReadOnlyNote)))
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
#  מצב טקסט (ללא ממשק)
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
    Write-Host '  אוסף נתונים...' -ForegroundColor Gray
    Collect-All

    $sys = $script:Data.System
    if ($sys) {
        Write-Host ''
        Write-Host ('  מחשב: ' + $sys.ComputerName + '  |  ' + $sys.OsCaption + ' ' + $sys.DisplayVersion + '  |  ' + $sys.Model)
        Write-Host ('  זיכרון: ' + (Fmt-Bytes $sys.TotalRam) + '  |  בשימוש ' + [string]$sys.RamUsedPct + '%  |  דלוק ' + (Fmt-Uptime $sys.UpTime))
    }

    $findings = @(Get-SortedFindings)
    Write-Host ''
    if ($findings.Count -eq 0) {
        Write-Host '  לא נמצאו ממצאים.' -ForegroundColor Green
    } else {
        Write-Host ('  ממצאים (' + $findings.Count + '):') -ForegroundColor Yellow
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
    Write-Host ('  הדוח נשמר: ' + $path) -ForegroundColor Cyan
    if (-not $NoOpen) {
        try { Start-Process -FilePath $path | Out-Null } catch { }
    }
}

# ============================================================
#  ממשק גרפי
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
        $worst = 'תקין'
        foreach ($dk in $sto.Disks) {
            if ($dk.Health -and $dk.Health -ne 'Healthy' -and $dk.Health -ne 'Unknown') { $worst = Get-HealthName $dk.Health }
            if ($null -ne $dk.Wear -and $dk.Wear -ge 80) { $worst = 'שחיקה ' + [string]$dk.Wear + '%' }
        }
        $script:UI.Cards['Storage'].Text = $worst
    }

    $hw = $script:Data.Hardware
    if ($hw -and $script:UI.Cards.ContainsKey('Devices')) {
        $n = 0
        if ($hw.ProblemDevices) { $n = @($hw.ProblemDevices).Count }
        if ($n -eq 0) { $script:UI.Cards['Devices'].Text = 'תקין' } else { $script:UI.Cards['Devices'].Text = [string]$n + ' בעיה' }
    }

    $coo = $script:Data.Cooling
    if ($script:UI.Cards.ContainsKey('Temp')) {
        if ($coo -and $coo.Available) {
            $max = 0
            foreach ($s in $coo.Sensors) {
                if ($s.Type -eq 'Temperature' -and $null -ne $s.Value -and [double]$s.Value -gt $max) { $max = [double]$s.Value }
            }
            if ($max -gt 0) { $script:UI.Cards['Temp'].Text = (Ltr ([string][math]::Round($max, 0) + '°C')) } else { $script:UI.Cards['Temp'].Text = 'אין חיישן' }
        } else {
            $script:UI.Cards['Temp'].Text = 'לא זמין'
        }
    }

    $net = $script:Data.Network
    if ($net -and $script:UI.Cards.ContainsKey('Link')) {
        $up = 0
        foreach ($a in $net.Adapters) { if ($a.Status -eq 'Up') { $up++ } }
        $script:UI.Cards['Link'].Text = [string]$up + ' פעילים'
    }

    # ממצאים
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
        $rows += , @('מעבד', $hw.Cpu.Name)
        $rows += , @('ליבות / תהליכונים', ([string]$hw.Cpu.Cores + ' / ' + [string]$hw.Cpu.Threads))
        $rows += , @('מהירות מקסימלית', (Ltr ([string]$hw.Cpu.MaxClockMHz + ' MHz')))
    }
    if ($hw.Board) { $rows += , @('לוח אם', ($hw.Board.Manufacturer + ' ' + $hw.Board.Product)) }
    if ($hw.Bios) {
        $rows += , @('BIOS', ($hw.Bios.Manufacturer + ' ' + $hw.Bios.Version))
        $rows += , @('תאריך BIOS', (Fmt-Date $hw.Bios.ReleaseDate))
    }
    if ($hw.RamSlotsTotal) {
        $rows += , @('חריצי זיכרון', ([string]$hw.RamSlotsUsed + ' בשימוש מתוך ' + [string]$hw.RamSlotsTotal))
    }
    if ($hw.Battery) {
        $wear = 'לא זמין'
        if ($null -ne $hw.Battery.WearPct) { $wear = [string]$hw.Battery.WearPct + '%' }
        $rows += , @('סוללה', ('טעינה ' + [string]$hw.Battery.ChargePct + '% | בלאי ' + $wear))
        if ($hw.Battery.Cycles) { $rows += , @('מחזורי טעינה', [string]$hw.Battery.Cycles) }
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
        $rows += , @($pd.Name, $pd.Class, $pd.Meaning, ('קוד ' + [string]$pd.Code))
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
            if ($typeName -eq 'Temperature') { $typeName = 'טמפרטורה' }
            elseif ($typeName -eq 'Fan') { $typeName = 'מאוורר' }
            elseif ($typeName -eq 'Power') { $typeName = 'הספק' }
            elseif ($typeName -eq 'Load') { $typeName = 'עומס' }
            $unit = ''
            if ($s.Type -eq 'Temperature') { $unit = '°C' }
            elseif ($s.Type -eq 'Fan') { $unit = 'RPM' }
            elseif ($s.Type -eq 'Power') { $unit = 'W' }
            elseif ($s.Type -eq 'Load') { $unit = '%' }
            $rows += , @($typeName, $s.Name, (Fmt-SensorValue $s.Value $unit))
        }
        Set-GridRows -Grid $script:UI.SensorGrid -Rows $rows
        $script:UI.CoolingNote.Text = 'מקור: ' + $coo.Source
        $script:UI.CoolingNote.Visible = $true
    } else {
        Set-GridRows -Grid $script:UI.SensorGrid -Rows @()
        $script:UI.CoolingNote.Text = 'מאווררים וטמפרטורות לא זמינים. פרטים וקישור להורדה רשמית בלשונית "קירור".'
        $script:UI.CoolingNote.Visible = $true
    }
}

function Update-Network {
    $net = $script:Data.Network
    if (-not $net) { return }
    $rows = @()
    foreach ($c in $net.Checks) {
        $res = 'נכשל'
        if ($c.Ok) { $res = 'תקין' }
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

    $txt = 'Wi-Fi: לא מחובר'
    if ($net.Wifi) {
        $txt = ('Wi-Fi: {0} | קליטה {1}% | {2} | {3}' -f $net.Wifi.Ssid, $net.Wifi.Signal, $net.Wifi.Radio, $net.Wifi.Auth)
    }
    $txt = $txt + ('   |   תעבורה מאז אתחול: הורדה {0}, העלאה {1}' -f (Fmt-Bytes $net.TotalRx), (Fmt-Bytes $net.TotalTx))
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

    $script:UI.AppNote.Text = ('חיבורי TCP: {0} | פעילים: {1} | בהאזנה: {2}   (מספר חיבורים לכל תהליך, לא נפח תעבורה)' -f $app.TotalTcp, $app.Established, $app.Listening)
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
        $script:UI.Status.Text = ('עדכון אחרון: ' + (Get-Date -Format 'HH:mm:ss') + '  |  ' + $script:ReadOnlyNote)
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
    $form.Text = 'ערכת כלים ל-Windows 11  |  קריאה בלבד'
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

    # פס עליון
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
    $lblTitle.Text = 'ערכת כלים ל-Windows 11'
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
    $btnRefresh.Text = 'רענון נתונים'
    $btnRefresh.AutoSize = $true
    $btnRefresh.Height = 30
    $btnRefresh.Margin = New-Object System.Windows.Forms.Padding(4)
    $btnRefresh.FlatStyle = [System.Windows.Forms.FlatStyle]::System

    $btnReport = New-Object System.Windows.Forms.Button
    $btnReport.Text = 'צור דוח HTML'
    $btnReport.AutoSize = $true
    $btnReport.Height = 30
    $btnReport.Margin = New-Object System.Windows.Forms.Padding(4)
    $btnReport.FlatStyle = [System.Windows.Forms.FlatStyle]::System

    $chkLive = New-Object System.Windows.Forms.CheckBox
    $chkLive.Text = 'עדכון חי'
    $chkLive.Checked = $true
    $chkLive.AutoSize = $true
    $chkLive.Margin = New-Object System.Windows.Forms.Padding(8, 9, 4, 4)

    [void]$buttons.Controls.Add($btnReport)
    [void]$buttons.Controls.Add($btnRefresh)
    [void]$buttons.Controls.Add($chkLive)

    [void]$top.Controls.Add($titleBox, 0, 0)
    [void]$top.Controls.Add($buttons, 1, 0)

    # לשוניות
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $tabs.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $tabs.RightToLeftLayout = $true

    # --- סקירה
    $tabOverview = New-Object System.Windows.Forms.TabPage
    $tabOverview.Text = 'סקירה'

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

    [void]$cards.Controls.Add((New-Card 'Cpu' 'עומס מעבד'), 0, 0)
    [void]$cards.Controls.Add((New-Card 'Ram' 'זיכרון בשימוש'), 1, 0)
    [void]$cards.Controls.Add((New-Card 'Disk' 'פעילות דיסק'), 2, 0)
    [void]$cards.Controls.Add((New-Card 'Net' 'רשת (הורדה / העלאה)'), 3, 0)
    [void]$cards.Controls.Add((New-Card 'Uptime' 'זמן מאתחול'), 0, 1)
    [void]$cards.Controls.Add((New-Card 'Storage' 'בריאות אחסון'), 1, 1)
    [void]$cards.Controls.Add((New-Card 'Temp' 'טמפרטורה מקסימלית'), 2, 1)
    [void]$cards.Controls.Add((New-Card 'Devices' 'התקנים עם בעיה'), 3, 1)

    $findingsGrid = New-Grid -Columns @('נושא', 'ממצא', 'חומרה') -Weights @(18, 70, 12)
    $script:UI.FindingsGrid = $findingsGrid

    $tabOverview.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'מדדים חיים'; Control = $cards; Weight = 0 },
        @{ Caption = 'ממצאים - מהחמור לקל'; Control = $findingsGrid; Weight = 100 }
    )))

    # --- אחסון
    $tabStorage = New-Object System.Windows.Forms.TabPage
    $tabStorage.Text = 'אחסון'
    $volGrid = New-Grid -Columns @('כונן', 'תווית', 'מערכת קבצים', 'נפח', 'פנוי', 'בשימוש', 'בריאות') -Weights @(10, 18, 14, 14, 14, 12, 18)
    $diskGrid = New-Grid -Columns @('דיסק', 'סוג', 'ממשק', 'נפח', 'בריאות', 'שחיקה', 'טמפרטורה', 'שעות עבודה') -Weights @(30, 10, 10, 12, 12, 8, 10, 8)
    $script:UI.VolGrid = $volGrid
    $script:UI.DiskGrid = $diskGrid
    $tabStorage.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'נפחי דיסקים'; Control = $volGrid; Weight = 45 },
        @{ Caption = 'כוננים פיזיים: בריאות, שחיקה, טמפרטורה'; Control = $diskGrid; Weight = 55 }
    )))

    # --- חומרה
    $tabHardware = New-Object System.Windows.Forms.TabPage
    $tabHardware.Text = 'חומרה'
    $kvGrid = New-Grid -Columns @('שדה', 'ערך') -Weights @(25, 75)
    $ramGrid = New-Grid -Columns @('חריץ', 'נפח', 'סוג', 'מהירות', 'יצרן', 'מק"ט') -Weights @(12, 10, 12, 14, 24, 28)
    $gpuGrid = New-Grid -Columns @('כרטיס גרפי', 'גרסת דרייבר', 'תאריך', 'זיכרון', 'רזולוציה') -Weights @(34, 18, 16, 14, 18)
    $devGrid = New-Grid -Columns @('התקן', 'מחלקה', 'משמעות', 'קוד') -Weights @(40, 16, 30, 14)
    $script:UI.KvGrid = $kvGrid
    $script:UI.RamGrid = $ramGrid
    $script:UI.GpuGrid = $gpuGrid
    $script:UI.DevGrid = $devGrid
    $tabHardware.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'מעבד, לוח אם, BIOS, סוללה'; Control = $kvGrid; Weight = 30 },
        @{ Caption = 'מודולי זיכרון'; Control = $ramGrid; Weight = 22 },
        @{ Caption = 'כרטיסים גרפיים'; Control = $gpuGrid; Weight = 22 },
        @{ Caption = 'התקנים עם קוד שגיאה (דרייבר חסר או תקלה)'; Control = $devGrid; Weight = 26 }
    )))

    # --- קירור
    $tabCooling = New-Object System.Windows.Forms.TabPage
    $tabCooling.Text = 'קירור'
    $sensorGrid = New-Grid -Columns @('סוג', 'חיישן', 'ערך') -Weights @(15, 65, 20)
    $script:UI.SensorGrid = $sensorGrid

    $coolingNote = New-Object System.Windows.Forms.Label
    $coolingNote.AutoSize = $true
    $coolingNote.Text = ''
    $coolingNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $coolingNote.MaximumSize = New-Object System.Drawing.Size(900, 0)
    $script:UI.CoolingNote = $coolingNote

    $btnLhm = New-Object System.Windows.Forms.Button
    $btnLhm.Text = 'פתח את דף ההורדה הרשמי של LibreHardwareMonitor'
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
        @{ Caption = 'חיישנים'; Control = $sensorGrid; Weight = 100 },
        @{ Caption = 'אם אין נתוני מאווררים'; Control = $coolingInfo; Weight = 0 }
    )))

    # --- רשת
    $tabNetwork = New-Object System.Windows.Forms.TabPage
    $tabNetwork.Text = 'רשת'
    $checkGrid = New-Grid -Columns @('בדיקה', 'יעד', 'תוצאה', 'פירוט') -Weights @(26, 34, 14, 26)
    $adapterGrid = New-Grid -Columns @('מתאם', 'תיאור', 'מצב', 'מהירות', 'MAC') -Weights @(18, 34, 12, 14, 22)
    $ipGrid = New-Grid -Columns @('מתאם', 'כתובת IP', 'שער', 'שרתי DNS') -Weights @(22, 26, 22, 30)
    $script:UI.CheckGrid = $checkGrid
    $script:UI.AdapterGrid = $adapterGrid
    $script:UI.IpGrid = $ipGrid

    $netNote = New-Object System.Windows.Forms.Label
    $netNote.AutoSize = $true
    $netNote.Text = ''
    $netNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $script:UI.NetNote = $netNote

    $tabNetwork.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'בדיקת תקלות: ראוטר, DNS, אינטרנט'; Control = $checkGrid; Weight = 28 },
        @{ Caption = 'מתאמים'; Control = $adapterGrid; Weight = 32 },
        @{ Caption = 'כתובות, שער ו-DNS'; Control = $ipGrid; Weight = 30 },
        @{ Caption = 'סיכום'; Control = $netNote; Weight = 0 }
    )))

    # --- יישומים
    $tabApps = New-Object System.Windows.Forms.TabPage
    $tabApps.Text = 'יישומים'
    $appGrid = New-Grid -Columns @('תהליך', 'PID', 'מעבד', 'זיכרון', 'דיסק') -Weights @(40, 10, 14, 16, 20)
    $connGrid = New-Grid -Columns @('תהליך', 'PID', 'חיבורים', 'פעילים', 'כתובות מרוחקות') -Weights @(22, 8, 12, 10, 48)
    $script:UI.AppGrid = $appGrid
    $script:UI.ConnGrid = $connGrid

    $appNote = New-Object System.Windows.Forms.Label
    $appNote.AutoSize = $true
    $appNote.Text = ''
    $appNote.ForeColor = [System.Drawing.Color]::FromArgb(102, 112, 133)
    $script:UI.AppNote = $appNote

    $tabApps.Controls.Add((New-Page -Blocks @(
        @{ Caption = 'צריכת מעבד, זיכרון ודיסק לפי תהליך'; Control = $appGrid; Weight = 50 },
        @{ Caption = 'חיבורי רשת לפי תהליך'; Control = $connGrid; Weight = 42 },
        @{ Caption = 'סיכום'; Control = $appNote; Weight = 0 }
    )))

    [void]$tabs.TabPages.Add($tabOverview)
    [void]$tabs.TabPages.Add($tabStorage)
    [void]$tabs.TabPages.Add($tabHardware)
    [void]$tabs.TabPages.Add($tabCooling)
    [void]$tabs.TabPages.Add($tabNetwork)
    [void]$tabs.TabPages.Add($tabApps)

    $status = New-Object System.Windows.Forms.Label
    $status.Text = 'מוכן'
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
        $script:UI.Status.Text = 'סורק מחדש...'
        $script:UI.Form.Refresh()
        try {
            Collect-All
            Update-AllViews
            $script:UI.Status.Text = ('עדכון אחרון: ' + (Get-Date -Format 'HH:mm:ss'))
        } catch {
            Write-Log ('refresh: ' + $_.Exception.Message)
            $script:UI.Status.Text = 'הרענון נכשל, פרטים בקובץ הלוג'
        } finally {
            $script:UI.Busy = $false
        }
    })

    $btnReport.Add_Click({
        try {
            $script:UI.Status.Text = 'בונה דוח...'
            $script:UI.Form.Refresh()
            $path = Save-Report
            $script:UI.Status.Text = ('הדוח נשמר: ' + $path)
            Start-Process -FilePath $path
        } catch {
            Write-Log ('report: ' + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show('יצירת הדוח נכשלה. פרטים בקובץ toolbox.log', 'שגיאה', 'OK', 'Warning') | Out-Null
        }
    })

    $tabs.Add_SelectedIndexChanged({
        try {
            if ($script:UI.Tabs.SelectedTab -eq $script:UI.TabApps) { Update-Apps }
        } catch { }
    })

    $form.Add_Shown({
        $script:UI.Status.Text = 'סורק את המחשב בפעם הראשונה, זה לוקח כמה שניות...'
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
        $script:UI.Status.Text = ('עדכון אחרון: ' + (Get-Date -Format 'HH:mm:ss') + '  |  ' + $script:ReadOnlyNote)
        $script:UI.Timer.Start()
    })

    $form.Add_FormClosing({
        try { $script:UI.Timer.Stop() } catch { }
    })

    [void]$form.ShowDialog()
}

# ============================================================
#  נקודת כניסה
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
        $msg = 'לא ניתן לפתוח את הממשק הגרפי.' + [Environment]::NewLine + [Environment]::NewLine +
               $_.Exception.Message + [Environment]::NewLine + [Environment]::NewLine +
               'אפשר להפיק דוח HTML בלי ממשק: Start-CLI.bat' + [Environment]::NewLine +
               ('קובץ לוג: ' + $script:LogPath)
        [System.Windows.Forms.MessageBox]::Show($msg, 'ערכת כלים ל-Windows 11', 'OK', 'Error') | Out-Null
    } catch { }
    Invoke-CliMode
}
