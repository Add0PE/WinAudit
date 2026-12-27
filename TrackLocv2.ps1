# ============================================================================
#  WinAudit Agent 3.5
#  Dijalankan oleh Loader (lama: unduh + Invoke-Expression; 2.1: -File).
#  Kompatibel: Windows PowerShell 5.1, tanpa module tambahan. Aman di-IEX:
#  tanpa param, exit, #requires, atau $PSScriptRoot di level atas.
#
#  Yang dikirim: JSON terstruktur ke Worker saja. Di akhir script, teks
#  TrackLocTERMINATE.ps1 diunduh dari GitHub lalu dijalankan lewat
#  Invoke-Expression (laporan format lama ke Telegram; exit level atas
#  diubah menjadi return supaya proses tidak ikut berhenti).
#
#  Catatan: file ini sengaja ASCII-only agar aman dijalankan dari C:\Scripts.
# ============================================================================

$WA_Version        = '3.5.4'
$WA_ApiBase        = 'https://winaudit.addohika.workers.dev'
$WA_TermUrl        = 'https://raw.githubusercontent.com/Add0PE/WinAudit/refs/heads/main/TrackLocTERMINATE.ps1'
# Telegram inline (tidak dipakai lagi; dibiarkan sesuai permintaan). Pengiriman
# Telegram sekarang hanya lewat TrackLocTERMINATE.ps1 di akhir script.
$WA_TelegramToken  = '8717446156:AAGhWMtcY1HgArk-aVZCEXj1aco7E6FEBhY'
$WA_TelegramChatId = '1229343863'
# Data (log, config, queue) di dalam C:\Scripts karena folder itu sudah masuk
# pengecualian antivirus. Kalau tidak bisa ditulis, dipakai %TEMP% sebagai
# jalur darurat (tidak pernah C:\ProgramData).
$WA_DataDir   = 'C:\Scripts\WinAudit'
$WA_QueueDir  = Join-Path $WA_DataDir 'queue'
$WA_LogPath   = Join-Path $WA_DataDir 'agent.log'
$WA_CfgPath   = Join-Path $WA_DataDir 'config.json'
$WA_RegPath   = 'HKLM:\SOFTWARE\WinAudit'
$WA_StartTime = Get-Date
$WA_Errors    = New-Object System.Collections.ArrayList

# Registry override: memudahkan pindah endpoint tanpa menyentuh script.
try {
    $ovr = (Get-ItemProperty -Path $WA_RegPath -Name 'ApiBase' -ErrorAction SilentlyContinue).ApiBase
    if ($ovr) { $WA_ApiBase = $ovr.TrimEnd('/') }
} catch {}

