# ============================================================================
#  WinAudit Agent 3.0
#  Dijalankan oleh Loader.ps1 (SYSTEM, setiap 15 menit) melalui Invoke-Expression.
#  Kompatibel: Windows PowerShell 5.1, tanpa module tambahan.
#
#  Yang dikirim: JSON terstruktur ke Worker (bukan lagi teks ke Telegram).
#  Telegram sekarang dikirim oleh Worker (laporan + alert), sehingga token bot
#  tidak lagi disimpan di device.
#
#  Catatan: file ini sengaja ASCII-only agar aman saat di-IEX dari GitHub.
# ============================================================================

$WA_Version   = '3.0.0'
$WA_ApiBase   = 'https://winaudit.addohika.workers.dev'
$WA_DataDir   = Join-Path $env:ProgramData 'WinAudit'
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

foreach ($d in @($WA_DataDir, $WA_QueueDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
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
$WA_AVName = $null
$WA_AVVersion = $null
$WA_AVEnabled = $null
$WA_AVUpdated = $null
$WA_AVSig = $null
try {
    $avs = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue)
    if ($avs.Count -gt 0) {
        $av = $avs | Where-Object { (( [int]$_.productState -band 0x1000) -ne 0) } | Select-Object -First 1
        if (-not $av) { $av = $avs | Select-Object -First 1 }
        $WA_AVName = [string]$av.displayName
        $state = [int]$av.productState
        $WA_AVEnabled = (($state -band 0x1000) -ne 0)
        $WA_AVUpdated = (($state -band 0x10) -eq 0)

        $regPaths = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        $token = ($WA_AVName -split ' ')[0]
        $entry = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue |
                 Where-Object { $_.DisplayName -like "*$token*" -and $_.DisplayVersion } |
                 Select-Object -First 1
        if ($entry) { $WA_AVVersion = [string]$entry.DisplayVersion }

        if ($WA_AVName -match 'Defender') {
            try {
                $mp = Get-MpComputerStatus -ErrorAction Stop
                if ($mp.AntivirusSignatureLastUpdated) {
                    $WA_AVSig = $mp.AntivirusSignatureLastUpdated.ToString('yyyy-MM-dd')
                }
            } catch {}
        }
    }
} catch { WA-AddError 'av' $_.Exception.Message }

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
# Location (GPS only possible in an interactive session; SYSTEM runs in 0)
# ---------------------------------------------------------------------------
$WA_Location = $null
if ($WA_Config.collect_location) {
    try {
        $sessionId = (Get-Process -Id $PID).SessionId
        if ($sessionId -gt 0) {
            Add-Type -AssemblyName System.Device -ErrorAction Stop
            $watcher = New-Object System.Device.Location.GeoCoordinateWatcher(1)
            $watcher.Start()
            $i = 0
            while ($i -lt 30) {
                if (-not $watcher.Position.Location.IsUnknown -and
                    $watcher.Position.Location.HorizontalAccuracy -le 1000) { break }
                Start-Sleep -Milliseconds 100
                $i++
            }
            $loc = $watcher.Position.Location
            $watcher.Stop()
            if (-not $loc.IsUnknown -and $loc.HorizontalAccuracy -le 2000) {
                $WA_Location = [ordered]@{
                    lat    = [math]::Round($loc.Latitude, 6)
                    lon    = [math]::Round($loc.Longitude, 6)
                    acc_m  = [math]::Round($loc.HorizontalAccuracy, 1)
                    source = 'gps'
                }
            }
        }
    } catch { WA-AddError 'location' $_.Exception.Message }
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

# Offline / failure queue (max 20 reports)
if (-not $WA_Sent -and $WA_Secret) {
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

$WA_Total = [int]((Get-Date) - $WA_StartTime).TotalMilliseconds
$WA_TimingText = (($global:WA_Timings.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')
WA-Log ("done auth={0} sent={1} collect={2}ms total={3}ms errors={4} | {5}" -f $WA_Auth, $WA_Sent, [int]$WA_Elapsed, $WA_Total, $WA_Errors.Count, $WA_TimingText)