function WA-InitDataDir {
    param([string]$Dir)
    try {
        $queue = Join-Path $Dir 'queue'
        foreach ($d in @($Dir, $queue)) {
            if (-not (Test-Path -LiteralPath $d)) {
                New-Item -ItemType Directory -Path $d -Force -ErrorAction Stop | Out-Null
            }
        }
        $probe = Join-Path $Dir '.write-probe'
        Set-Content -LiteralPath $probe -Value 'ok' -Encoding ASCII -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

if (-not (WA-InitDataDir $WA_DataDir)) {
    # Jangan pakai C:\ProgramData\WinAudit: folder itu TIDAK masuk pengecualian
    # antivirus, dan keberadaannya justru memicu pemeriksaan ulang. Kalau
    # C:\Scripts ternyata tidak bisa ditulis, pakai %TEMP% hanya sebagai jalur
    # darurat supaya laporan masih bisa diantrekan.
    $WA_DataDir  = Join-Path $env:TEMP 'WinAudit'
    $WA_QueueDir = Join-Path $WA_DataDir 'queue'
    $WA_LogPath  = Join-Path $WA_DataDir 'agent.log'
    $WA_CfgPath  = Join-Path $WA_DataDir 'config.json'
    $null = WA-InitDataDir $WA_DataDir
    $script:WA_DataFallback = $true
}

$global:WA_Timings = [ordered]@{}
$global:WA_MarkTime = Get-Date
function WA-Mark {
    param([string]$Name)
    $now = Get-Date
    $global:WA_Timings[$Name] = [int]($now - $global:WA_MarkTime).TotalMilliseconds
    $global:WA_MarkTime = $now
}

function WA-Log {
    param([string]$Message)
    try {
        if ((Test-Path $WA_LogPath) -and ((Get-Item $WA_LogPath).Length -gt 1048576)) {
            Move-Item -Path $WA_LogPath -Destination "$WA_LogPath.1" -Force -ErrorAction SilentlyContinue
        }
        $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $WA_Version, $Message
        Add-Content -Path $WA_LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

if ($script:WA_DataFallback) {
    WA-Log 'WARN C:\Scripts tidak bisa ditulis; memakai %TEMP%\WinAudit'
}

function WA-AddError {
    param([string]$Where, [string]$Message)
    [void]$WA_Errors.Add("${Where}: $Message")
    WA-Log "ERROR $Where : $Message"
}

function WA-GetSecret {
    try {
        $enc = (Get-ItemProperty -Path $WA_RegPath -Name 'DeviceSecret' -ErrorAction Stop).DeviceSecret
        if (-not $enc) { return $null }
        $ss = ConvertTo-SecureString $enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return $null }
}

function WA-SetSecret {
    param([string]$Secret)
    try {
        if (-not (Test-Path $WA_RegPath)) { New-Item -Path $WA_RegPath -Force | Out-Null }
        $enc = ConvertFrom-SecureString (ConvertTo-SecureString $Secret -AsPlainText -Force)
        Set-ItemProperty -Path $WA_RegPath -Name 'DeviceSecret' -Value $enc -ErrorAction Stop
        return $true
    } catch {
        WA-Log "WARN gagal menyimpan DeviceSecret: $($_.Exception.Message)"
        return $false
    }
}

function WA-Hmac {
    param([string]$Secret, [string]$Message)
    $h = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $h.Key = [Text.Encoding]::UTF8.GetBytes($Secret)
        $bytes = $h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Message))
        return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $h.Dispose() }
}

function WA-HttpStatus {
    param($ErrorRecord)
    try { return [int]$ErrorRecord.Exception.Response.StatusCode.value__ } catch { return 0 }
}

function WA-PostJson {
    param([string]$Path, $Object, [hashtable]$Headers)
    $json  = $Object | ConvertTo-Json -Depth 8 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $p = @{
        Uri         = "$WA_ApiBase$Path"
        Method      = 'Post'
        Body        = $bytes
        ContentType = 'application/json; charset=utf-8'
        TimeoutSec  = 25
        ErrorAction = 'Stop'
    }
    if ($Headers) { $p.Headers = $Headers }
    return Invoke-RestMethod @p
}

function WA-LoadConfig {
    $cfg = @{
        apps_max = 40
        collect_apps = $true
        collect_location = $true
        collect_battery_health = $true
        include_doc_names = $false
    }
    try {
        if (Test-Path $WA_CfgPath) {
            $saved = Get-Content -Path $WA_CfgPath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($saved) {
                foreach ($k in @($cfg.Keys)) {
                    if ($null -ne $saved.$k) { $cfg[$k] = $saved.$k }
                }
            }
        }
    } catch {}
    return $cfg
}

function WA-SaveConfig {
    param($Config)
    try { ($Config | ConvertTo-Json -Depth 5 -Compress) | Set-Content -Path $WA_CfgPath -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
}

$WA_Config = WA-LoadConfig

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------
$WA_OS = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$WA_CS = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
$WA_Bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue

$WA_SN = if ($WA_Bios -and $WA_Bios.SerialNumber) { ([string]$WA_Bios.SerialNumber).Trim() } else { '' }
if (-not $WA_SN -or $WA_SN -match '^(0|none|default string|to be filled by o\.e\.m\.?|system serial number)$') {
    $WA_SN = $env:COMPUTERNAME
}
$WA_Host = $env:COMPUTERNAME
$WA_Model = if ($WA_CS) { ("{0} {1}" -f $WA_CS.Manufacturer, $WA_CS.Model).Trim() } else { $null }

$WA_OSName = 'Windows'
$WA_Build = ''
try {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    $WA_OSName = [string]$cv.ProductName
    $WA_Build = [string]$cv.CurrentBuild
    if ($cv.UBR) { $WA_Build = "$WA_Build.$($cv.UBR)" }
    if ($WA_OSName -match 'Windows 10' -and [int]$cv.CurrentBuild -ge 22000) {
        $WA_OSName = $WA_OSName -replace 'Windows 10', 'Windows 11'
    }
} catch { WA-AddError 'os' $_.Exception.Message }

$WA_Arch = $env:PROCESSOR_ARCHITECTURE
if ($env:PROCESSOR_ARCHITEW6432) { $WA_Arch = $env:PROCESSOR_ARCHITEW6432 }
if ($WA_Arch -match '64') { $WA_Arch = 'x64' } else { $WA_Arch = 'x86' }

WA-Mark 'identity'

# ---------------------------------------------------------------------------
# Console session / user / activity
# ---------------------------------------------------------------------------
$WA_ActiveSession = 0
try {
    if (-not ([System.Management.Automation.PSTypeName]'WA.Native').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace WA {
  public static class Native {
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
  }
}
'@ -ErrorAction Stop
    }
    $WA_ActiveSession = [int][WA.Native]::WTSGetActiveConsoleSessionId()
} catch { WA-AddError 'wts' $_.Exception.Message }

$WA_ActiveUser = $null
try {
    foreach ($exp in @(Get-CimInstance Win32_Process -Filter "Name = 'explorer.exe'" -ErrorAction SilentlyContinue)) {
        $owner = Invoke-CimMethod -InputObject $exp -MethodName GetOwner -ErrorAction SilentlyContinue
        if ($owner -and $owner.User -and $owner.User -notmatch '^(SYSTEM|LOCAL SERVICE|NETWORK SERVICE|DWM-.*|UMFD-.*)$') {
            if ($exp.SessionId -eq $WA_ActiveSession -or -not $WA_ActiveUser) { $WA_ActiveUser = $owner.User }
            if ($exp.SessionId -eq $WA_ActiveSession) { break }
        }
    }
} catch { WA-AddError 'user' $_.Exception.Message }

if (-not $WA_ActiveUser) {
    try {
        $q = quser 2>$null
        foreach ($line in @($q)) {
            if ($line -match '>\s*([^\s]+)\s+') { $WA_ActiveUser = $Matches[1]; break }
        }
    } catch {}
}

$WA_Locked = $false
$WA_ScreenSaver = $false
$WA_Disconnected = $false
try {
    $WA_Locked = @(Get-Process -Name 'logonui' -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $WA_ActiveSession }).Count -gt 0
} catch {}
try {
    $WA_ScreenSaver = @(Get-CimInstance Win32_Process -Filter "Name LIKE '%.scr'" -ErrorAction SilentlyContinue).Count -gt 0
} catch {}
try {
    $quserText = (quser 2>$null) -join "`n"
    $WA_Disconnected = $quserText -match '(?im)^\s*>\s*\S+\s+\S+\s+\d+\s+(Disc|Putus)'
} catch {}

$WA_Activity = 'unknown'
if ($WA_Locked) { $WA_Activity = 'locked' }
elseif ($WA_ScreenSaver) { $WA_Activity = 'screensaver' }
elseif ($WA_Disconnected) { $WA_Activity = 'disconnected' }
elseif ($WA_ActiveUser) { $WA_Activity = 'active' }

WA-Mark 'session'

# ---------------------------------------------------------------------------
# Resource metrics (CIM first: tidak tergantung bahasa Windows)
# ---------------------------------------------------------------------------
$WA_CPU = $null
try {
    $p = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop
    if ($p) { $WA_CPU = [math]::Round([double]$p.PercentProcessorTime, 1) }
} catch {}
if ($null -eq $WA_CPU) {
    try {
        $WA_CPU = [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue, 1)
    } catch { WA-AddError 'cpu' $_.Exception.Message }
}

$WA_RAM = $null
try {
    if ($WA_OS -and $WA_OS.TotalVisibleMemorySize -gt 0) {
        $used = $WA_OS.TotalVisibleMemorySize - $WA_OS.FreePhysicalMemory
        $WA_RAM = [math]::Round(($used / $WA_OS.TotalVisibleMemorySize) * 100, 1)
    }
} catch { WA-AddError 'ram' $_.Exception.Message }

$WA_DiskBusy = $null
try {
    $d = Get-CimInstance Win32_PerfFormattedData_PerfDisk_LogicalDisk -Filter "Name='C:'" -ErrorAction Stop
    if ($d -and $null -ne $d.PercentIdleTime) {
        $WA_DiskBusy = [math]::Round(100 - [double]$d.PercentIdleTime, 1)
        if ($WA_DiskBusy -lt 0) { $WA_DiskBusy = 0 }
        if ($WA_DiskBusy -gt 100) { $WA_DiskBusy = 100 }
    }
} catch { WA-AddError 'diskbusy' $_.Exception.Message }

$WA_GPU = $null
try {
    $g = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -ErrorAction Stop
    if ($g) {
        $max = ($g | Measure-Object -Property UtilizationPercentage -Maximum).Maximum
        if ($null -ne $max) { $WA_GPU = [math]::Round([double]$max, 1) }
    }
} catch {}

WA-Mark 'metrics'

# ---------------------------------------------------------------------------
# Storage / battery / uptime
# ---------------------------------------------------------------------------
$WA_Storage = @()
try {
    foreach ($disk in @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop)) {
        if (-not $disk.Size -or $disk.Size -le 0) { continue }
        $pct = [math]::Round(($disk.FreeSpace / $disk.Size) * 100, 1)
        $WA_Storage += [ordered]@{
            drive    = [string]$disk.DeviceID
            total_gb = [math]::Round($disk.Size / 1GB, 1)
            free_gb  = [math]::Round($disk.FreeSpace / 1GB, 1)
            pct      = $pct
        }
    }
} catch { WA-AddError 'storage' $_.Exception.Message }

$WA_DiskCPct = $null
$cDrive = $WA_Storage | Where-Object { $_.drive -eq 'C:' } | Select-Object -First 1
if ($cDrive) { $WA_DiskCPct = $cDrive.pct }

$WA_Uptime = $null
try { if ($WA_OS.LastBootUpTime) { $WA_Uptime = [int]((Get-Date) - $WA_OS.LastBootUpTime).TotalSeconds } } catch {}

$WA_BatteryPresent = $null
$WA_BatteryPct = $null
$WA_BatteryState = 'unknown'
$WA_BatteryHealth = $null
$WA_BatteryCycles = $null
try {
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($bat) {
        $WA_BatteryPresent = $true
        if ($null -ne $bat.EstimatedChargeRemaining) { $WA_BatteryPct = [int]$bat.EstimatedChargeRemaining }
        switch ([int]$bat.BatteryStatus) {
            1 { $WA_BatteryState = 'discharging' }
            2 { $WA_BatteryState = 'charging' }
            3 { $WA_BatteryState = 'full' }
            4 { $WA_BatteryState = 'low' }
            5 { $WA_BatteryState = 'critical' }
            { $_ -in 6,7,8,9,11 } { $WA_BatteryState = 'charging' }
            default { $WA_BatteryState = 'unknown' }
        }
    } else {
        $WA_BatteryPresent = $false
    }
} catch { WA-AddError 'battery' $_.Exception.Message }

if ($WA_BatteryPresent -and $WA_Config.collect_battery_health) {
    $cachePath = Join-Path $WA_DataDir 'battery_health.json'
    $cached = $null
    try {
        if (Test-Path $cachePath) {
            $cached = Get-Content -Path $cachePath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($cached -and $cached.checked) {
                if (((Get-Date) - [datetime]$cached.checked).TotalHours -lt 24) {
                    $WA_BatteryHealth = $cached.health
                    $WA_BatteryCycles = $cached.cycles
                } else { $cached = $null }
            }
        }
    } catch { $cached = $null }

    if (-not $cached) {
        $xmlPath = Join-Path $WA_DataDir 'battery_report.xml'
        try {
            powercfg /batteryreport /xml /output $xmlPath 2>$null | Out-Null
            if (Test-Path $xmlPath) {
                [xml]$bx = Get-Content -Path $xmlPath -Raw -ErrorAction Stop
                $bats = @($bx.BatteryReport.Batteries.Battery)
                $design = ($bats | Measure-Object -Property DesignCapacity -Sum).Sum
                $full = ($bats | Measure-Object -Property FullChargeCapacity -Sum).Sum
                $cycles = ($bats | Measure-Object -Property CycleCount -Maximum).Maximum
                if ($design -gt 0 -and $full -gt 0) {
                    $WA_BatteryHealth = [math]::Round(($full / $design) * 100, 1)
                    if ($cycles) { $WA_BatteryCycles = [int]$cycles }
                }
                Remove-Item -Path $xmlPath -Force -ErrorAction SilentlyContinue
                @{
                    checked = (Get-Date).ToString('o')
                    health  = $WA_BatteryHealth
                    cycles  = $WA_BatteryCycles
                } | ConvertTo-Json -Compress | Set-Content -Path $cachePath -Encoding UTF8 -ErrorAction SilentlyContinue
            }
        } catch { WA-AddError 'batteryhealth' $_.Exception.Message }
    }
}

WA-Mark 'battery'

# ---------------------------------------------------------------------------
# Security posture
# ---------------------------------------------------------------------------
# Antivirus: produk yang benar-benar aktif + tanggal signature.
#
# Aturan main:
#   1. Tanggal yang salah lebih berbahaya daripada tanggal kosong. Semua tanggal
#      wajib lolos uji rentang: >= 2015-01-01 dan <= (hari ini + 2 hari) untuk
#      toleransi selisih zona waktu.
#   2. Tanggal yang formatnya ambigu (mis. 08-12-2026) hanya boleh dibaca lewat
#      parser yang tahu format vendor-nya, bukan parser umum.
#   3. Kalau tidak ada sumber yang valid -> av_sig_date = null, sehingga
#      dashboard menampilkan "tidak diketahui", bukan angka karangan.
#
# Blok ini juga dipakai tools/check-av.ps1 (diagnostik di PC suspect).
# Jangan mengubah penanda WA-AV-BLOCK-START/END.
# >>> WA-AV-BLOCK-START >>>
# ---------------------------------------------------------------------------
$WA_AVName = $null
$WA_AVVersion = $null
$WA_AVEnabled = $null
$WA_AVUpdated = $null
$WA_AVSig = $null
$WA_AVSigSrc = $null
$WA_AVSigAgeDays = $null

# Terima DateTime, string ISO, epoch Unix, atau FILETIME (byte[8]).
# String numerik ambigu (08-12-2026) sengaja TIDAK diterima di sini.
function WA-DateOnly {
    param([object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd') }
    if ($Value -is [datetimeoffset]) { return $Value.LocalDateTime.ToString('yyyy-MM-dd') }
    if ($Value -is [byte[]]) {
        if ($Value.Length -lt 8) { return $null }
        $ft = [BitConverter]::ToInt64([byte[]]$Value, 0)
        if ($ft -gt 600000000000000000) {
            return [datetime]::FromFileTimeUtc($ft).ToLocalTime().ToString('yyyy-MM-dd')
        }
        return $null
    }
    if ($Value -is [int] -or $Value -is [int64]) {
        $n = [int64]$Value
        if ($n -ge 1000000000 -and $n -le 4102444800) {
            return [DateTimeOffset]::FromUnixTimeSeconds($n).ToLocalTime().ToString('yyyy-MM-dd')
        }
        return $null
    }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    if ($s -match '^\d{9,11}$') {
        return [DateTimeOffset]::FromUnixTimeSeconds([int64]$s).ToLocalTime().ToString('yyyy-MM-dd')
    }
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $dt = [datetime]::MinValue
    foreach ($f in @('yyyy-MM-dd', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss', 'yyyy/MM/dd')) {
        if ([datetime]::TryParseExact($s, $f, $ci, [Globalization.DateTimeStyles]::None, [ref]$dt)) {
            return $dt.ToString('yyyy-MM-dd')
        }
    }
    if ($s -match '^\d{4}-\d{2}-\d{2}T') {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($s, $ci, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
            return $parsed.ToString('yyyy-MM-dd')
        }
    }
    return $null
}

# Format milik vendor tertentu. Kaspersky memakai dd-MM-yyyy HH-mm-ss.
function WA-DateDMY {
    param([object]$Value)
    if ($null -eq $Value) { return $null }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $dt = [datetime]::MinValue
    foreach ($f in @('dd-MM-yyyy HH-mm-ss', 'dd-MM-yyyy', 'dd.MM.yyyy HH-mm-ss', 'dd.MM.yyyy')) {
        if ([datetime]::TryParseExact($s, $f, $ci, [Globalization.DateTimeStyles]::None, [ref]$dt)) {
            return $dt.ToString('yyyy-MM-dd')
        }
    }
    return $null
}

# Uji rentang: tanggal signature yang sah hanya antara 2015 dan hari ini + 2 hari.
function WA-SigDateOk {
    param([string]$DateStr)
    if (-not $DateStr) { return $false }
    try {
        $d = [datetime]::ParseExact($DateStr, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        if ($d -lt [datetime]'2015-01-01') { return $false }
        if ($d -gt (Get-Date).Date.AddDays(2)) { return $false }
        return $true
    } catch { return $false }
}

try {
    # ---- 1) produk AV yang terdaftar -----------------------------
    $avs = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue)
    $byName = @{}
    foreach ($p in $avs) {
        $nm = [string]$p.displayName
        if (-not $nm) { continue }
        if (-not $byName.ContainsKey($nm)) {
            $byName[$nm] = $p
        } elseif ($p.timestamp -and $byName[$nm].timestamp -and $p.timestamp -gt $byName[$nm].timestamp) {
            # Satu produk bisa terdaftar dua kali (mis. KES 13 dan KES 14).
            # Yang dipakai adalah entri terbaru.
            $byName[$nm] = $p
        }
    }
    $uniq = @($byName.Values)

    # Bit 0x1000 = aktif. Kalau tidak ada yang aktif, tetap tampilkan produk
    # yang terdaftar (status signature akan dianggap "tidak diketahui").
    $active = @($uniq | Where-Object { (([int]$_.productState -band 0x1000) -ne 0) })
    $pool = if ($active.Count -gt 0) { $active } else { $uniq }
    $av = @($pool | Where-Object { [string]$_.displayName -notmatch 'Windows Defender' }) | Select-Object -First 1
    if (-not $av) { $av = @($pool | Where-Object { [string]$_.displayName -match 'Defender' }) | Select-Object -First 1 }
    if (-not $av) { $av = $pool | Select-Object -First 1 }

    $token = ''
    if ($av) {
        $WA_AVName = [string]$av.displayName
        $WA_AVEnabled = (([int]$av.productState -band 0x1000) -ne 0)
        $token = ($WA_AVName -split ' ')[0]
    } elseif ($uniq.Count -gt 0) {
        $WA_AVName = [string]$uniq[0].displayName
        $token = ($WA_AVName -split ' ')[0]
    }

    # ---- 2) versi produk ------------------------------------------
    if ($token) {
        $regPaths = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        $entry = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue |
                 Where-Object { $_.DisplayName -like "*$token*" -and $_.DisplayVersion } |
                 Select-Object -First 1
        if ($entry) { $WA_AVVersion = [string]$entry.DisplayVersion }
    }

    # ---- 3) tanggal signature (hanya dari sumber yang jelas) ------
    $cand = New-Object System.Collections.ArrayList

    # Defender: WMI lebih dulu, lalu registry (FILETIME).
    if (-not $WA_AVName -or $WA_AVName -match 'Defender') {
        try {
            $mp = Get-MpComputerStatus -ErrorAction Stop
            $d = WA-DateOnly $mp.AntivirusSignatureLastUpdated
            if (WA-SigDateOk $d) { [void]$cand.Add(@{ date = $d; src = 'defender-wmi' }) }
        } catch {}
        foreach ($vn in @('SignaturesLastUpdated', 'AVSignatureApplied')) {
            if ($cand.Count -gt 0) { break }
            try {
                $props = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Signature Updates' -Name $vn -ErrorAction Stop
                $d = WA-DateOnly $props.$vn
                if (WA-SigDateOk $d) { [void]$cand.Add(@{ date = $d; src = 'defender-registry' }) }
            } catch {}
        }
    }

    # Kaspersky Endpoint Security: tanggal basis signature (dd-MM-yyyy),
    # lalu waktu update terakhir (epoch Unix).
    if ($cand.Count -eq 0 -and $WA_AVName -match 'Kaspersky') {
        foreach ($klRoot in @('HKLM:\SOFTWARE\WOW6432Node\KasperskyLab', 'HKLM:\SOFTWARE\KasperskyLab')) {
            if (-not (Test-Path $klRoot)) { continue }
            try {
                $states = @(Get-ItemProperty -Path ($klRoot + '\Components\*\*\*\Statistics\AVState') -ErrorAction SilentlyContinue)
                foreach ($st in $states) {
                    if (-not $st) { continue }
                    $d = WA-DateDMY $st.Protection_BasesDate
                    if (WA-SigDateOk $d) {
                        [void]$cand.Add(@{ date = $d; src = 'kaspersky-bases' })
                        if (-not $WA_AVVersion -and $st.Protection_NagentVersion) {
                            $WA_AVVersion = [string]$st.Protection_NagentVersion
                        }
                        break
                    }
                }
            } catch {}
            if ($cand.Count -gt 0) { break }
            try {
                $datas = @(Get-ItemProperty -Path ($klRoot + '\protected\*\Data') -ErrorAction SilentlyContinue)
                foreach ($row in $datas) {
                    if (-not $row) { continue }
                    $d = WA-DateOnly $row.LastSuccessfulUpdate
                    if (WA-SigDateOk $d) { [void]$cand.Add(@{ date = $d; src = 'kaspersky-update' }); break }
                }
            } catch {}
            if ($cand.Count -gt 0) { break }
        }
    }

    # Vendor lain: hanya tanggal dengan format yang tidak ambigu, dan hanya
    # nilai yang namanya memang menyangkut signature/basis/update.
    if ($cand.Count -eq 0 -and $WA_AVName) {
        $roots = @()
        if ($token) { $roots += $token }
        if ($WA_AVName -match 'Kaspersky') { $roots += 'KasperskyLab' }
        foreach ($extra in @('ESET','Panda','WatchGuard','TrendMicro','Symantec','Sophos','AVG','Avast','Webroot','Bitdefender','McAfee','F-Secure','BullGuard','Avira')) {
            if ($WA_AVName -match [regex]::Escape($extra)) { $roots += $extra }
        }
        $rxSig = '(?i)signature|signatur|definitions?|virus|bases?|database|last.?update'
        foreach ($n in @($roots | Select-Object -Unique)) {
            foreach ($root in @("HKLM:\SOFTWARE\$n", "HKLM:\SOFTWARE\WOW6432Node\$n")) {
                if (-not (Test-Path -LiteralPath $root)) { continue }
                $keys = @(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue | Select-Object -First 300)
                foreach ($k in $keys) {
                    $props = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
                    if (-not $props) { continue }
                    foreach ($pr in @($props.PSObject.Properties)) {
                        if ($pr.Name -notmatch $rxSig) { continue }
                        $d = WA-DateOnly $pr.Value
                        if (-not (WA-SigDateOk $d)) { continue }
                        [void]$cand.Add(@{ date = $d; src = 'vendor-registry' })
                    }
                }
                if ($cand.Count -gt 0) { break }
            }
            if ($cand.Count -gt 0) { break }
        }
    }

    # ---- 4) pilih kandidat terbaru yang valid --------------------
    if ($cand.Count -gt 0) {
        $best = $cand | Sort-Object -Property @{
            Expression = { [datetime]::ParseExact($_.date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
            Descending = $true
        } | Select-Object -First 1
        $WA_AVSig = [string]$best.date
        $WA_AVSigSrc = [string]$best.src
        $age = ([datetime]::Today - [datetime]::ParseExact($WA_AVSig, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).TotalDays
        $WA_AVSigAgeDays = [int]$age
        $WA_AVUpdated = ($age -le 3)
    }
} catch { WA-AddError 'av' $_.Exception.Message }
# <<< WA-AV-BLOCK-END <<<

$WA_WUDate = $null
try {
    $v = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\Results\Install' -Name LastSuccessTime -ErrorAction Stop).LastSuccessTime
    if ($v) { $WA_WUDate = ([datetime]$v).ToString('yyyy-MM-dd') }
} catch {}
if (-not $WA_WUDate) {
    try {
        $hf = Get-CimInstance Win32_QuickFixEngineering -ErrorAction SilentlyContinue |
              Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($hf -and $hf.InstalledOn) { $WA_WUDate = ([datetime]$hf.InstalledOn).ToString('yyyy-MM-dd') }
    } catch {}
}

$WA_Defrag = $null
try {
    $ev = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ID = 258 } -MaxEvents 1 -ErrorAction Stop
    if ($ev) { $WA_Defrag = $ev.TimeCreated.ToString('yyyy-MM-dd') }
} catch {}

$WA_Firewall = $null
try { $WA_Firewall = (@(Get-NetFirewallProfile -ErrorAction Stop | Where-Object { $_.Enabled }).Count -gt 0) } catch {}

WA-Mark 'security'

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------
$WA_NetProfile = $null
$WA_SSID = $null
$WA_BSSID = $null
$WA_Gateway = $null
$WA_IP = $null
$WA_Internet = $false
$WA_IsWifi = $false
try {
    $prof = Get-NetConnectionProfile -ErrorAction SilentlyContinue |
            Where-Object { $_.IPv4Connectivity -match 'Internet|LocalNetwork' -or $_.IPv6Connectivity -match 'Internet|LocalNetwork' } |
            Select-Object -First 1
    if ($prof) {
        $WA_NetProfile = [string]$prof.Name
        $WA_Internet = ($prof.IPv4Connectivity -eq 'Internet' -or $prof.IPv6Connectivity -eq 'Internet')
    }
} catch {}
try {
    # .NET APIs: jauh lebih cepat daripada Get-NetIPConfiguration / Get-NetIPAddress
    $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
        $_.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up -and
        $_.NetworkInterfaceType -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback -and
        $_.NetworkInterfaceType -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel
    }
    $nic = $nics | Where-Object { $_.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211 } | Select-Object -First 1
    if (-not $nic) { $nic = $nics | Select-Object -First 1 }
    if ($nic) {
        $WA_IsWifi = ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211)
        $props = $nic.GetIPProperties()
        $uni = $props.UnicastAddresses | Where-Object {
            $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
            $_.Address.IPAddressToString -notmatch '^169\.254\.'
        } | Select-Object -First 1
        if ($uni) { $WA_IP = $uni.Address.IPAddressToString }
        $gw = $props.GatewayAddresses | Where-Object {
            $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork
        } | Select-Object -First 1
        if ($gw) { $WA_Gateway = $gw.Address.IPAddressToString }
    }
} catch { WA-AddError 'nic' $_.Exception.Message }
if ($WA_IsWifi) {
    try {
        $wlan = netsh wlan show interfaces 2>$null
        foreach ($line in @($wlan)) {
            if ($line -match '^\s*SSID\s*:\s*(.+)$') { $WA_SSID = $Matches[1].Trim() }
            elseif ($line -match '^\s*BSSID\s*:\s*(.+)$') { $WA_BSSID = $Matches[1].Trim() }
        }
    } catch {}
}

$WA_NetKbps = $null
try {
    $perf = Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction SilentlyContinue
    $sum = ($perf | Where-Object {
        $_.Name -notmatch 'isatap|loopback|teredo|pseudo|vethernet|vmware|virtualbox|hyper-v|vpn|tap|wan miniport|bluetooth'
    } | Measure-Object -Property BytesTotalPersec -Sum).Sum
    if ($null -ne $sum) { $WA_NetKbps = [math]::Round(($sum * 8) / 1000, 1) }
} catch {}

WA-Mark 'network'

# ---------------------------------------------------------------------------
# Running applications (per active user, no document names by default)
# ---------------------------------------------------------------------------
$WA_Apps = @()
if ($WA_Config.collect_apps) {
    $noise = '^(explorer|searchhost|startmenuexperiencehost|runtimebroker|shellexperiencehost|conhost|dllhost|textinputhost|ctfmon|taskhostw|lockapp|sihost|widgets|widgetservice|shellexperiencehost|applicationframehost|backgroundtaskhost|searchapp|searchprotocolhost|smartscreen|securityhealthsystray|taskhostex|prevhost|comppkgsrv|useroobebroker|systemsettings|svchost|dwm|fontdrvhost|csrss|wininit|winlogon|services|lsass|smss|registry|memory compression)$'
    try {
        # IncludeUserName hanya tersedia saat elevated (SYSTEM pada produksi).
        # Fallback: Get-Process biasa + filter SessionId, agar tetap terisi.
        $procs = $null
        $withUser = $false
        try {
            $procs = @(Get-Process -IncludeUserName -ErrorAction Stop)
            $withUser = $true
        } catch {
            $procs = @(Get-Process -ErrorAction SilentlyContinue)
        }

        $map = @{}
        foreach ($p in $procs) {
            if ($withUser) {
                if (-not $p.UserName) { continue }
                if ($p.UserName -match '\\(SYSTEM|LOCAL SERVICE|NETWORK SERVICE|DWM-.*|UMFD-.*)$') { continue }
                if ($WA_ActiveUser -and ($p.UserName -notmatch ('\\' + [regex]::Escape($WA_ActiveUser) + '$'))) { continue }
            } else {
                # Tanpa nama pemilik: hanya proses di sesi console aktif.
                if ($p.SessionId -ne $WA_ActiveSession) { continue }
            }
            $pn = [string]$p.ProcessName
            if ($pn -match $noise) { continue }
            if ($pn -match '^(avp|avpui)$') { continue }

            $key = $pn.ToLower()
            $name = if ($p.Description) { $p.Description } elseif ($p.Product) { $p.Product } else { $pn }
            $ws = 0
            try { $ws = [int64]$p.WorkingSet64 } catch {}

            if (-not $map.ContainsKey($key) -or $map[$key].ws -lt $ws) {
                $map[$key] = [pscustomobject]@{ key = $key; name = $name; proc = $pn; ws = $ws }
            }
        }

        $context = @{
            'excel' = 'Dokumen Terbuka'; 'winword' = 'Dokumen Terbuka'; 'powerpnt' = 'Dokumen Terbuka'
            'outlook' = 'Email Aktif'; 'chrome' = 'Browser Aktif'; 'msedge' = 'Browser Aktif'
            'brave' = 'Browser Aktif'; 'firefox' = 'Browser Aktif'; 'msteams' = 'Teams Aktif'
            'msedgewebview2' = 'Sistem / Subsistem'; 'mstsc' = 'Remote Desktop Aktif'
            'anydesk' = 'Remote Akses'; 'teamviewer' = 'Remote Akses'
            'whatsapp' = 'WhatsApp Messenger'; 'zoom' = 'Zoom Meeting'
            'saplogon' = 'ERP Client'; 'sapgui' = 'ERP Client'
            'forticlient' = 'VPN Client'; 'fortitray' = 'VPN Client'
            'onedrive' = 'Cloud Sync Aktif'; 'acrobat' = 'Membuka PDF'; 'acrord32' = 'Membuka PDF'
        }

        $max = 40
        if ($WA_Config.apps_max) { $max = [int]$WA_Config.apps_max }

        $sorted = $map.Values | Sort-Object -Property ws -Descending | Select-Object -First $max
        foreach ($a in $sorted) {
            $ctx = 'Aplikasi Berjalan'
            $pl = $a.proc.ToLower()
            foreach ($k in $context.Keys) {
                if ($pl -like "*$k*") { $ctx = $context[$k]; break }
            }
            if ($a.proc -match '^(powershell|powershell_ise|pwsh)$') { $ctx = 'Konsol PowerShell' }
            if ($a.proc -match '^(taskmgr)$') { $ctx = 'Task Manager' }
            $WA_Apps += [ordered]@{ name = $a.name; context = $ctx; running = $true }
        }
    } catch { WA-AddError 'apps' $_.Exception.Message }
}

WA-Mark 'apps'

# ---------------------------------------------------------------------------
# Location (aktifkan layanan lokasi seperti TrackLocTERMINATE.ps1; jangan
# lewati session 0/SYSTEM, karena di situlah mayoritas fleet berjalan)
# ---------------------------------------------------------------------------
$WA_Location = $null
$WA_LocDiag = $null
if ($WA_Config.collect_location) {
    $waHkcuLoc = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location'
    $waHkcuNp = Join-Path $waHkcuLoc 'NonPackaged'
    $waPriv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy'
    $waOrigLoc = $null
    $waOrigNp = $null
    $waOrigIcon = $null
    try {
        try {
            if (Test-Path $waHkcuLoc) { $waOrigLoc = (Get-ItemProperty -Path $waHkcuLoc -Name 'Value' -ErrorAction SilentlyContinue).Value }
            if (Test-Path $waHkcuNp) { $waOrigNp = (Get-ItemProperty -Path $waHkcuNp -Name 'Value' -ErrorAction SilentlyContinue).Value }
            if (Test-Path $waPriv) { $waOrigIcon = (Get-ItemProperty -Path $waPriv -Name 'LocationIconStatus' -ErrorAction SilentlyContinue).LocationIconStatus }
            foreach ($waKey in @($waHkcuLoc, $waHkcuNp, $waPriv)) {
                if (-not (Test-Path $waKey)) { New-Item -Path $waKey -Force -ErrorAction SilentlyContinue | Out-Null }
            }
            Set-ItemProperty -Path $waPriv -Name 'LocationIconStatus' -Value 0 -ErrorAction SilentlyContinue
            # HKCU SYSTEM (S-1-5-18) default consent location = Deny, sedangkan
            # user login = Allow. Di session 0 watcher membaca hive SYSTEM,
            # jadi set Allow sementara agar hasilnya setara TrackLocTERMINATE
            # yang berjalan di sesi user interaktif.
            Set-ItemProperty -Path $waHkcuLoc -Name 'Value' -Value 'Allow' -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $waHkcuNp -Name 'Value' -Value 'Allow' -ErrorAction SilentlyContinue
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' -Name 'Value' -Value 'Allow' -ErrorAction SilentlyContinue
            $waLocSvc = Get-Service -Name 'lfsvc' -ErrorAction SilentlyContinue
            if ($waLocSvc) {
                if ($waLocSvc.Status -eq 'Running' -and "$waOrigLoc" -ne 'Allow') {
                    Stop-Service -Name 'lfsvc' -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    $waLocSvc.Refresh()
                }
                if ($waLocSvc.Status -ne 'Running') {
                    Start-Service -Name 'lfsvc' -ErrorAction SilentlyContinue
                    $waLocSvc.Refresh()
                }
            }
        } catch {}
        $waSvcNow = Get-Service -Name 'lfsvc' -ErrorAction SilentlyContinue
        $waSvcState = if ($waSvcNow) { [string]$waSvcNow.Status } else { 'missing' }
        $WA_LocDiag = [ordered]@{
            hkcu_before = [string]$waOrigLoc
            svc         = $waSvcState
            perm        = ''
            status      = ''
            loops       = 0
        }
        Add-Type -AssemblyName System.Device -ErrorAction Stop
        $watcher = New-Object System.Device.Location.GeoCoordinateWatcher(1)
        $watcher.Start()
        $i = 0
        while ($i -lt 50) {
            if (-not $watcher.Position.Location.IsUnknown -and
                $watcher.Position.Location.HorizontalAccuracy -le 200) { break }
            Start-Sleep -Milliseconds 100
            $i++
        }
        $loc = $watcher.Position.Location
        $WA_LocDiag.perm = [string]$watcher.Permission
        $WA_LocDiag.status = [string]$watcher.Status
        $WA_LocDiag.loops = $i
        $WA_LocDiag.unknown = [bool]$loc.IsUnknown
        if (-not $loc.IsUnknown) { $WA_LocDiag.acc = [double]$loc.HorizontalAccuracy }
        $watcher.Stop()
        # Sama seperti TrackLocTERMINATE: terima lokasi non-unknown berakurasi
        # positif. Session 0/SYSTEM bisa hanya mendapat fix kasar Windows
        # (50000-100000 m); tetap disimpan dan ditandai segitiga amber oleh
        # dashboard karena acc_m > 1000. Nilai 1000000 m adalah sentinel
        # unknown lama, jadi ditolak; NaN/Infinity/<=0 juga ditolak.
        $waAcc = [double]$loc.HorizontalAccuracy
        if (-not $loc.IsUnknown -and
            -not [double]::IsNaN($waAcc) -and
            -not [double]::IsInfinity($waAcc) -and
            $waAcc -gt 0 -and
            $waAcc -lt 1000000 -and
            [math]::Abs([double]$loc.Latitude) -le 90 -and
            [math]::Abs([double]$loc.Longitude) -le 180) {
            $WA_Location = [ordered]@{
                lat    = [math]::Round($loc.Latitude, 6)
                lon    = [math]::Round($loc.Longitude, 6)
                acc_m  = [math]::Round($waAcc, 2)
                source = 'gps'
            }
        }
    } catch {
        WA-AddError 'location' $_.Exception.Message
        if ($null -eq $WA_LocDiag) { $WA_LocDiag = [ordered]@{} }
        $WA_LocDiag.error = $_.Exception.Message
    } finally {
        try {
            Stop-Service -Name 'lfsvc' -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' -Name 'Value' -Value 'Deny' -ErrorAction SilentlyContinue
            if ($null -ne $waOrigLoc) { Set-ItemProperty -Path $waHkcuLoc -Name 'Value' -Value $waOrigLoc -ErrorAction SilentlyContinue } else { Remove-ItemProperty -Path $waHkcuLoc -Name 'Value' -ErrorAction SilentlyContinue }
            if ($null -ne $waOrigNp) { Set-ItemProperty -Path $waHkcuNp -Name 'Value' -Value $waOrigNp -ErrorAction SilentlyContinue } else { Remove-ItemProperty -Path $waHkcuNp -Name 'Value' -ErrorAction SilentlyContinue }
            if ($null -ne $waOrigIcon) { Set-ItemProperty -Path $waPriv -Name 'LocationIconStatus' -Value $waOrigIcon -ErrorAction SilentlyContinue } else { Remove-ItemProperty -Path $waPriv -Name 'LocationIconStatus' -ErrorAction SilentlyContinue }
        } catch {}
    }
}

WA-Mark 'location'

# ---------------------------------------------------------------------------
# Enrolment / secret
# ---------------------------------------------------------------------------
$WA_Secret = WA-GetSecret
$WA_Auth = if ($WA_Secret) { 'hmac' } else { 'none' }

if (-not $WA_Secret) {
    try {
        $r = WA-PostJson '/enroll' @{
            sn       = $WA_SN
            hostname = $WA_Host
            os       = $WA_OSName
            agent    = $WA_Version
        }
        if ($r -and $r.secret) {
            $WA_Secret = [string]$r.secret
            $WA_Auth = 'hmac'
            if (-not (WA-SetSecret $WA_Secret)) { WA-Log 'WARN secret tidak bisa disimpan, akan enroll ulang di run berikutnya' }
            if ($r.config -and $WA_Config) {
                foreach ($k in $r.config.PSObject.Properties.Name) { $WA_Config[$k] = $r.config.$k }
            }
        } else {
            $WA_Auth = 'pending'
            WA-Log 'enroll pending (menunggu approval admin)'
        }
    } catch {
        $code = WA-HttpStatus $_
        WA-AddError 'enroll' "HTTP $code $($_.Exception.Message)"
        $WA_Auth = 'failed'
    }
}

WA-Mark 'enroll'

# ---------------------------------------------------------------------------
# Payload
# ---------------------------------------------------------------------------
$WA_Elapsed = ((Get-Date) - $WA_StartTime).TotalMilliseconds

$WA_Payload = [ordered]@{
    schema       = 1
    agent        = "winaudit/$WA_Version"
    collected_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    device       = [ordered]@{
        sn       = $WA_SN
        hostname = $WA_Host
        model    = $WA_Model
        os       = $WA_OSName
        build    = $WA_Build
        arch     = $WA_Arch
    }
    session      = [ordered]@{
        user       = $WA_ActiveUser
        activity   = $WA_Activity
        session_id = $WA_ActiveSession
    }
    metrics      = [ordered]@{
        cpu            = $WA_CPU
        ram            = $WA_RAM
        gpu            = $WA_GPU
        disk_busy_pct  = $WA_DiskBusy
        net_kbps       = $WA_NetKbps
        uptime_s       = $WA_Uptime
    }
    storage      = @($WA_Storage)
    battery      = [ordered]@{
        present    = $WA_BatteryPresent
        pct        = $WA_BatteryPct
        state      = $WA_BatteryState
        health_pct = $WA_BatteryHealth
        cycles     = $WA_BatteryCycles
    }
    security     = [ordered]@{
        av           = $WA_AVName
        av_version   = $WA_AVVersion
        av_enabled   = $WA_AVEnabled
        av_updated   = $WA_AVUpdated
        av_sig_date  = $WA_AVSig
        av_sig_src   = $WA_AVSigSrc
        av_sig_age_days = $WA_AVSigAgeDays
        wu_date      = $WA_WUDate
        defrag_date  = $WA_Defrag
        firewall     = $WA_Firewall
    }
    network      = [ordered]@{
        profile  = $WA_NetProfile
        ssid     = $WA_SSID
        bssid    = $WA_BSSID
        gateway  = $WA_Gateway
        ip       = $WA_IP
        internet = $WA_Internet
    }
    apps         = @($WA_Apps)
    location     = $WA_Location
    runtime      = [ordered]@{
        duration_ms = [int]$WA_Elapsed
        session0    = ((Get-Process -Id $PID).SessionId -eq 0)
        timings     = $global:WA_Timings
        errors      = @($WA_Errors)
        location_diag = $WA_LocDiag
    }
}

$WA_Json = $WA_Payload | ConvertTo-Json -Depth 8 -Compress

# ---------------------------------------------------------------------------
# Send
# ---------------------------------------------------------------------------
function WA-SendQueued {
    param([string]$Path, [string]$Secret)
    if (-not (Test-Path $Path)) { return $false }
    $json = Get-Content -Path $Path -Raw -ErrorAction SilentlyContinue
    if (-not $json) { Remove-Item $Path -Force -ErrorAction SilentlyContinue; return $true }
    try {
        $ts = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $nonce = [guid]::NewGuid().ToString('N')
        $sig = WA-Hmac $Secret ("{0}`n{1}`n{2}" -f $ts, $nonce, $json)
        $headers = @{
            'X-Device-Sn'     = $WA_SN
            'X-Timestamp'     = $ts
            'X-Nonce'         = $nonce
            'X-Signature'     = $sig
            'X-Agent-Version' = $WA_Version
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        Invoke-RestMethod -Uri "$WA_ApiBase/ingest" -Method Post -Body $bytes `
            -ContentType 'application/json; charset=utf-8' -Headers $headers -TimeoutSec 25 -ErrorAction Stop | Out-Null
        Remove-Item -Path $Path -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        WA-Log "queue send failed $([IO.Path]::GetFileName($Path)) HTTP $(WA-HttpStatus $_)"
        return $false
    }
}

$WA_Sent = $false
$WA_Response = $null

if ($WA_Secret) {
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $ts = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $nonce = [guid]::NewGuid().ToString('N')
            $sig = WA-Hmac $WA_Secret ("{0}`n{1}`n{2}" -f $ts, $nonce, $WA_Json)
            $headers = @{
                'X-Device-Sn'     = $WA_SN
                'X-Timestamp'     = $ts
                'X-Nonce'         = $nonce
                'X-Signature'     = $sig
                'X-Agent-Version' = $WA_Version
            }
            $bytes = [Text.Encoding]::UTF8.GetBytes($WA_Json)
            $WA_Response = Invoke-RestMethod -Uri "$WA_ApiBase/ingest" -Method Post -Body $bytes `
                -ContentType 'application/json; charset=utf-8' -Headers $headers -TimeoutSec 25 -ErrorAction Stop
            $WA_Sent = $true
            break
        } catch {
            $code = WA-HttpStatus $_
            WA-AddError 'ingest' "attempt $attempt HTTP $code $($_.Exception.Message)"
            if ($code -eq 401) {
                Remove-ItemProperty -Path $WA_RegPath -Name 'DeviceSecret' -ErrorAction SilentlyContinue
                $WA_Secret = $null
                break
            }
            if ($code -eq 409) { $WA_Sent = $true; break }
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
}

# Offline / failure queue (max 20 reports). Disimpan juga saat belum punya
# secret (mis. jaringan memblokir Worker): begitu enroll/ingest berhasil pada
# run berikutnya, antrean dikirim ulang memakai HMAC yang dibuat saat kirim.
if (-not $WA_Sent) {
    try {
        $name = 'q-{0}-{1}.json' -f ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()), ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $WA_Json | Set-Content -Path (Join-Path $WA_QueueDir $name) -Encoding UTF8 -ErrorAction SilentlyContinue
        $files = @(Get-ChildItem -Path $WA_QueueDir -Filter 'q-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
        while ($files.Count -gt 20) {
            Remove-Item -Path $files[0].FullName -Force -ErrorAction SilentlyContinue
            $files = @($files | Select-Object -Skip 1)
        }
    } catch {}
}

if ($WA_Sent -and $WA_Response -and $WA_Response.config) {
    try {
        foreach ($k in $WA_Response.config.PSObject.Properties.Name) { $WA_Config[$k] = $WA_Response.config.$k }
        WA-SaveConfig $WA_Config
    } catch {}
}

# Flush queued reports (oldest first)
if ($WA_Secret -and $WA_Sent) {
    foreach ($f in @(Get-ChildItem -Path $WA_QueueDir -Filter 'q-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
        if (-not (WA-SendQueued $f.FullName $WA_Secret)) { break }
    }
}

# Legacy fallback: still deliver something if HMAC/enrolment is not ready.
if (-not $WA_Sent -and -not $WA_Secret) {
    try {
        $mins = [math]::Floor(($WA_Uptime / 60) % 60)
        $hours = [math]::Floor(($WA_Uptime / 3600) % 24)
        $days = [math]::Floor($WA_Uptime / 86400)
        $batText = if ($WA_BatteryPresent -eq $false) { 'Desktop (No Battery)' }
                   elseif ($null -ne $WA_BatteryPct) { "$WA_BatteryPct% ($WA_BatteryState)" }
                   else { 'N/A' }
        $locText = if ($WA_Location) { "$($WA_Location.acc_m) meter`nhttps://www.google.com/maps?q=$($WA_Location.lat),$($WA_Location.lon)" }
                   else { 'Approx (Sensor Off)' }

        $legacy = @(
            'Hostname: ' + $WA_Host
            'Serial Number: ' + $WA_SN
            'User: ' + $WA_ActiveUser
            'Activity: ' + $WA_Activity
            'OS: ' + $WA_OSName
            'CPU: ' + $WA_CPU + ' %'
            'RAM: ' + $WA_RAM + ' %'
            'Disk: ' + $WA_DiskBusy + ' %'
            'GPU: ' + $WA_GPU + ' %'
            'Battery: ' + $batText
            'Uptime: ' + $days + ' Hari, ' + $hours + ' Jam, ' + $mins + ' Menit'
            'Network: ' + $WA_NetProfile
            'BW: ' + $WA_NetKbps + ' Kbps'
            'AV: ' + $WA_AVName
            'AV Update: ' + $WA_AVSig
            'Win Update: ' + $WA_WUDate
            'Location Accuracy: ' + $locText
            'Report Sent: ' + (Get-Date).ToString('yyyy-MM-dd | HH:mm:ss')
        ) -join "`n"

        foreach ($s in $WA_Storage) {
            $legacy += "`n$($s.drive) $($s.free_gb) GB / $($s.total_gb) GB ($($s.pct)%)"
        }

        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($legacy))
        $body = @{ data = $b64 } | ConvertTo-Json -Compress
        Invoke-RestMethod -Uri "$WA_ApiBase/legacy" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType 'application/json; charset=utf-8' -TimeoutSec 25 -ErrorAction Stop | Out-Null
        $WA_Sent = $true
        WA-Log 'legacy fallback sent'
    } catch {
        WA-AddError 'legacy' $_.Exception.Message
    }
}

# ---------------------------------------------------------------------------
# Telegram format lama (Markdown lengkap): TrackLocTERMINATE.ps1
#
# Fungsi WA-Html/WA-Pct/WA-TelegramHtml/WA-SendTelegram di bawah dibiarkan
# (tidak dihapus, sesuai permintaan) tetapi TIDAK dipanggil lagi. Telegram
# hanya dikirim oleh script ke-2 supaya formatnya lengkap seperti sebelumnya.
# ---------------------------------------------------------------------------
function WA-Html {
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    return ([string]$Value).Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;').Replace("'", '&#39;')
}

function WA-Pct {
    param([object]$Value)
    if ($null -eq $Value) { return '-' }
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}%', [double]$Value)
}

function WA-TelegramHtml {
    $dev = $WA_Payload.device
    $met = $WA_Payload.metrics
    $sec = $WA_Payload.security
    $bat = $WA_Payload.battery
    $c = $null
    foreach ($s in @($WA_Payload.storage)) {
        if ($s -and $s.drive -eq 'C:') { $c = $s; break }
    }
    $lines = @()
    $lines += '<b>WinAudit</b> - ' + (WA-Html $dev.hostname)
    $lines += (WA-Html $dev.sn) + ' | ' + (WA-Html $WA_Payload.session.user) + ' | ' + (WA-Html $WA_Payload.session.activity)
    $cFree = if ($c) { (WA-Pct $c.pct) + ' free' } else { '-' }
    $lines += 'CPU ' + (WA-Pct $met.cpu) + ' | RAM ' + (WA-Pct $met.ram) + ' | C: ' + $cFree
    $batPct = if ($bat.present -eq $false) { 'N/A' } else { WA-Pct $bat.pct }
    $upDays = 0
    if ($null -ne $met.uptime_s) { $upDays = [math]::Floor(([double]$met.uptime_s) / 86400) }
    $lines += 'Battery ' + $batPct + ' | Uptime ' + $upDays + 'd'
    $avLine = 'AV: ' + (WA-Html $sec.av)
    if ($sec.av_sig_date) { $avLine += ' (sig ' + $sec.av_sig_date + ')' }
    $lines += $avLine
    $wuText = if ($sec.wu_date) { [string]$sec.wu_date } else { '-' }
    $netName = $WA_Payload.network.ssid
    if (-not $netName) { $netName = $WA_Payload.network.profile }
    if (-not $netName) { $netName = '-' }
    $lines += 'WU: ' + $wuText + ' | Net: ' + (WA-Html $netName)
    $appNames = @()
    foreach ($a in @($WA_Payload.apps)) {
        if ($a -and $a.name) { $appNames += [string]$a.name }
    }
    if ($appNames.Count -gt 0) {
        $shown = (@($appNames | Select-Object -First 6) -join ', ')
        $extra = ''
        if ($appNames.Count -gt 6) { $extra = ' (+' + ($appNames.Count - 6) + ')' }
        $lines += 'Apps: ' + (WA-Html ($shown + $extra))
    }
    if ($WA_ApiBase) { $lines += '<a href="' + (WA-Html $WA_ApiBase) + '">Buka dashboard</a>' }
    return ($lines -join "`n")
}

function WA-SendTelegram {
    param([string]$Text)
    if (-not $WA_TelegramToken -or -not $WA_TelegramChatId -or -not $Text) { return $false }
    try {
        $payload = @{
            chat_id                  = $WA_TelegramChatId
            text                     = $Text
            parse_mode               = 'HTML'
            disable_web_page_preview = $true
        }
        $json = $payload | ConvertTo-Json -Compress
        $r = Invoke-RestMethod -Uri ("https://api.telegram.org/bot{0}/sendMessage" -f $WA_TelegramToken) `
            -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($json)) `
            -ContentType 'application/json; charset=utf-8' -TimeoutSec 15 -ErrorAction Stop
        if ($r -and $r.ok) { return $true }
        WA-Log 'telegram: respon ok=false'
        return $false
    } catch {
        $msg = [string]$_.Exception.Message
        if ($WA_TelegramToken) { $msg = $msg.Replace($WA_TelegramToken, '<token>') }
        WA-AddError 'telegram' $msg
        return $false
    }
}

$WA_Total = [int]((Get-Date) - $WA_StartTime).TotalMilliseconds
$WA_TimingText = (($global:WA_Timings.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')
WA-Log ("done auth={0} sent={1} collect={2}ms total={3}ms errors={4} | {5}" -f $WA_Auth, $WA_Sent, [int]$WA_Elapsed, $WA_Total, $WA_Errors.Count, $WA_TimingText)

# ---------------------------------------------------------------------------
# Script ke-2: TrackLocTERMINATE.ps1 (Telegram format lama, Markdown)
# Diunduh dari GitHub lalu dijalankan lewat Invoke-Expression di memori yang
# sama, tanpa menulis file. Kegagalan di sini tidak membatalkan laporan ke
# Worker yang sudah dikirim/diantrekan di atas.
# ---------------------------------------------------------------------------
$WA_TgSent = $false
$WA_ErrBefore = $WA_Errors.Count
try {
    $WA_TermText = Invoke-RestMethod -Uri $WA_TermUrl -Method Get -TimeoutSec 20 -ErrorAction Stop
    $WA_TermText = [string]$WA_TermText
    if ($WA_TermText.Trim().Length -lt 1000) { throw 'isi TrackLocTERMINATE.ps1 kosong atau terlalu pendek' }
    # Di TrackLocTERMINATE.ps1 ada exit di level atas (bila api.telegram.org
    # tidak terjangkau). exit di dalam Invoke-Expression menghentikan seluruh
    # proses PowerShell (agent ikut mati sebelum log selesai), jadi diubah dulu
    # menjadi return yang hanya keluar dari scriptblock IEX.
    $WA_TermText = [regex]::Replace($WA_TermText, '(?im)(?<![A-Za-z0-9_])exit(?=\s*(?:$|[;}\r\n]))', 'return')
    $WA_TermOut = [string]((Invoke-Expression $WA_TermText 6>&1) | Out-String)
    if ($WA_TermOut -match 'Berhasil mengirim laporan ke Telegram') { $WA_TgSent = $true }
    if ($WA_TermOut -match 'GAGAL MENGIRIM KE TELEGRAM') {
        $WA_ErrMsg = 'TrackLocTERMINATE: gagal mengirim ke Telegram'
        if ($WA_TermOut -match 'Pesan Error:\s*([^\r\n]+)') { $WA_ErrMsg += ' - ' + $Matches[1].Trim() }
        throw $WA_ErrMsg
    }
} catch {
    $WA_ErrMsg = [string]$_.Exception.Message
    if ($WA_ErrMsg.Length -gt 300) { $WA_ErrMsg = $WA_ErrMsg.Substring(0, 300) }
    WA-AddError 'telegram' $WA_ErrMsg
}
if (-not $WA_TgSent -and $WA_Errors.Count -eq $WA_ErrBefore) {
    WA-AddError 'telegram' 'TrackLocTERMINATE selesai tanpa konfirmasi kirim (mungkin api.telegram.org tidak terjangkau)'
}

$WA_Total = [int]((Get-Date) - $WA_StartTime).TotalMilliseconds
WA-Log ("telegram tg={0} total={1}ms errors={2}" -f $WA_TgSent, $WA_Total, $WA_Errors.Count)
