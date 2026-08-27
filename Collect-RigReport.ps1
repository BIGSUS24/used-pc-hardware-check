<#
Collect-RigReport.ps1 - dumps everything about this PC into one JSON file.

Usage:
    powershell -ExecutionPolicy Bypass -File Collect-RigReport.ps1
    powershell -ExecutionPolicy Bypass -File Collect-RigReport.ps1 -Claim "Ryzen 5 5500 / RTX 5060 8GB / 3 months old"
    powershell -ExecutionPolicy Bypass -File Collect-RigReport.ps1 -Quick     # skip long tests

Put benchmark exes in .\tools\  (see tools\README.txt). Whatever is there gets run.
Whatever is missing gets skipped and noted.

Raw tool output is captured verbatim - not parsed. Paste the JSON to Claude to interpret.
#>

param(
    [string]$Claim = "",
    [string]$ToolsDir = "$PSScriptRoot\tools",
    [string]$OutDir = "$PSScriptRoot\reports",
    [switch]$Quick,
    [switch]$SkipTools,
    [int]$GpuIndex = 0,             # 0-based Vulkan order, used by vkpeak / FurMark
    [int]$MemtestIndex = 1,         # memtest_vulkan has its OWN 1-based device list - not GpuIndex+1
    [double]$AmbientC = 0,          # room temp - without it a "78C" reading is unjudgeable
    [switch]$Force                  # run benchmarks even when the preflight gate says don't
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------- portability
# This has to work as a folder copied onto a stranger's PC from a USB stick or a
# downloaded zip. Four things break in that situation and all four are handled here.

# 1) Mark-of-the-Web. Anything extracted from a downloaded zip carries a blocked
#    alternate data stream. Add-Type refuses to load a blocked DLL, and blocked exes
#    raise a security prompt. Clear it on our own files, silently.
if ($PSScriptRoot) {
    Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -Include *.exe,*.dll,*.ps1,*.bat `
        -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
}

# 2) A read-only or non-writable location (USB stick with a write-protect switch, a
#    locked-down Program Files, a network path). Fall back to the user's temp folder
#    rather than dying after collecting everything.
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'reports' }
try {
    if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force -ErrorAction Stop | Out-Null }
    $probe = Join-Path $OutDir '.writetest'
    Set-Content -LiteralPath $probe -Value 'x' -ErrorAction Stop
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
} catch {
    $OutDir = Join-Path $env:TEMP 'rigcheck-reports'
    New-Item -ItemType Directory -Path $OutDir -Force -ErrorAction SilentlyContinue | Out-Null
    Write-Host "Output folder not writable - using $OutDir instead" -ForegroundColor Yellow
}

# 3) $PSScriptRoot is empty when the script is piped or dot-sourced oddly.
if (-not $ToolsDir) { $ToolsDir = Join-Path $PSScriptRoot 'tools' }

# A 32-bit PowerShell host silently redirects HKLM\SOFTWARE reads (so the installed-software
# scan misses half the uninstall keys) and breaks any P/Invoke that uses pointer-sized types.
# Relaunch 64-bit rather than producing a quietly-wrong report.
if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
    Write-Host "32-bit PowerShell host detected - relaunching 64-bit..." -ForegroundColor Yellow
    $sysnative = "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path $sysnative) {
        $fwd = @('-ExecutionPolicy','Bypass','-File', $PSCommandPath)
        foreach ($k in $PSBoundParameters.Keys) {
            $v = $PSBoundParameters[$k]
            if ($v -is [switch]) { if ($v) { $fwd += "-$k" } } else { $fwd += @("-$k", "$v") }
        }
        & $sysnative @fwd
        exit $LASTEXITCODE
    }
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$scriptStart = Get-Date
$R = [ordered]@{}
$R.meta = [ordered]@{
    schema       = 'rigreport/1'
    collected_at = (Get-Date).ToString('o')
    claim        = $Claim
    quick_mode   = [bool]$Quick
    script_host  = $env:COMPUTERNAME
}

function Note($msg) { Write-Host ("  [{0:HH:mm:ss}] {1}" -f (Get-Date), $msg) -ForegroundColor DarkGray }
function Step($msg) { Write-Host ("`n[{0:HH:mm:ss}] [*] {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }

function Try-Get($label, [scriptblock]$block) {
    try { return & $block }
    catch { Note "$label failed: $($_.Exception.Message)"; return @{ error = $_.Exception.Message } }
}

# Every external program gets a hard deadline. On an unfamiliar machine any of these
# can block forever: nvidia-smi with a wedged driver, manage-bde on a locked volume,
# dsregcmd with no network, winsat on a failing disk. A bare `& exe` has no timeout,
# and one hang means the buyer gets nothing after ten minutes of waiting.
# PowerShell 5.1 joins -ArgumentList with single spaces and does NOT quote elements that
# contain spaces. A target path like
#   E:\Mune - Guardian of the Moon (2014)\file.mkv
# reached diskspd as several separate arguments and it answered
#   ERROR: parameters (-) must come before targets on the command line
# The same trap fires whenever the toolkit itself sits in a spaced folder such as
# "Downloads\PC Hardware Check". Build one properly quoted string instead.
function ConvertTo-ArgString([string[]]$Argv) {
    $parts = @()
    foreach ($a in $Argv) {
        if ([string]::IsNullOrEmpty($a)) { continue }
        if ($a -match '[\s"]') { $parts += '"' + ($a -replace '"', '\"') + '"' } else { $parts += $a }
    }
    $parts -join ' '
}
function Limit-Blob([string]$Text, [int]$Keep = 20000, [string]$What = "output") {
    if (-not $Text -or $Text.Length -le ($Keep * 2)) { return $Text }
    $head = $Text.Substring(0, $Keep)
    $tail = $Text.Substring($Text.Length - $Keep)
    $cut  = $Text.Length - ($Keep * 2)
    "$head`n`n...[$cut characters of $What omitted - head and tail kept; the middle of a benchmark log carries no verdict]...`n`n$tail"
}
$script:btmpRoot = Join-Path $OutDir '_run'
$script:bcount = 0
function Invoke-Bounded {
    param([string]$Exe, [string[]]$Argv = @(), [int]$TimeoutSec = 60, [string]$Label = '')
    if (-not (Test-Path $script:btmpRoot)) {
        New-Item -ItemType Directory -Force -Path $script:btmpRoot -ErrorAction SilentlyContinue | Out-Null
    }
    $script:bcount++
    $of = Join-Path $script:btmpRoot "e$($script:bcount).out"
    $ef = Join-Path $script:btmpRoot "e$($script:bcount).err"
    $killed = $false
    try {
        $sp = @{ FilePath = $Exe; NoNewWindow = $true; PassThru = $true
                 RedirectStandardOutput = $of; RedirectStandardError = $ef }
        if ($Argv.Count) { $sp.ArgumentList = (ConvertTo-ArgString $Argv) }
        $p = Start-Process @sp
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            $killed = $true
            try { $p.Kill() } catch { }
            Start-Sleep -Milliseconds 300
            Note "$Label timed out after ${TimeoutSec}s - killed"
        }
        return [pscustomobject]@{
            ok       = (-not $killed)
            timedout = $killed
            stdout   = [string](Get-Content -LiteralPath $of -Raw -ErrorAction SilentlyContinue)
            stderr   = [string](Get-Content -LiteralPath $ef -Raw -ErrorAction SilentlyContinue)
        }
    } catch {
        return [pscustomobject]@{ ok = $false; timedout = $false; stdout = ''; stderr = "launch failed: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------- privileges
$isAdmin = ([Security.Principal.WindowsPrincipal] `
    [Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$R.meta.admin = $isAdmin
if (-not $isAdmin) {
    Write-Host "NOTE: not running as admin - SMART data and some counters will be missing." -ForegroundColor Yellow
}

# ================================================================ INVENTORY
Step "Reading hardware inventory"

$R.cpu = Try-Get 'cpu' {
    $c = Get-CimInstance Win32_Processor | Select-Object -First 1
    [ordered]@{
        name                  = $c.Name
        manufacturer          = $c.Manufacturer
        description           = $c.Description          # family/model/stepping
        socket                = $c.SocketDesignation
        cores_physical        = $c.NumberOfCores
        threads               = $c.NumberOfLogicalProcessors
        max_clock_mhz_claimed = $c.MaxClockSpeed
        current_clock_mhz     = $c.CurrentClockSpeed
        l2_cache_kb           = $c.L2CacheSize
        l3_cache_kb           = $c.L3CacheSize          # 16384 = R5 5500, 32768 = R5 5600
        processor_id          = $c.ProcessorId
        virtualization_fw     = $c.VirtualizationFirmwareEnabled
        microcode_revision    = (Try-Get 'microcode' {
            $p = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop
            # stored little-endian; the revision is the high DWORD. Decode it, don't dump bytes -
            # Intel 13/14th gen fix levels (0x125/0x129/0x12B/0x12F) must be comparable.
            # Intel puts the revision in the HIGH dword, AMD in the LOW dword.
            # Report both plus the raw bytes rather than guessing wrong and printing 0x0.
            function Rev($bytes) {
                if (-not $bytes) { return $null }
                $b = [byte[]]$bytes
                $lo = if ($b.Length -ge 4) { '0x{0:X8}' -f [BitConverter]::ToUInt32($b, 0) } else { $null }
                $hi = if ($b.Length -ge 8) { '0x{0:X8}' -f [BitConverter]::ToUInt32($b, 4) } else { $null }
                # whichever dword is non-zero is the real revision
                $eff = if ($hi -and $hi -ne '0x00000000') { $hi } else { $lo }
                [ordered]@{ effective = $eff; low_dword = $lo; high_dword = $hi; raw = [BitConverter]::ToString($b) }
            }
            [ordered]@{
                update_revision   = (Rev $p.'Update Revision')
                previous_revision = (Rev $p.'Previous Update Revision')
                identifier        = $p.Identifier
                vendor_identifier = $p.VendorIdentifier
                note              = 'Intel 13th/14th gen Vmin-shift fixes are microcode 0x125 / 0x129 / 0x12B / 0x12F. Compare `effective` against those. Current microcode does NOT repair an already-degraded chip.'
            }
        })
    }
}

# Laptop vs desktop, and battery state. BOTH matter:
#  - laptop GPU/CPU power limits vary 3x for the same silicon, so score comparison is near-meaningless
#  - a machine on battery throttles hard and every benchmark below is invalid
$R.system = Try-Get 'system' {
    $cs = Get-CimInstance Win32_ComputerSystem
    $encl = Get-CimInstance Win32_SystemEnclosure
    $chassisMap = @{
        3='Desktop'; 4='Low Profile Desktop'; 5='Pizza Box'; 6='Mini Tower'; 7='Tower';
        8='Portable'; 9='Laptop'; 10='Notebook'; 11='Handheld'; 12='Docking Station';
        13='All in One'; 14='Sub Notebook'; 15='Space Saving'; 16='Lunch Box';
        17='Main System Chassis'; 18='Expansion Chassis'; 21='Peripheral Chassis';
        23='Rack Mount'; 30='Tablet'; 31='Convertible'; 32='Detachable'
    }
    $types = @()
    foreach ($t in @($encl.ChassisTypes)) {
        if ($chassisMap.ContainsKey([int]$t)) { $types += $chassisMap[[int]$t] } else { $types += "type$t" }
    }
    $bat = $null
    $b = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    # Battery wear, from the only sources that actually carry it. Win32_Battery reports
    # DesignCapacity as null on OEM laptops, and root\wmi BatteryStaticData throws
    # "Generic failure" on many of them, so powercfg /batteryreport is the primary and
    # the WMI classes are the fallback. Measured on an Acer AN515-42: 23423 of 48944 mWh.
    $batCap = [ordered]@{ design=$null; full=$null; cycles=$null; health=$null; source=$null }
    if ($b) {
        $bxml = Join-Path $env:TEMP "rigbat-$PID.xml"
        try {
            $null = Invoke-Bounded -Exe "$env:WINDIR\system32\powercfg.exe" `
                        -Argv @('/batteryreport','/xml','/output',$bxml) -TimeoutSec 45 -Label 'powercfg /batteryreport'
            if (Test-Path $bxml) {
                [xml]$bx = Get-Content -LiteralPath $bxml -Raw -ErrorAction Stop
                $bn = @($bx.BatteryReport.Batteries.Battery)[0]
                if ($bn) {
                    $dc = 0.0; $fc = 0.0
                    [void][double]::TryParse("$($bn.DesignCapacity)",     [ref]$dc)
                    [void][double]::TryParse("$($bn.FullChargeCapacity)", [ref]$fc)
                    if ($dc -gt 0) {
                        $batCap.design = [int]$dc
                        $batCap.full   = [int]$fc
                        $batCap.cycles = $bn.CycleCount
                        $batCap.health = [math]::Round(100 * $fc / $dc, 1)
                        $batCap.source = 'powercfg /batteryreport'
                    }
                }
            }
        } catch { } finally { Remove-Item -LiteralPath $bxml -Force -ErrorAction SilentlyContinue }
        if ($batCap.health -eq $null) {
            # fallback: full-charge from root\wmi, design from Win32_Battery if it has it
            $fcw = (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue | Select-Object -First 1).FullChargedCapacity
            if ($fcw) { $batCap.full = [int]$fcw }
            if ($b.DesignCapacity) { $batCap.design = [int]$b.DesignCapacity }
            if ($batCap.design -and $batCap.full) {
                $batCap.health = [math]::Round(100 * $batCap.full / $batCap.design, 1)
                $batCap.source = 'root\wmi + Win32_Battery'
            } elseif ($batCap.full) { $batCap.source = 'root\wmi full-charge only - design capacity unavailable, so wear percent cannot be computed' }
        }
    }
    if ($b) {
        $bat = [ordered]@{
            present            = $true
            name               = $b.Name
            charge_pct         = $b.EstimatedChargeRemaining
            # BatteryStatus 1 = discharging (ON BATTERY), 2 = on AC
            status_code        = $b.BatteryStatus
            on_ac_power        = ($b.BatteryStatus -ne 1)
            design_capacity_mwh= $batCap.design
            full_capacity_mwh  = $batCap.full
            cycle_count        = $batCap.cycles
            health_pct         = $batCap.health
            capacity_source    = $batCap.source
            health_note        = if ($batCap.health -eq $null) {
                                    'Battery wear UNKNOWN - not read. Do not assume the battery is good.' }
                                 elseif ($batCap.health -lt 60) {
                                    "Battery is at $($batCap.health)% of its original capacity - heavily worn. Budget for a replacement." }
                                 elseif ($batCap.health -lt 80) {
                                    "Battery is at $($batCap.health)% of original - noticeably worn." }
                                 else { $null }
        }
    }
    [ordered]@{
        manufacturer     = $cs.Manufacturer
        model            = $cs.Model
        chassis_types    = $types
        is_laptop        = [bool]($types | Where-Object { $_ -match 'Laptop|Notebook|Portable|Convertible|Detachable|Tablet|Sub Notebook' })
        pc_system_type   = $cs.PCSystemType     # 1=desktop 2=mobile 3=workstation
        battery          = if ($bat) { $bat } else { @{ present = $false } }
        WARNING          = if ($bat -and $bat.on_ac_power -eq $false) {
                             'ON BATTERY POWER - every performance number in this report is invalid. Plug in and rerun.'
                           } else { $null }
        tpm_present      = (Try-Get 'tpm' { (Get-CimInstance -Namespace root\cimv2\security\microsofttpm -ClassName Win32_Tpm -ErrorAction Stop).IsEnabled_InitialValue })
        windows_activated= (Try-Get 'lic' {
            $l = Get-CimInstance SoftwareLicensingProduct -ErrorAction Stop |
                 Where-Object { $_.PartialProductKey -and $_.ApplicationID -eq '55c92734-d682-4d71-983e-d6ec3f16059f' } |
                 Select-Object -First 1
            if ($l) { [ordered]@{ status_code = $l.LicenseStatus; description = $l.Description; channel = $l.ProductKeyChannel } } else { $null }
        })
        pending_reboot   = (Try-Get 'reboot' {
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
        })
    }
}

# GPU from several independent sources - disagreement between them is the signal
$R.gpu = Try-Get 'gpu' {
    # integrated-GPU name patterns - a benchmark that silently ran on the iGPU
    # instead of the discrete card produces a plausible-looking but useless score
    $igpuPat = 'Vega \d+ Graphics|Radeon\(TM\) Graphics|Radeon Graphics|' +
               'UHD Graphics|HD Graphics|Iris|Arc.*Graphics$|' +
               '\d{3}M Graphics|Microsoft Basic Display'
    $list = @()
    foreach ($v in (Get-CimInstance Win32_VideoController)) {
        $list += [ordered]@{
            source_wmi_name       = $v.Name
            pnp_device_id         = $v.PNPDeviceID        # real PCI VEN/DEV/SUBSYS/REV
            adapter_ram_bytes     = $v.AdapterRAM         # WMI caps this near 4GB - do not trust it
            adapter_ram_note      = 'WMI AdapterRAM is a 32-bit field: unreliable at/above 4GB. Use memtest_vulkan or GPU-Z for real VRAM.'
            adapter_compatibility = $v.AdapterCompatibility
            driver_version        = $v.DriverVersion
            driver_date           = $v.DriverDate
            video_processor       = $v.VideoProcessor
            current_resolution    = "$($v.CurrentHorizontalResolution)x$($v.CurrentVerticalResolution)"
            current_refresh_hz    = $v.CurrentRefreshRate
            max_refresh_hz        = $v.MaxRefreshRate
            status                = $v.Status
            likely_integrated     = [bool]($v.Name -match $igpuPat)
        }
    }
    $dcount = @($list | Where-Object { -not $_.likely_integrated }).Count
    [ordered]@{
        adapter_count       = $list.Count
        discrete_count      = $dcount
        adapters            = $list
        MULTI_ADAPTER_WARNING = if ($list.Count -gt 1) {
            'More than one display adapter present. Any GPU benchmark below may have run on the WRONG adapter. ' +
            'Check each tool output for which device it actually selected before trusting a score.'
        } else { $null }
    }
}

# registry DriverDesc - the easiest thing for a seller to edit, so worth capturing separately
$R.gpu_registry_names = Try-Get 'gpu_reg' {
    # One subkey under this class has a restrictive ACL on some machines. Enumerating with
    # -ErrorAction Stop threw away every GPU we HAD already read, so the whole section came
    # back as a failure string. Enumerate loosely and record what was lost instead.
    $root = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $ev   = $null
    $keys = @(Get-ChildItem $root -ErrorAction SilentlyContinue -ErrorVariable ev)
    $out  = @()
    foreach ($k in $keys) {
        $pp = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($pp -and $pp.DriverDesc) {
            $out += [ordered]@{
                key          = $k.PSChildName
                driver_desc  = $pp.DriverDesc
                hardware_id  = ($pp.MatchingDeviceId)
                memory_size  = $pp.'HardwareInformation.qwMemorySize'
            }
        }
    }
    [ordered]@{
        entries        = $out
        subkeys_seen   = $keys.Count
        subkeys_denied = @($ev).Count
        note           = if (@($ev).Count -gt 0) {
            'Some subkeys under the display-class registry were unreadable. The adapters listed are valid; there may be more that were not read.'
        } else { $null }
    }
}

$R.memory = Try-Get 'memory' {
    $cs = Get-CimInstance Win32_ComputerSystem
    $mods = @()
    foreach ($m in (Get-CimInstance Win32_PhysicalMemory)) {
        $mods += [ordered]@{
            bank            = $m.BankLabel
            slot            = $m.DeviceLocator
            capacity_gb     = [math]::Round($m.Capacity / 1GB, 2)
            configured_mts  = $m.ConfiguredClockSpeed     # what it's ACTUALLY running at
            rated_mts       = $m.Speed                    # what the stick claims
            manufacturer    = $m.Manufacturer
            part_number     = ($m.PartNumber -replace '\s+$', '')
            serial          = $m.SerialNumber
            form_factor     = $m.FormFactor
        }
    }
    $arr = Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue | Select-Object -First 1
    # GetPhysicallyInstalledSystemMemory is SMBIOS-derived; TotalPhysicalMemory is what the OS
    # can actually use. On APUs the gap is iGPU carve-out, NOT missing RAM - do not flag it.
    $installedKb = 0
    try {
        Add-Type -Namespace W -Name Mem -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError=true)]
public static extern bool GetPhysicallyInstalledSystemMemory(out long TotalMemoryInKilobytes);
'@ -ErrorAction Stop
        $tmp = 0L
        if ([W.Mem]::GetPhysicallyInstalledSystemMemory([ref]$tmp)) { $installedKb = $tmp }
    } catch { }

    $rated = @($mods | ForEach-Object { $_.rated_mts } | Where-Object { $_ } | Sort-Object -Unique)
    $confd = @($mods | ForEach-Object { $_.configured_mts } | Where-Object { $_ } | Sort-Object -Unique)
    $parts = @($mods | ForEach-Object { $_.part_number } | Where-Object { $_ } | Sort-Object -Unique)
    $caps  = @($mods | ForEach-Object { $_.capacity_gb } | Sort-Object -Unique)

    [ordered]@{
        os_usable_gb        = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
        smbios_installed_gb = if ($installedKb) { [math]::Round($installedKb / 1MB, 2) } else { $null }
        slot_count_total    = $arr.MemoryDevices
        module_count        = $mods.Count
        modules             = $mods
        # a matched dual-channel kit has ONE part number and ONE rated speed
        mismatched_kit      = ($parts.Count -gt 1 -or $rated.Count -gt 1 -or $caps.Count -gt 1)
        distinct_part_numbers = $parts
        distinct_rated_mts    = $rated
        running_mts           = $confd
        # Running below the fastest stick's rating has TWO possible causes and they are
        # not equivalent: XMP/EXPO switched off (free performance, fix in BIOS), or a
        # mismatched kit clocking down to the slowest stick (expected, not a defect).
        # Report the facts and let the interpretation happen upstream.
        running_below_max_rating = [bool](($rated | Measure-Object -Maximum).Maximum -gt ($confd | Measure-Object -Maximum).Maximum)
        running_below_min_rating = [bool](($rated | Measure-Object -Minimum).Minimum -gt ($confd | Measure-Object -Maximum).Maximum)
        rating_note              = 'running_below_min_rating = XMP/EXPO is off (all sticks are rated faster than they run). running_below_max_rating alone, on a mismatched kit, is normal downclocking to the slowest module.'
        channel_note        = 'DeviceLocator/BankLabel are often duplicated or wrong on consumer boards. Slot layout here is a hint, not proof of dual-channel. Confirm with a measured bandwidth test.'
    }
}

$R.motherboard = Try-Get 'board' {
    $b = Get-CimInstance Win32_BaseBoard
    $bios = Get-CimInstance Win32_BIOS
    [ordered]@{
        manufacturer      = $b.Manufacturer
        product           = $b.Product
        serial            = $b.SerialNumber
        bios_vendor       = $bios.Manufacturer
        bios_version      = $bios.SMBIOSBIOSVersion
        bios_release_date = $bios.ReleaseDate
        system_sku        = (Get-CimInstance Win32_ComputerSystem).SystemSKUNumber
    }
}

# ================================================================ STORAGE
Step "Reading storage + SMART"

$R.storage = Try-Get 'storage' {
    $disks = @()
    foreach ($pd in (Get-PhysicalDisk)) {
        $entry = [ordered]@{
            friendly_name  = $pd.FriendlyName
            serial         = $pd.SerialNumber
            media_type     = "$($pd.MediaType)"
            bus_type       = "$($pd.BusType)"
            size_gb        = [math]::Round($pd.Size / 1GB, 1)
            health         = "$($pd.HealthStatus)"
            firmware       = $pd.FirmwareVersion
            spindle_speed  = $pd.SpindleSpeed
        }
        # THE ODOMETER - survives a Windows reinstall. Needs admin.
        $rel = $null
        try { $rel = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }
        if ($rel) {
            $entry.smart = [ordered]@{
                power_on_hours       = $rel.PowerOnHours
                start_stop_cycles    = $rel.StartStopCycleCount
                temperature_c        = $rel.Temperature
                temperature_max_c    = $rel.TemperatureMax
                wear_pct             = $rel.Wear
                read_errors_total    = $rel.ReadErrorsTotal
                read_errors_uncorr   = $rel.ReadErrorsUncorrected
                write_errors_total   = $rel.WriteErrorsTotal
                write_errors_uncorr  = $rel.WriteErrorsUncorrected
            }
        } else {
            $entry.smart = @{ unavailable = if ($isAdmin) { 'not exposed by driver' } else { 'needs admin' } }
        }
        $disks += $entry
    }
    $disks
}

$R.volumes = Try-Get 'volumes' {
    Get-Volume | Where-Object { $_.DriveLetter } | ForEach-Object {
        [ordered]@{
            letter      = "$($_.DriveLetter)"
            fs          = "$($_.FileSystem)"
            size_gb     = [math]::Round($_.Size / 1GB, 1)
            free_gb     = [math]::Round($_.SizeRemaining / 1GB, 1)
            free_pct    = if ($_.Size -gt 0) { [math]::Round(100 * $_.SizeRemaining / $_.Size, 1) } else { $null }
        }
    }
}

# ================================================================ DEAL-BREAKERS
# One-liners each, and any of them can make an otherwise-good machine worthless.
Step "Checking deal-breakers (BitLocker, activation, enrolment, broken devices)"

$R.dealbreakers = Try-Get 'dealbreakers' {
    # BitLocker with no recovery key from the seller = the machine bricks itself the first
    # time you change a BIOS setting. Highest-consequence single check in the whole report.
    $bl = @()
    try {
        Get-BitLockerVolume -ErrorAction Stop | ForEach-Object {
            $bl += [ordered]@{
                mount = "$($_.MountPoint)"; status = "$($_.VolumeStatus)"
                protection = "$($_.ProtectionStatus)"; method = "$($_.EncryptionMethod)"
                key_protectors = @($_.KeyProtector | ForEach-Object { "$($_.KeyProtectorType)" })
            }
        }
    } catch {
        $mb = Invoke-Bounded -Exe 'manage-bde.exe' -Argv @('-status') -TimeoutSec 30 -Label 'manage-bde'
        $bl = @{ manage_bde_raw = $mb.stdout; timed_out = $mb.timedout }
    }

    # Ex-corporate machine: can be remotely wiped, Autopilot-reclaimed, or carry a BIOS
    # supervisor password you cannot clear.
    $cs = Get-CimInstance Win32_ComputerSystem
    $encl = Get-CimInstance Win32_SystemEnclosure

    # Activation channel decides whether the licence survives resale.
    #   OEM_DM         = key in firmware, tied to this board, survives a reinstall  (good)
    #   VOLUME_KMSCLIENT with a random KMS host = cracked, will lapse               (bad)
    $lic = @()
    if ($Quick) {
      $lic = @{ skipped = 'SoftwareLicensingProduct is a slow WMI provider (~60s). Full run only - rerun without -Quick to get the activation channel.' }
    } else {
      try {
        Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL" -ErrorAction Stop |
            Where-Object { $_.Name -like '*Windows*' } | ForEach-Object {
            $lic += [ordered]@{
                name = $_.Name; description = $_.Description
                license_status = $_.LicenseStatus     # 1 = licensed, 5 = notification
                license_family = $_.LicenseFamily
                kms_host = $_.KeyManagementServiceMachine
                grace_minutes = $_.GracePeriodRemaining
            }
        }
      } catch { }
    }

    [ordered]@{
        bitlocker            = $bl
        part_of_domain       = $cs.PartOfDomain
        domain               = $cs.Domain
        workgroup            = $cs.Workgroup
        dsregcmd             = (Try-Get 'dsreg' {
                                 $r = Invoke-Bounded -Exe 'dsregcmd.exe' -Argv @('/status') -TimeoutSec 30 -Label 'dsregcmd'
                                 (($r.stdout -split "`n") | Where-Object { $_ -match 'AzureAdJoined|DomainJoined|WorkplaceJoined|TenantName|DeviceId' }) -join "`n" })
        mdm_enrolments       = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue |
                                 ForEach-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).UPN } |
                                 Where-Object { $_ })
        asset_tag            = $encl.SMBIOSAssetTag
        enclosure_serial     = $encl.SerialNumber
        windows_licences     = $lic
        firmware_oem_key_present = (Try-Get 'oa3' {
            [bool](Get-CimInstance SoftwareLicensingService -ErrorAction Stop).OA3xOriginalProductKey })
        # Yellow-bang devices. Code 43 on the GPU, code 10 on the NIC, an unknown device
        # where the audio codec should be - things a seller "hasn't got round to".
        # Server-side -Filter, not a client-side Where-Object. Enumerating every PnP
        # device and filtering in PowerShell takes 30-60s; filtering in WMI is instant.
        problem_devices      = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction SilentlyContinue |
                                 ForEach-Object { [ordered]@{
                                     name = $_.Name; error_code = $_.ConfigManagerErrorCode
                                     device_id = $_.DeviceID; status = $_.Status } })
    }
}

# PCIe link width/speed for every device, not just NVIDIA. Catches a GPU at x4 instead of
# x16 (damaged slot, mining riser, bent pin) and an NVMe at Gen1.
# CAVEAT: links downtrain at idle by design (ASPM) - a low reading here is not proof.
$R.pcie_links = Try-Get 'pcie' {
    $out = @()
    foreach ($cls in @('Display','SCSIAdapter','Net')) {
        Get-PnpDevice -Class $cls -Status OK -ErrorAction SilentlyContinue | ForEach-Object {
            $d = $_
            $p = @{}
            foreach ($key in @('DEVPKEY_PciDevice_CurrentLinkSpeed','DEVPKEY_PciDevice_CurrentLinkWidth',
                               'DEVPKEY_PciDevice_MaxLinkSpeed','DEVPKEY_PciDevice_MaxLinkWidth')) {
                $v = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName $key -ErrorAction SilentlyContinue
                if ($v -and $null -ne $v.Data) { $p[($key -replace 'DEVPKEY_PciDevice_','')] = $v.Data }
            }
            if ($p.Count) { $out += [ordered]@{ name = $d.FriendlyName; class = $cls; link = $p } }
        }
    }
    [ordered]@{
        note  = 'PCIe links downtrain at idle (ASPM). A low CurrentLinkSpeed at idle is NOT proof of a problem - it must be sampled under load.'
        links = $out
    }
}

# Achieved CPU clock, derived by Windows from APERF/MPERF. A REAL measurement of delivered
# clock, no driver and no admin. Catches a Balanced power plan capping at 30%, a laptop on
# battery, thermal throttling and a broken boost - all of which otherwise look like a
# weak or degraded CPU.
$R.cpu_achieved_clock = Try-Get 'achievedclock' {
    $s = Get-Counter -Counter '\Processor Information(_Total)\% Processor Performance',
                              '\Processor Information(_Total)\Processor Frequency',
                              '\Processor Information(_Total)\% of Maximum Frequency' `
                     -SampleInterval 1 -MaxSamples 3 -ErrorAction Stop
    $perf = @(); $freq = @(); $ofmax = @()
    foreach ($smp in $s) {
        foreach ($cs in $smp.CounterSamples) {
            switch -Wildcard ($cs.Path) {
                '*% processor performance*' { $perf  += [math]::Round($cs.CookedValue,1) }
                '*processor frequency*'     { $freq  += [math]::Round($cs.CookedValue,0) }
                '*% of maximum frequency*'  { $ofmax += [math]::Round($cs.CookedValue,1) }
            }
        }
    }
    [ordered]@{
        state                     = 'idle'
        nominal_base_mhz          = ($freq | Select-Object -Last 1)
        pct_processor_performance = $perf
        pct_of_maximum_frequency  = $ofmax
        estimated_achieved_mhz    = if ($freq -and $perf) { [math]::Round(($freq[-1] * $perf[-1] / 100), 0) } else { $null }
        how_to_read               = 'achieved_mhz = nominal_base_mhz * pct_processor_performance / 100. Sustained ~30% under full load with a cool package means a POWER PLAN CAP, not weak silicon.'
    }
}

# ================================================================ AGE / HISTORY
Step "Reading age + crash history"

$R.age = Try-Get 'age' {
    $os = Get-CimInstance Win32_OperatingSystem
    $install = $os.InstallDate
    $ageDays = [math]::Round(((Get-Date) - $install).TotalDays, 1)

    $oldestSys = $null
    try {
        $oldestSys = (Get-WinEvent -LogName System -Oldest -MaxEvents 1 -ErrorAction Stop).TimeCreated
    } catch { }

    # clearing the event log LEAVES event 104. A 104 with nothing before it = deliberate wipe.
    $logCleared = @()
    try {
        $logCleared = Get-WinEvent -FilterHashtable @{LogName='System'; Id=104} -MaxEvents 20 -ErrorAction Stop |
                      ForEach-Object { $_.TimeCreated.ToString('o') }
    } catch { }

    # one 6013 per day, contains that day's uptime => software-side twin of SSD power-on hours
    $uptimeRecords = @()
    try {
        $uptimeRecords = Get-WinEvent -FilterHashtable @{LogName='System'; Id=6013} -MaxEvents 500 -ErrorAction Stop
    } catch { }

    [ordered]@{
        windows_install_date       = $install.ToString('o')
        windows_age_days           = $ageDays
        last_boot                  = $os.LastBootUpTime.ToString('o')
        os_version                 = "$($os.Caption) $($os.Version) build $($os.BuildNumber)"
        oldest_system_event        = if ($oldestSys) { $oldestSys.ToString('o') } else { $null }
        event_log_cleared_at       = $logCleared
        daily_uptime_record_count  = $uptimeRecords.Count
        windows_old_present        = (Test-Path 'C:\Windows.old')
        c_root_created             = (Get-Item 'C:\' -Force).CreationTime.ToString('o')
        user_profiles              = @(Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue |
                                        ForEach-Object { [ordered]@{ name = $_.Name; created = $_.CreationTime.ToString('o') } })
        gpu_driver_versions_stored = @(Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory -ErrorAction SilentlyContinue |
                                        Where-Object { $_.Name -match '^(nv_disp|u0|amdkmdag|iigd)' } |
                                        ForEach-Object { [ordered]@{ folder = $_.Name; created = $_.CreationTime.ToString('o') } })
        setupapi_log_size_kb       = if (Test-Path 'C:\Windows\INF\setupapi.dev.log') {
                                        [math]::Round((Get-Item 'C:\Windows\INF\setupapi.dev.log').Length / 1KB, 0)
                                     } else { $null }
        hotfix_count               = @(Get-HotFix -ErrorAction SilentlyContinue).Count
        oldest_hotfix              = (Get-HotFix -ErrorAction SilentlyContinue |
                                        Where-Object InstalledOn |
                                        Sort-Object InstalledOn |
                                        Select-Object -First 1 -ExpandProperty InstalledOn)
    }
}

$R.errors = Try-Get 'errors' {
    # MUST filter on ProviderName as well as Id. Event ID 1 alone in the System log
    # is FilterManager / IsolatedUserMode / Hyper-V on every healthy machine - filtering
    # on Id only reports a hardware fault on a perfectly good PC.
    function CountEv($provider, $id) {
        $f = @{ LogName = 'System' }
        if ($provider) { $f.ProviderName = $provider }
        if ($id)       { $f.Id = $id }
        try {
            $ev = @(Get-WinEvent -FilterHashtable $f -MaxEvents 1000 -ErrorAction Stop)
            return [ordered]@{
                count  = $ev.Count
                first  = if ($ev.Count) { ($ev | Sort-Object TimeCreated | Select-Object -First 1).TimeCreated.ToString('o') } else { $null }
                last   = if ($ev.Count) { ($ev | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated.ToString('o') } else { $null }
                sample = if ($ev.Count) { ($ev | Select-Object -First 1).Message } else { $null }
            }
        } catch { return [ordered]@{ count = 0; first = $null; last = $null; sample = $null } }
    }
    [ordered]@{
        # WHEA: 19 = corrected MCE, 17 = corrected PCIe, 18/1 = fatal/uncorrectable
        whea_corrected_mce_19    = CountEv 'Microsoft-Windows-WHEA-Logger' 19
        whea_corrected_pcie_17   = CountEv 'Microsoft-Windows-WHEA-Logger' 17
        whea_fatal_18            = CountEv 'Microsoft-Windows-WHEA-Logger' 18
        whea_uncorrectable_1     = CountEv 'Microsoft-Windows-WHEA-Logger' 1
        whea_any                 = CountEv 'Microsoft-Windows-WHEA-Logger' $null
        kernel_power_41          = CountEv 'Microsoft-Windows-Kernel-Power' 41   # dirty shutdown
        bugcheck_1001            = CountEv 'Microsoft-Windows-WER-SystemErrorReporting' 1001
        unexpected_shutdown_6008 = CountEv 'EventLog' 6008
        disk_io_retry_153        = CountEv 'disk' 153        # drive retried an IO
        nvme_io_retry_153        = CountEv 'stornvme' 153
        display_tdr_4101         = CountEv 'Display' 4101    # GPU driver crash + recover
        proc_power_throttle_37   = CountEv 'Microsoft-Windows-Kernel-Processor-Power' 37
        minidump_count           = @(Get-ChildItem 'C:\Windows\Minidump\*.dmp' -ErrorAction SilentlyContinue).Count
        minidump_newest          = (Get-ChildItem 'C:\Windows\Minidump\*.dmp' -ErrorAction SilentlyContinue |
                                    Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty LastWriteTime)
    }
}

# software traces - names only, matched against a signature list. No user data.
$R.software_traces = Try-Get 'software' {
    # THREE separate buckets. Mixing them makes a healthy PC look guilty:
    # a seller owning GPU-Z is normal. A seller owning T-Rex is not.
    $sigMiner = 'nicehash|t-rex|lolminer|gminer|nbminer|phoenixminer|claymore|ethminer|xmrig|' +
                'srbminer|teamredminer|rigel|hiveos|awesome miner|cudo|kryptex|betterhash|minerstat|' +
                'trexminer|bzminer|onezerominer|wildrig'
    $sigTune  = 'afterburner|precision x|gpu tweak|ryzen master|intel xtu|extreme tuning|' +
                'clockblocker|nvidia inspector|amdvbflash|nvflash|more power tool|red bios editor'
    $sigBench = 'occt|furmark|prime95|y-cruncher|3dmark|superposition|heaven|valley|cinebench|' +
                'hwinfo|gpu-z|cpu-z|crystaldisk|aida64|userbenchmark|novabench|passmark|geekbench|' +
                'memtest|testmem|karhu|linpack|unigine|gravitymark'
    $sigRemote = 'anydesk|rustdesk|teamviewer|parsec|vnc|dwservice|supremo'

    $found = [ordered]@{ miners = @(); tuning_tools = @(); benchmarks = @(); remote_access = @() }
    foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')) {
        try {
            Get-ChildItem $root -ErrorAction Stop | ForEach-Object {
                $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
                if (-not $p.DisplayName) { return }
                $rec = [ordered]@{ name = $p.DisplayName; installed = $p.InstallDate; version = $p.DisplayVersion }
                if     ($p.DisplayName -match $sigMiner)  { $found.miners        += $rec }
                elseif ($p.DisplayName -match $sigTune)   { $found.tuning_tools  += $rec }
                elseif ($p.DisplayName -match $sigBench)  { $found.benchmarks    += $rec }
                elseif ($p.DisplayName -match $sigRemote) { $found.remote_access += $rec }
            }
        } catch { }
    }
    # miners get added to Defender exclusions because AV flags them.
    # An exclusion pointing at a folder that no longer exists is a fossil of a deleted miner.
    $excl = @()
    try {
        $mp = Get-MpPreference -ErrorAction Stop
        foreach ($e in @($mp.ExclusionPath)) {
            if ($e) { $excl += [ordered]@{ path = $e; still_exists = (Test-Path $e) } }
        }
    } catch { }
    # Afterburner saved profiles hold the exact core/mem/voltage/power tune that was run
    $ab = @()
    foreach ($d in @("${env:ProgramFiles(x86)}\MSI Afterburner\Profiles", "$env:ProgramFiles\MSI Afterburner\Profiles")) {
        if (Test-Path $d) {
            Get-ChildItem "$d\*.cfg" -ErrorAction SilentlyContinue | ForEach-Object {
                $ab += [ordered]@{ file = $_.Name; modified = $_.LastWriteTime.ToString('o'); content = [string](Get-Content $_.FullName -Raw) }
            }
        }
    }
    [ordered]@{
        installed_by_category      = $found
        defender_exclusions        = $excl
        afterburner_profiles       = $ab
        nvidia_compute_cache_mb    = if (Test-Path "$env:LOCALAPPDATA\NVIDIA\ComputeCache") {
            [math]::Round((Get-ChildItem "$env:LOCALAPPDATA\NVIDIA\ComputeCache" -Recurse -File -ErrorAction SilentlyContinue |
                Measure-Object Length -Sum).Sum / 1MB, 1)
        } else { $null }
        nvidia_dx_cache_mb         = if (Test-Path "$env:LOCALAPPDATA\NVIDIA\DXCache") {
            [math]::Round((Get-ChildItem "$env:LOCALAPPDATA\NVIDIA\DXCache" -Recurse -File -ErrorAction SilentlyContinue |
                Measure-Object Length -Sum).Sum / 1MB, 1)
        } else { $null }
    }
}

# ================================================================ ENVIRONMENT
Step "Reading environment (affects every benchmark)"

$R.environment = Try-Get 'env' {
    $busy = @(Get-Process | Sort-Object CPU -Descending | Select-Object -First 8 |
        ForEach-Object { [ordered]@{ name = $_.ProcessName; cpu_seconds = [math]::Round($_.CPU, 1); ws_mb = [math]::Round($_.WorkingSet64/1MB,0) } })
    $plan = $null
    $pc = Invoke-Bounded -Exe 'powercfg.exe' -Argv @('/getactivescheme') -TimeoutSec 20 -Label 'powercfg'
    $plan = ($pc.stdout -replace '\s+',' ').Trim()
    $monitors = @()
    try {
        Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop | ForEach-Object {
            $decode = { param($a) if ($a) { (($a | Where-Object { $_ -gt 0 }) | ForEach-Object { [char]$_ }) -join '' } else { $null } }
            $monitors += [ordered]@{
                manufacturer = (& $decode $_.ManufacturerName)
                name         = (& $decode $_.UserFriendlyName)
                serial       = (& $decode $_.SerialNumberID)
                mfg_year     = $_.YearOfManufacture      # cross-check "3 months old"
                mfg_week     = $_.WeekOfManufacture
            }
        }
    } catch { }
    [ordered]@{
        power_plan          = $plan
        top_processes       = $busy
        secure_boot         = (Try-Get 'sb' { Confirm-SecureBootUEFI })
        hypervisor_present  = (Get-CimInstance Win32_ComputerSystem).HypervisorPresent
        monitors            = $monitors
        gpu_processes_note  = 'run nvidia-smi separately if NVIDIA - see tools\README.txt'
    }
}

# nvidia-smi ships with the driver - free, no download, gives real GPU telemetry
$R.nvidia_smi = Try-Get 'nvsmi' {
    # Search every location the driver has used across versions. System32 is where
    # modern drivers put it; the NVSMI folder is the legacy location; DriverStore is
    # the fallback when PATH is broken.
    $cands = @()
    $g = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($g) { $cands += $g.Source }
    $cands += @(
        "$env:WINDIR\System32\nvidia-smi.exe"
        "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe"
        "${env:ProgramFiles(x86)}\NVIDIA Corporation\NVSMI\nvidia-smi.exe"
    )
    $smi = $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $smi) {
        $smi = Get-ChildItem "$env:WINDIR\System32\DriverStore\FileRepository" -Filter 'nvidia-smi.exe' `
                 -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $smi) {
        # Distinguish "no NVIDIA card" from "NVIDIA card but the tool is missing" -
        # those mean very different things when the seller claims a GeForce.
        $hasNv = @($R.gpu.adapters | Where-Object { $_.pnp_device_id -match 'VEN_10DE' }).Count
        return @{
            unavailable = if ($hasNv) {
                'NVIDIA GPU IS PRESENT but nvidia-smi was not found - driver install is incomplete or broken. Treat every NVIDIA-specific reading below as missing, not as healthy.'
            } else {
                'no NVIDIA GPU in this system (AMD/Intel) - nvidia-smi does not apply. There is no consumer-Radeon equivalent on Windows; GPU telemetry comes from LibreHardwareMonitor instead.'
            }
            nvidia_adapters_seen = $hasNv
        }
    }

    $q = 'index,name,pci.bus_id,vbios_version,serial,uuid,memory.total,memory.used,driver_version,' +
         'pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,' +
         'clocks.current.graphics,clocks.max.graphics,clocks.current.memory,clocks.max.memory,' +
         'temperature.gpu,power.draw,power.limit,power.max_limit,fan.speed,utilization.gpu,utilization.memory'

    # Bounded: a wedged driver makes nvidia-smi block forever, and it is queried before
    # any benchmark runs, so a hang here costs the whole report.
    $csv  = Invoke-Bounded -Exe $smi -Argv @("--query-gpu=$q", '--format=csv') -TimeoutSec 45 -Label 'nvidia-smi csv'
    $full = Invoke-Bounded -Exe $smi -Argv @('-q') -TimeoutSec 45 -Label 'nvidia-smi -q'
    # Throttle/clock-event reasons: why the card was slow, not just that it was.
    $thr  = Invoke-Bounded -Exe $smi -Argv @('-q','-d','PERFORMANCE,CLOCK,POWER,TEMPERATURE,ECC') -TimeoutSec 45 -Label 'nvidia-smi -d'
    # Row remapping (Ampere+). Usually N/A on GeForce, but decisive when it is not.
    $rows = Invoke-Bounded -Exe $smi -Argv @('-q','-d','ROW_REMAPPER') -TimeoutSec 30 -Label 'nvidia-smi rows'

    $gpuCount = 0
    if ($csv.stdout) { $gpuCount = [Math]::Max(0, (@($csv.stdout -split "`n" | Where-Object { $_.Trim() }).Count - 1)) }

    [ordered]@{
        exe_path       = $smi
        query_fields   = $q
        gpu_count      = $gpuCount
        csv            = $csv.stdout
        csv_ok         = $csv.ok
        csv_stderr     = $csv.stderr
        full_dump      = $full.stdout
        perf_dump      = $thr.stdout
        row_remapper   = $rows.stdout
        any_timeout    = [bool]($csv.timedout -or $full.timedout -or $thr.timedout -or $rows.timedout)
        note           = 'csv has one row per GPU after the header. On a multi-GPU box, confirm which index the benchmarks targeted via meta.gpu_index_used.'
    }
}

# ================================================================ PREFLIGHT GATE
# Runs BEFORE any measurement. Any of these invalidates every performance number,
# measured probes included. Better to refuse than hand back a confident wrong answer.
Step "Preflight"
$blockers = @()
if ($R.system.battery.present -and $R.system.battery.on_ac_power -eq $false) {
    $blockers += 'ON BATTERY POWER - CPU and GPU are power-throttled. Plug in.'
}
if ($R.system.pending_reboot) {
    $blockers += 'PENDING REBOOT from Windows Update - a machine mid-update benchmarks far below normal and runs hot for no hardware fault. Reboot first.'
}
# TiWorker and TrustedInstaller LINGER IDLE for roughly ten minutes after any servicing
# operation, so their mere presence is not evidence that an update is running. Gating on
# presence refused to benchmark a machine that was measurably doing nothing (0.00s CPU over
# 20s), which is the most common state to find them in. Gate on actual CPU burn instead.
$wuNames  = @('TiWorker','TrustedInstaller','MoUsoCoreWorker')
$wuFilter = ($wuNames | ForEach-Object { "Name='$($_).exe'" }) -join ' OR '
function Get-WuCpuSeconds {
    # Win32_Process, not Get-Process: an unelevated caller is denied .TotalProcessorTime on
    # these processes and silently reads back nothing.
    $t = 0.0
    foreach ($wp in @(Get-CimInstance Win32_Process -Filter $wuFilter -ErrorAction SilentlyContinue)) {
        $t += ($wp.KernelModeTime + $wp.UserModeTime) / 1e7
    }
    $t
}
$wu     = @(Get-Process $wuNames -ErrorAction SilentlyContinue)
$wuNote = $null
$wuBurn = $null
if ($wu.Count -gt 0) {
    $wuSeen = ($wu.ProcessName | Sort-Object -Unique) -join ', '
    $c0 = Get-WuCpuSeconds
    Start-Sleep -Seconds 3
    $wuBurn = [math]::Round((Get-WuCpuSeconds) - $c0, 2)
    if ($wuBurn -gt 0.3) {          # >10% of one core = really servicing, not lingering
        $blockers += "WINDOWS UPDATE ACTIVE ($wuSeen) - burned ${wuBurn}s CPU in 3s. Results will be wrong. Wait for it to finish."
    } else {
        $wuNote = "Update host processes present ($wuSeen) but idle - ${wuBurn}s CPU over 3s. Not a blocker."
    }
}
# ONE sample of this counter is not a measurement. Observed on an otherwise idle box:
# 9.0, 6.5, 8.0, 25.8, 42.9, 20.0 percent across six consecutive seconds - a single read
# passes or fails at random, and a false fail throws away a 25-minute run. Take the
# median of several, and name the processes actually responsible so the message is
# actionable instead of just alarming.
$cpuSamples = @()
try { $cpuSamples = @((Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 5 -ErrorAction Stop).CounterSamples.CookedValue) } catch { }
$cpuMedian = $null
if ($cpuSamples.Count -gt 0) {
    $sorted    = @($cpuSamples | Sort-Object)
    $cpuMedian = [math]::Round($sorted[[int]([math]::Floor($sorted.Count / 2))])
}
# guarded: if the environment probe failed, $R.environment is a message string, not a
# dictionary, and assigning into it would take the whole run down at the last gate.
if ($R.environment -is [System.Collections.IDictionary]) {
    $R.environment.cpu_load_samples = @($cpuSamples | ForEach-Object { [math]::Round($_, 1) })
    $R.environment.cpu_load_median  = $cpuMedian
}
if ($cpuMedian -ne $null -and $cpuMedian -gt 25) {
    $hogs = @(Get-Process -ErrorAction SilentlyContinue |
              Where-Object { $_.Id -ne $PID } |
              Sort-Object CPU -Descending | Select-Object -First 4 |
              ForEach-Object { "$($_.ProcessName) ($([math]::Round($_.CPU))s CPU)" })
    $blockers += "BACKGROUND CPU LOAD ${cpuMedian}% (median of $($cpuSamples.Count) samples) - close these first: $($hogs -join ", ")"
}
$R.preflight = [ordered]@{
    ambient_c        = if ($AmbientC -gt 0) { $AmbientC } else { $null }
    ambient_note     = if ($AmbientC -gt 0) { $null } else { 'NOT SUPPLIED - pass -AmbientC <room temp> or every temperature below is unjudgeable.' }
    power_plan       = $R.environment.power_plan
    blockers         = $blockers
    windows_update   = [ordered]@{ processes_present = $wu.Count; cpu_seconds_in_3s = $wuBurn; note = $wuNote }
    benchmarks_valid = ($blockers.Count -eq 0)
    forced           = [bool]$Force
}
$runPerf = $true
if ($blockers.Count -gt 0) {
    Write-Host "`n!!! PREFLIGHT FAILED !!!" -ForegroundColor Red
    foreach ($b in $blockers) { Write-Host "  - $b" -ForegroundColor Red }
    if (-not $Force) {
        Write-Host "  Skipping all performance tests. Fix the above and rerun, or pass -Force.`n" -ForegroundColor Yellow
        $SkipTools = $true
        $runPerf = $false
        $R.preflight.action = 'all performance tests skipped'
    } else {
        Write-Host "  -Force given: running anyway. RESULTS ARE NOT TRUSTWORTHY.`n" -ForegroundColor Yellow
        $R.preflight.action = 'ran anyway under -Force; results untrustworthy'
    }
}

# ================================================================ MEASURED PROBES
# These MEASURE rather than ask. Everything above is what the machine claims;
# this section is physics. No downloads, no admin, no external tools.
if ($runPerf) { Step "Measuring (cache sweep, memory bandwidth)" } else { Step "Measured probes SKIPPED (preflight)" }

# Cache-size sweep. The point where access latency jumps to DRAM speed IS the real L3
# size, so this separates a Ryzen 5 5500 (16MB) from a 5600 (32MB) and defeats a
# spoofed CPU brand string, which no amount of reading registry values can do.
$R.measured_cache = if (-not $runPerf) { @{ skipped = 'preflight failed'; blockers = $blockers } } else { Try-Get 'cachesweep' {
    # C# returns plain doubles. Formatting happens in PowerShell - building JSON with
    # AppendFormat means escaping braces inside a format string, which is how the
    # literal "F2" ended up in the output the first time.
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
public static class CacheProbe {
  public static long Guard;
  public static int[] Sizes() {
    return new int[]{4,8,16,32,64,128,256,512,1024,2048,4096,6144,8192,12288,16384,24576,32768,49152,65536};
  }
  public static double[] Sweep(long iters) {
    int[] kbs = Sizes();
    double[] res = new double[kbs.Length];
    long guard = 0;
    for (int k = 0; k < kbs.Length; k++) {
      int n = (kbs[k] * 1024) / 4;
      int[] a = new int[n];
      // Sattolo cycle: one single random cycle over all elements. Each load's ADDRESS
      // comes from the previous load's VALUE, so no prefetcher can predict the stream
      // and the JIT cannot hoist or vectorise it.
      for (int i = 0; i < n; i++) a[i] = i;
      var rnd = new Random(12345);
      for (int i = n - 1; i > 0; i--) { int j = rnd.Next(i); int t = a[i]; a[i] = a[j]; a[j] = t; }
      int idx = 0;
      for (int w = 0; w < n; w++) idx = a[idx];          // fault in every page + warm up
      var sw = Stopwatch.StartNew();
      long acc = 0;
      for (long i = 0; i < iters; i++) { idx = a[idx]; acc += idx; }
      sw.Stop();
      guard += acc & 1;                                   // consumed, so the JIT keeps the loop
      res[k] = sw.Elapsed.TotalMilliseconds * 1e6 / iters;
    }
    Guard = guard;
    return res;
  }
}
'@ -ErrorAction Stop
    # Timing hygiene: pin to one core so a migration cannot corrupt a short sample, raise
    # priority so the scheduler does not, and take the MINIMUM of 3 passes - the minimum is
    # the one pass that was not interrupted. A mean would fold interrupt noise into a fake
    # cache boundary.
    $proc = [Diagnostics.Process]::GetCurrentProcess()
    $oldPrio = $proc.PriorityClass
    $oldAff  = $proc.ProcessorAffinity
    $sizes = [CacheProbe]::Sizes()
    $best = New-Object 'double[]' $sizes.Length
    for ($i = 0; $i -lt $best.Length; $i++) { $best[$i] = [double]::MaxValue }
    $reps = 3
    try {
        $proc.PriorityClass = 'High'
        # core 1, not core 0 - core 0 takes the bulk of interrupt handling
        if ([Environment]::ProcessorCount -gt 1) { $proc.ProcessorAffinity = [IntPtr]2 }
        for ($r = 0; $r -lt $reps; $r++) {
            $lat = [CacheProbe]::Sweep(1500000)
            for ($i = 0; $i -lt $sizes.Length; $i++) {
                if ($lat[$i] -lt $best[$i]) { $best[$i] = $lat[$i] }
            }
        }
    } finally {
        $proc.PriorityClass = $oldPrio
        $proc.ProcessorAffinity = $oldAff
    }

    # background load during the sweep invalidates it - record so it is not silently trusted
    $bg = $null
    try { $bg = [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples[0].CookedValue, 1) } catch { }

    $pts = @()
    $prev = 0
    for ($i = 0; $i -lt $sizes.Length; $i++) {
        $ns = [math]::Round($best[$i], 2)
        $pts += [ordered]@{
            kb            = $sizes[$i]
            ns_per_access = $ns
            step_here     = [bool]($prev -gt 0 -and $ns -gt ($prev * 1.6))
        }
        $prev = $ns
    }
    [ordered]@{
        method       = 'dependent pointer-chase over a Sattolo permutation; prefetch-proof and JIT-proof'
        unit         = 'nanoseconds per random access'
        how_to_read  = 'Latency rises in steps. Each step_here=true is a cache boundary. The last step before latency settles at roughly 60-130ns marks where the working set stops fitting in L3 - that size IS the real L3, whatever the CPU name claims. Ryzen 5 5500 = 16MB, 5600 = 32MB.'
        bonus        = 'The final DRAM plateau doubles as an XMP/EXPO detector: on DDR4 roughly 65-72ns means a tuned high-speed kit, 85-95ns means JEDEC defaults.'
        caveat       = 'Runs on 4KB pages, so points above ~16MB carry extra TLB-miss cost. Judge the STEP POSITION, not the absolute value.'
        reps         = $reps
        aggregation  = 'minimum of reps (not mean - the minimum is the uninterrupted pass)'
        pinned_core  = 1
        priority     = 'High'
        stopwatch_is_high_resolution = [Diagnostics.Stopwatch]::IsHighResolution
        stopwatch_frequency_hz       = [Diagnostics.Stopwatch]::Frequency
        background_cpu_pct_after     = $bg
        valid                        = ([Diagnostics.Stopwatch]::IsHighResolution -and ($null -eq $bg -or $bg -lt 15))
        jit_guard    = [CacheProbe]::Guard
        points       = $pts
    }
} }

# winsat ships inside Windows. No download. Free memory-bandwidth and disk cross-check.
$R.winsat = Try-Get 'winsat' {
    $o = [ordered]@{}
    foreach ($t in @('mem','cpu')) {
        $w = Invoke-Bounded -Exe 'winsat.exe' -Argv @($t,'-v') -TimeoutSec 120 -Label "winsat $t"
        $o[$t] = $w.stdout
        if ($w.timedout) { $o["${t}_note"] = 'timed out after 120s and was killed' }
    }
    $o.note = 'winsat mem gives system memory bandwidth in GB/s - use it to sanity-check whether RAM is running dual-channel. Needs admin; without it these come back empty.'
    $o
}

# LibreHardwareMonitorLib.dll is the ONLY free scriptable route to CPU package
# temperature and power - it ships its own signed driver. OCCT cannot do this:
# OCCT's CLI and CSV export are Enterprise-license only.
$R.sensors = Try-Get 'sensors' {
    $dll = Get-ChildItem -Path $ToolsDir -Filter 'LibreHardwareMonitorLib.dll' -Recurse -File -ErrorAction SilentlyContinue |
           Select-Object -First 1
    if (-not $dll) {
        return @{ unavailable = 'LibreHardwareMonitorLib.dll not in tools folder. Without it there is NO CPU temperature or CPU package power in this report - no user-mode API exposes them.' }
    }
    # Do NOT gate this on admin. Verified 2026-08-27: without elevation the GPU sensors
    # still work (they come from the vendor driver), while CPU power/temperature and
    # motherboard SuperIO fan/voltage do not (those need MSR/LPC access via the kernel
    # driver). Gating the whole block on admin throws away real GPU telemetry.
    Unblock-File $dll.FullName -ErrorAction SilentlyContinue
    Add-Type -Path $dll.FullName -ErrorAction Stop
    $c = New-Object LibreHardwareMonitor.Hardware.Computer
    $c.IsCpuEnabled = $true; $c.IsGpuEnabled = $true; $c.IsMemoryEnabled = $true
    $c.IsMotherboardEnabled = $true; $c.IsStorageEnabled = $true; $c.IsControllerEnabled = $true
    $c.Open()
    $out = @()
    foreach ($hw in $c.Hardware) {
        $hw.Update()
        foreach ($sub in $hw.SubHardware) { $sub.Update() }
        $sensors = @($hw.Sensors) + @($hw.SubHardware | ForEach-Object { $_.Sensors })
        foreach ($s in $sensors) {
            if ($null -eq $s.Value) { continue }
            $out += [ordered]@{
                hardware = $hw.Name; hardware_type = "$($hw.HardwareType)"
                sensor = $s.Name; type = "$($s.SensorType)"
                value = [math]::Round([double]$s.Value, 2)
                unit = switch ("$($s.SensorType)") {
                    'Temperature' {'C'} 'Power' {'W'} 'Clock' {'MHz'} 'Fan' {'RPM'}
                    'Load' {'%'} 'Voltage' {'V'} 'Data' {'GB'} 'Throughput' {'B/s'} default {'?'}
                }
            }
        }
    }
    $c.Close()

    # Which hardware classes actually produced usable readings. A CPU that reports
    # 28 sensors all reading 0 is NOT a cold CPU - it is a missing driver, and the
    # difference has to be visible or it reads as "runs ice cold".
    $byType = @{}
    foreach ($s in $out) {
        $k = $s.hardware_type
        if (-not $byType.ContainsKey($k)) { $byType[$k] = @{ total = 0; nonzero = 0 } }
        $byType[$k].total++
        if ($s.value -ne 0) { $byType[$k].nonzero++ }
    }
    $cov = [ordered]@{}
    foreach ($k in ($byType.Keys | Sort-Object)) {
        $cov[$k] = "$($byType[$k].nonzero)/$($byType[$k].total) sensors non-zero"
    }
    $cpuTemp = @($out | Where-Object { $_.hardware_type -eq 'Cpu' -and $_.type -eq 'Temperature' -and $_.value -gt 0 })
    $cpuPwr  = @($out | Where-Object { $_.hardware_type -eq 'Cpu' -and $_.type -eq 'Power'       -and $_.value -gt 0 })

    [ordered]@{
        state                    = 'idle_baseline'
        captured_before_any_load = $true
        elevated                 = $isAdmin
        coverage_by_hardware     = $cov
        cpu_temperature_available = ($cpuTemp.Count -gt 0)
        cpu_power_available       = ($cpuPwr.Count -gt 0)
        gating_note = if ($isAdmin) { 'elevated - CPU and motherboard sensors should be present' }
                      else { 'NOT elevated: GPU sensors work, but CPU temperature/power and motherboard fan/voltage are unavailable. CPU sensors reading 0 here mean NO DATA, not a cold CPU.' }
        sensors                  = $out
    }
}

# ================================================================ EXTERNAL TOOLS
# Each entry: exe name + args + where results land. Output captured RAW, never parsed.
if (-not $SkipTools) {
    Step "Running benchmark tools from $ToolsDir"
    # Do not silently accept an empty or wrong tools folder. "0 tools found" and
    # "all tools passed" must never look the same in the report.
    $toolsDirExisted = Test-Path $ToolsDir
    if (-not $toolsDirExisted) { New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null }
    $exeCount = @(Get-ChildItem $ToolsDir -Recurse -File -Include *.exe,*.dll -ErrorAction SilentlyContinue).Count
    $R.meta.tools_dir          = (Resolve-Path $ToolsDir -ErrorAction SilentlyContinue).Path
    $R.meta.tools_dir_existed  = $toolsDirExisted
    $R.meta.tools_dir_binaries = $exeCount
    if (-not $toolsDirExisted -or $exeCount -eq 0) {
        $R.meta.TOOLS_WARNING = "No benchmark binaries found in '$ToolsDir'. Every benchmark below is 'not_present'. This is NOT evidence of healthy hardware - nothing was measured."
        Write-Host "  WARNING: no tool binaries in $ToolsDir - all benchmarks will be skipped." -ForegroundColor Red
    } else {
        Note "$exeCount binaries available"
    }

    # timeout_s : hard kill after this.
    # self_exits: does the tool return to the shell on its own? If true, hitting the
    #             timeout is an ERROR (usually a modal dialog), not a normal outcome.
    # marker    : a string that must appear in the output. Its ABSENCE is how you tell
    #             "ran and worked" from "opened a dialog and got killed" - which exit
    #             code alone cannot distinguish.
    $tools = @(
        # CPU-Z writes relative to its own exe directory and appends the extension itself,
        # so pass a bare stem and sweep the exe dir afterwards.
        # CPU-Z writes the report within a couple of seconds and then does NOT exit, so
        # self_exits=$false: being killed at the timeout is the expected ending here, the
        # same as memtest_vulkan. Left as self_exits=$true it burned 60s and was labelled
        # FAILED_hung_probably_modal_dialog even though the report had been written fine.
        @{ key='cpuz_report';   exe='cpuz.exe';        args=@('-txt=$OUTNOEXT');             out='cpuz_report.txt'; long=$false; timeout_s=25; self_exits=$false; marker=$null }
        # cpuz_bench removed. CPU-Z's -bench flag opens the GUI and waits for a click; it
        # burned the full 180s timeout and was recorded as FAILED_hung_probably_modal_dialog.
        # CPU-Z has no headless bench mode - only -txt= works without a window.
        # GPU-Z: the -dump separator is a SPACE, not '='. With '=' it is a no-op and the
        # GUI just sits there until the timeout.
        @{ key='gpuz'; unobtainable='TechPowerUp gates the download behind a server-selection form. Not a real gap: real VRAM size comes from the registry qwMemorySize plus memtest_vulkan, and the VBIOS name it would add is unverifiable testimony anyway';        exe='GPU-Z.exe';       args=@('-dump','$OUT');                out='gpuz.xml'; long=$false; timeout_s=90; self_exits=$true; marker=$null }
        @{ key='crystaldiskinfo'; unobtainable='crystalmark.info and SourceForge both gate the download. Not a real gap: smartctl already returns the full SMART attribute set as JSON'; exe='DiskInfo64.exe'; args=@('/CopyExit');                out=$null; long=$false; timeout_s=60; self_exits=$true; marker=$null }
        # Cinebench is a GUI-subsystem exe: it does NOT attach to a redirected stdout.
        # It has to be launched through cmd's `start /b /wait` or stdout comes back EMPTY.
        # Handled specially below. AllTests runs single+multi in ONE invocation - launching
        # twice reloads the whole scene and doubles the time cost.
        # MinimumTestDuration=1 (not 0 - 0 is undocumented) removes the 10-minute floor.
        @{ key='cinebench_all'; unobtainable='Cinebench download is account-gated at Maxon and the package is ~500MB, too large to bundle'; exe='Cinebench.exe'; args=@('CINEBENCH_WRAP','g_CinebenchAllTests=true','g_CinebenchMinimumTestDuration=1'); out=$null; long=$false; timeout_s=420; self_exits=$true; marker='CB' }
        @{ key='7zip_bench';   exe='7za.exe';         args=@('b');                          out=$null; long=$false; timeout_s=100; self_exits=$true; marker='MIPS' }
        @{ key='7z_bench';     exe='7z.exe';          args=@('b');                          out=$null; long=$false; timeout_s=100; self_exits=$true; marker='MIPS' }
        @{ key='zstd_bench';   exe='zstd.exe';        args=@('-b1','-e5');                  out=$null; long=$false; timeout_s=180; self_exits=$true; marker='MB/s' }
        @{ key='openssl_aes'; unobtainable='no license-clean portable Windows build to redistribute. CPU throughput is already covered by 7-Zip, zstd and y-cruncher';  exe='openssl.exe';     args=@('speed','-evp','aes-256-gcm'); out=$null; long=$false; timeout_s=180; self_exits=$true; marker='aes' }
        # 'bench 1b' removed: one billion digits needs several GB of scratch space and
        # y-cruncher spills to DISK when it does not fit in RAM - gigabytes written to the
        # seller's drive, which this tool must never do. ycruncher_bench (500m) stays in
        # RAM on any 8GB machine and already gives the throughput plus the Spot Check.
        # NO -c FLAG. -c CREATES/SIZES A FILE = a write to the seller's drive.
        # -w0 = 100% reads. -Sh = FILE_FLAG_NO_BUFFERING, mandatory or the Windows page
        # cache reports ~10x the real speed. Target is an existing large file.
        @{ key='diskspd_seq';  exe='diskspd.exe';     args=@('-d10','-W3','-w0','-b1M','-o8','-t1','-si','-Su','-L','$BIGFILE'); out=$null; long=$false; timeout_s=60 }
        @{ key='diskspd_4k';   exe='diskspd.exe';     args=@('-d10','-W3','-w0','-b4K','-r','-o32','-t4','-Su','-L','$BIGFILE'); out=$null; long=$false; timeout_s=60 }

        # ---- free + open source + CLI. These are the good ones. ----
        # memtest_vulkan: passing an integer as argv1 sets interactive=false AND selects
        # the device index - undocumented but present in its source. There is NO duration
        # flag, so it MUST be killed externally; it writes memtest_vulkan.log in its CWD.
        # Pass string in the log: "memtest_vulkan: no any errors, testing PASSed."
        # memtest_vulkan: an integer as argv1 sets interactive=false AND selects the device.
        # Undocumented, confirmed in its source. No duration flag exists - it must be killed
        # externally, so self_exits=false and hitting the timeout is EXPECTED. It duplicates
        # stdout to memtest_vulkan.log in its own directory, swept below.
        @{ key='memtest_vulkan'; exe='memtest_vulkan.exe'; args=@('$GPUIDX1');              out=$null; long=$true; timeout_s=330; self_exits=$false; marker='iteration' }
        # NOTE: memtest_vulkan echoes the device it selected, e.g.
        #   "Standard 5-minute test of 1: Bus=0x01:00 DevId=0x67EF 4GB Radeon RX 560X Series"
        # That line is both the device confirmation AND a VRAM capacity witness.
        # GravityMark renderer tokens are bare: -direct3d12 / -vulkan / -opengl.
        # There is no "-api" flag. Score arrives on stdout as:  M:  <time>: FPS: <number>
        @{ key='gravitymark_d3d12'; unobtainable='GravityMark has no direct download URL - fetch it manually from gravitymark.tellusim.com'; exe='GravityMark.exe'; args=@('-vsync','0','-fps','1','-benchmark','1','-close','1','-fullscreen','0','-width','1920','-height','1080','-times','$OUTDIR\gm_times_d3d12.txt','-direct3d12'); out=$null; long=$false; timeout_s=300; self_exits=$true; marker='FPS:' }
        @{ key='gravitymark_vk'; unobtainable='GravityMark has no direct download URL - fetch it manually from gravitymark.tellusim.com';    exe='GravityMark.exe'; args=@('-vsync','0','-fps','1','-benchmark','1','-close','1','-fullscreen','0','-width','1920','-height','1080','-times','$OUTDIR\gm_times_vk.txt','-vulkan');     out=$null; long=$false; timeout_s=300; self_exits=$true; marker='FPS:' }
        # vkpeak: measures ACTUAL fp32 throughput and memory bandwidth. This is what closes
        # the SM/CU-count gap - GPU-Z only reports what the driver claims, but
        #   units = FLOPS / (lanes_per_unit * 2 * measured_clock)
        # is physics. Expect 70-85% of theoretical, so it gives a TIER not an exact count:
        # it cleanly separates a 36-SM card from a 24-SM one. Measured bandwidth also
        # reveals real bus width, which is physical traces and cannot be flashed.
        @{ key='vkpeak';       exe='vkpeak.exe';      args=@('$GPUIDX');                    out=$null; long=$false; timeout_s=110; self_exits=$true; marker='fp32' }
        # clpeak is a second opinion on vkpeak's numbers, not a necessity, and it iterates
        # every device so it is slow on a machine with an iGPU + dGPU. long=true so -Quick
        # skips it.
        @{ key='clpeak';       exe='clpeak.exe';      args=@('--vulkan','--json-file','$OUTDIR\clpeak.json'); out=$null; long=$true; timeout_s=150; self_exits=$true; marker=$null }
        # smartctl -x -j = JSON. Handled specially below.
        @{ key='smartctl';     exe='smartctl.exe';    args=@('SPECIAL');                    out=$null; long=$false; timeout_s=90; self_exits=$true; marker=$null }
        # y-cruncher: bounded, self-checking, fully non-interactive. Replaces TestMem5 (no
        # CLI exists) and OCCT memory (Enterprise-only CLI).
        # status:none stops the live status line from filling stdout with redraw garbage.
        # pause:-2 stops it hanging on an error.
        # -od:0 suppresses the digit output. Without it y-cruncher wrote a 97MB digit file
        # per run (476MB for the 1b size) into its own folder - a large pointless write to
        # the seller's drive. Verified: the Spot Check still reports with -od:0, so nothing
        # of value is lost. Only an 11KB validation file remains.
        @{ key='ycruncher_bench'; exe='y-cruncher.exe'; args=@('skip-warnings','pause:-2','status:none','colors:0','bench','500m','-od:0'); out=$null; long=$false; timeout_s=300; self_exits=$true; marker='seconds' }
        @{ key='ycruncher_stress';exe='y-cruncher.exe'; args=@('skip-warnings','pause:-2','status:none','colors:0','stress','-D:45','-TL:180','VT3','FFTv4','SFTv4'); out=$null; long=$true; timeout_s=260; self_exits=$true; marker=$null }
        # FurMark 2 takes SECONDS and double-dash flags. FurMark 1.x takes MILLISECONDS and
        # slash-flags. Only whichever you actually have gets found.
        # --no-score-box is MANDATORY on v2: with the score box shown, --benchmark does not
        # return to the shell and the process hangs until the timeout.
        # --furmark-vram-test-gb forces an allocation of a SPECIFIED size - a second,
        # independent VRAM capacity witness. --artifact-scanner catches visual corruption.
        # --demo is MANDATORY. Without it FurMark starts, enumerates adapters and exits
        # after one second having benchmarked nothing, while still returning success.
        # --hpgfx 1 is what makes a hybrid iGPU+dGPU laptop actually run on the dGPU.
        # Results are written NEXT TO furmark.exe as _scores.csv and _furmark_log.txt,
        # not to --export-dir. The log is the authoritative one for temperature: on a
        # hybrid machine the CSV max_gpu_temp column reported the iGPU (59C) while the
        # log correctly showed the dGPU reaching 82C.
        @{ key='furmark2';     exe='furmark.exe';     args=@('--demo','furmark-gl','--benchmark','--width','1920','--height','1080','--max-time','120','--no-score-box','--gpu-index','$GPUIDX','--hpgfx','1','--log-gpu-data','--log-gpu-index','$GPUIDX','--export-dir','$OUTDIR','--artifact-scanner','--artifact-scanner-interval','100'); out=$null; long=$true; timeout_s=280; self_exits=$true; marker=$null }
        @{ key='furmark1';     exe='FurMark.exe';     args=@('/nogui','/noscore','/run_mode=1','/width=1920','/height=1080','/msaa=0','/max_time=120000','/log_score','/log_temperature'); out=$null; long=$true; timeout_s=280; self_exits=$true; marker=$null }
        # dxdiag ships with Windows. No download. Full adapter list, every monitor with its
        # native mode, and a Problem Devices section. /whql:off avoids a network stall.
        @{ key='dxdiag';       exe='dxdiag.exe';      args=@('/whql:off','/x','$OUT');      out='dxdiag.xml'; long=$false; timeout_s=90; self_exits=$true; marker=$null }

        # ---- personal-use tools. Fine for us, cannot be redistributed. ----
        # OCCT: the CLI and CSV/JSON export are ENTERPRISE-LICENSE ONLY. Free build is
        # GUI-only with a 1-hour cap. These entries run only if you own a licensed build;
        # the free one ignores the switches. Do NOT rely on OCCT for CPU temp or the PSU
        # test - LibreHardwareMonitor + the combined-load test below cover those instead.
        @{ key='occt_cpu'; unobtainable='OCCT''s CLI and CSV/JSON export are Enterprise-licence only; the free build is GUI-only with a 1-hour cap';     exe='OCCT.exe';        args=@('-t=cpu','-dur=300','-a=1');   out=$null;         long=$true;  timeout_s=480 }
        @{ key='occt_power'; unobtainable='OCCT''s CLI and CSV/JSON export are Enterprise-licence only; the free build is GUI-only with a 1-hour cap';   exe='OCCT.exe';        args=@('-t=power','-dur=180','-a=1'); out=$null;         long=$true;  timeout_s=360 }
        @{ key='3dmark'; unobtainable='3DMark command-line automation requires the paid Professional edition';       exe='3DMarkCmd.exe';   args=@('--definition=timespy.dmdef','--export=$OUT'); out='timespy.xml'; long=$true; timeout_s=900 }
        # PresentMon 2.3.1+ needs no admin. Only useful if a game is already installed.
        @{ key='presentmon';   exe='PresentMon.exe';  args=@('--timed','20','--terminate_after_timed','--output_file','$OUT'); out='frames.csv'; long=$false; timeout_s=120 }
        # Dropped deliberately:
        #   TestMem5      - not scriptable (use ycruncher_stress)
        #   Superposition - Unigine CLI is Professional-edition only (use GravityMark)
        #   Novabench     - CLI is a paid tier, and one coarse score is not diagnostic
    )

    $R.tool_runs = [ordered]@{}

    # DiskSpd needs an EXISTING large file (we never pass -c, which would write).
    # With admin, target the raw device read-only instead - no file needed, and it
    # measures the whole drive rather than wherever the filesystem put one file.
    # EVERY physical drive, not one. Drive #0 is very often the DATA drive: on this
    # machine #0 was the 1TB HDD and the boot SSD was #1, so testing only #0 measured
    # the wrong disk and left the drive that actually matters unverified.
    $bigTargets = @()
    $bigTarget  = $null
    $bigWhy     = $null
    if ($isAdmin) {
        foreach ($dk in @(Get-Disk -ErrorAction SilentlyContinue | Sort-Object Number)) {
            $bigTargets += [pscustomobject]@{
                label  = "disk$($dk.Number)"
                target = "#$($dk.Number)"
                why    = "raw physical drive $($dk.Number) - $($dk.FriendlyName), $([math]::Round($dk.Size/1GB))GB, $(if ($dk.IsBoot) { 'BOOT DRIVE' } else { 'data drive' }), read-only"
            }
        }
        if ($bigTargets.Count -eq 0) {   # Get-Disk unavailable - fall back to drive 0 alone
            $bigTargets += [pscustomobject]@{ label='disk0'; target='#0'; why='raw physical drive 0, read-only (Get-Disk failed, so other drives were never enumerated)' }
        }
    } else {
        # Search every fixed volume, not just C: - a "1TB SSD + 2TB HDD" claim is only
        # verified by testing both, and the second drive is the one sellers lie about.
        # Recursing a whole volume takes minutes. Search shallow (2 levels) from each
        # fixed volume root plus a few directories that reliably hold large files, and
        # stop as soon as something big enough turns up.
        # One big file PER VOLUME. Stopping at the first hit tested whichever volume was
        # scanned first and silently left the rest unmeasured.
        $deadline = (Get-Date).AddSeconds(40)
        foreach ($v in (Get-Volume -ErrorAction SilentlyContinue |
                        Where-Object { $_.DriveType -eq 'Fixed' -and $_.DriveLetter })) {
            if ((Get-Date) -gt $deadline) { break }
            $root = "$($v.DriveLetter):\"
            $dirs = @($root)
            if ($v.DriveLetter -eq $env:SystemDrive.TrimEnd(':')) { $dirs += @("$env:WINDIR\Installer", "${env:ProgramFiles}") }
            $dirs += @(Get-ChildItem $root -Directory -ErrorAction SilentlyContinue |
                       Select-Object -First 12 | ForEach-Object { $_.FullName })
            foreach ($dir in $dirs) {
                if ((Get-Date) -gt $deadline) { break }
                if (-not (Test-Path $dir)) { continue }
                $cand = Get-ChildItem $dir -File -Depth 2 -ErrorAction SilentlyContinue |
                        Where-Object { $_.Length -gt 300MB } |
                        Sort-Object Length -Descending | Select-Object -First 1
                if ($cand) {
                    $bigTargets += [pscustomobject]@{
                        label  = "vol$($v.DriveLetter)"
                        target = $cand.FullName
                        why    = "existing file, $([math]::Round($cand.Length/1MB))MB, volume $($v.DriveLetter): (filesystem-level, not raw device - slower than the drive true ceiling)"
                    }
                    break
                }
            }
        }
        if ($bigTargets.Count -eq 0) { $bigWhy = 'no existing file >300MB found on any volume and not admin - storage perf skipped' }
    }
    if ($bigTargets.Count -gt 0) { $bigTarget = $bigTargets[0].target; $bigWhy = $bigTargets[0].why }
    $R.meta.diskspd_target      = $bigTarget
    $R.meta.diskspd_target_note = $bigWhy
    $R.meta.diskspd_targets     = @($bigTargets | ForEach-Object { "$($_.label) = $($_.target) ($($_.why))" })
    $R.meta.diskspd_limitation  = if ($bigTargets.Count -eq 0) {
        'NO drive was speed-tested. Storage performance is UNKNOWN.'
    } elseif ($isAdmin) {
        "$($bigTargets.Count) physical drive(s) tested at the raw device level. Results appear as diskspd_seq__diskN / diskspd_4k__diskN - match N to the storage[] entry by size."
    } else {
        "$($bigTargets.Count) volume(s) tested through the filesystem (not elevated, so no raw device access). A drive with no large file on it was NOT tested. Filesystem-level numbers understate the drive."
    }

    # Which adapter GPU tools should target. Vulkan enumeration order is not guaranteed
    # to match WMI order, so this is a best guess unless overridden with -GpuIndex.
    $gpuIdx = "$GpuIndex"
    $R.meta.gpu_index_used = $gpuIdx
    $R.meta.memtest_index_used = $MemtestIndex
    $R.meta.gpu_index_note = 'GpuIndex goes to vkpeak/FurMark (0-based Vulkan order); MemtestIndex goes to memtest_vulkan (its own 1-based list of testable devices - NOT GpuIndex+1). Vulkan device order may differ from WMI order - verify from each tool output which device it actually selected.'

    # Clone each $BIGFILE-consuming entry once per target so every drive gets measured.
    # Key becomes e.g. diskspd_seq__disk1 - the suffix says which drive the numbers are from.
    if ($bigTargets.Count -gt 0) {
        $expanded = @()
        foreach ($t in $tools) {
            if (($t.args -join ' ') -match '\$BIGFILE') {
                foreach ($bt in $bigTargets) {
                    $clone = @{}
                    foreach ($ck in $t.Keys) { $clone[$ck] = $t[$ck] }
                    $clone.key         = "$($t.key)__$($bt.label)"
                    $clone.args        = @($t.args | ForEach-Object { $_.Replace('$BIGFILE', $bt.target) })
                    $clone.disk_target = $bt.target
                    $clone.disk_why    = $bt.why
                    $expanded += $clone
                }
            } else { $expanded += $t }
        }
        $tools = $expanded
    }

    foreach ($t in $tools) {
        if ($Quick -and $t.long) {
            $R.tool_runs[$t.key] = @{ status = 'skipped'; reason = 'quick mode' }
            continue
        }
        # search tools dir recursively - people unzip into subfolders. Skip the download
        # staging dir, and prefer 64-bit builds when a package ships both.
        $found = Get-ChildItem -Path $ToolsDir -Filter $t.exe -Recurse -File -ErrorAction SilentlyContinue |
                 Where-Object { $_.FullName -notmatch '\\_dl\\' } |
                 Sort-Object @{ Expression = { if ($_.FullName -match '(bin32|\\x86\\|arm64|win32)') { 1 } else { 0 } } },
                             @{ Expression = { $_.FullName.Length } } |
                 Select-Object -First 1
        if (-not $found) {
            # Some entries ship WITH Windows - dxdiag is in System32 on every machine and
            # will never be in tools\. Dropping straight to not_present reported an
            # always-available tool as a missing one, which reads as an untested gap.
            foreach ($sysDir in @("$env:WINDIR\System32", "$env:WINDIR\Sysnative", "$env:WINDIR")) {
                $cand = Join-Path $sysDir $t.exe
                if (Test-Path -LiteralPath $cand) { $found = Get-Item -LiteralPath $cand -ErrorAction SilentlyContinue; break }
            }
            if (-not $found) {
                $onPath = Get-Command $t.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($onPath) { $found = Get-Item -LiteralPath $onPath.Source -ErrorAction SilentlyContinue }
            }
        }
        if (-not $found) {
            # Separate "we could never get this" from "nobody downloaded it yet". Lumping
            # them together made a list of 20 entries look like 20 untested gaps when a
            # third of them are paid-CLI products that no free build can ever provide.
            if ($t.unobtainable) {
                $R.tool_runs[$t.key] = @{ status = 'unavailable_by_licence'; expected_exe = $t.exe; reason = $t.unobtainable }
            } else {
                $R.tool_runs[$t.key] = @{ status = 'not_present'; expected_exe = $t.exe
                                          reason = 'binary not found in the tools folder - download it (see tools\README.txt) and rerun' }
            }
            continue
        }

        # smartctl needs a scan then one call per device, so it gets its own path.
        # -j gives JSON. USB bridges need an explicit -d type or SMART silently fails.
        if ($t.args -contains 'SPECIAL' -and $t.key -eq 'smartctl') {
            # EVERY external call here must be time-bounded. A bare `& exe` has no
            # timeout, and one smartctl probe that hangs on an unresponsive device
            # blocks the whole script forever.
            # No local Invoke-Bounded here. A second definition used to live at this spot
            # with positional parameters, which shadowed the global one for the rest of
            # this scope - the -Exe/-TimeoutSec call further down bound nothing and the
            # smartctl version silently came back as None. Use the global helper only.
            # --scan-open already tells us the correct -d type per device, e.g.
            #   /dev/sda -d ata # /dev/sda, ATA device
            # so use it instead of brute-forcing five types per drive.
            $scan = (Invoke-Bounded -Exe $found.FullName -Argv @('--scan-open') -TimeoutSec 30 -Label 'smartctl --scan-open').stdout
            if (-not $scan) { $scan = '' }
            $devs = @()
            foreach ($line in ($scan -split "`n")) {
                if ($line -match '^(/dev/\S+|\\\\\.\\\S+)(\s+-d\s+(\S+))?') {
                    $devs += [pscustomobject]@{ dev = $Matches[1]; dtype = $Matches[3] }
                }
            }
            if ($devs.Count -eq 0) {
                # scan came back empty - probe a few likely names, still bounded
                # NVMe first: on a gaming desktop that is the drive being sold.
                foreach ($n in @('/dev/nvme0','/dev/nvme1','/dev/nvme0n1','/dev/sda','/dev/sdb','/dev/sdc')) {
                    $dt = if ($n -match 'nvme') { 'nvme' } else { $null }
                    $devs += [pscustomobject]@{ dev = $n; dtype = $dt }
                }
            }

            $per = [ordered]@{}
            foreach ($e in $devs) {
                $a = @('-x','-j')
                if ($e.dtype) { $a += @('-d', $e.dtype) }
                $a += $e.dev
                $txt = (Invoke-Bounded -Exe $found.FullName -Argv $a -TimeoutSec 45 -Label "smartctl $($e.dev)").stdout
                # accept only if real SMART content came back, not merely exit 0
                if ($txt -and $txt -match '"(smart_status|nvme_smart_health_information_log|ata_smart_attributes)"') {
                    $per[$e.dev] = [ordered]@{ device_type_used = $(if ($e.dtype) { $e.dtype } else { 'auto' }); json = (Limit-Blob $txt 12000 "smartctl JSON") }
                } else {
                    # one retry with -d sat, which is what most USB bridges need
                    $txt2 = (Invoke-Bounded -Exe $found.FullName -Argv @('-x','-j','-d','sat',$e.dev) -TimeoutSec 45 -Label "smartctl -d sat $($e.dev)").stdout
                    if ($txt2 -and $txt2 -match '"(smart_status|ata_smart_attributes)"') {
                        $per[$e.dev] = [ordered]@{ device_type_used = 'sat'; json = (Limit-Blob $txt2 12000 "smartctl JSON") }
                    } else {
                        $per[$e.dev] = @{ status = 'no_smart_data_returned'; tried = "auto/$($e.dtype), sat" }
                    }
                }
            }
            $R.tool_runs[$t.key] = [ordered]@{
                status     = if (@($per.Values | Where-Object { $_.json }).Count) { 'ran' } else { 'produced_no_output' }
                exe_path   = $found.FullName
                version    = (Try-Get 'smartver' { (Invoke-Bounded -Exe $found.FullName -Argv @('--version') -TimeoutSec 20 -Label 'smartctl --version').stdout })
                scan_raw   = $scan
                devices    = $per
                # Verified 2026-08-26: --scan-open AND -x -j both return full SMART data
                # WITHOUT admin on Windows for SATA/ATA devices, contrary to the usual
                # claim. NVMe passthrough may still need elevation - check per device.
                note       = if ($isAdmin) { 'running elevated' } else { 'NOT elevated - SATA/ATA SMART still works; NVMe passthrough may not' }
            }
            continue
        }

        $outFile = if ($t.out) { Join-Path $OutDir "$stamp-$($t.out)" } else { $null }
        # remove any stale output file first - otherwise a failed run leaves the PREVIOUS
        # run's file behind and it gets read as if it were fresh
        if ($outFile -and (Test-Path $outFile)) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }

        if (($t.args -join ' ') -match '\$BIGFILE' -and -not $bigTarget) {
            $R.tool_runs[$t.key] = @{ status = 'skipped'; reason = $bigWhy }
            continue
        }

        $argv = @()
        foreach ($a in $t.args) {
            if ($a -eq 'CINEBENCH_WRAP') { continue }
            # LONGEST TOKEN FIRST. '$OUT' is a prefix of '$OUTDIR', so replacing $OUT
            # first turns "$OUTDIR\x" into "DIR\x" - a silently wrong path.
            # $OUTNOEXT first: it is the longest token starting with $OUT. CPU-Z's -txt=
            # appends .txt itself, so handing it $OUT would produce name.txt.txt and the
            # collector would then look for a file that does not exist.
            $a = $a.Replace('$OUTNOEXT', $(if ($outFile) { [IO.Path]::Combine([IO.Path]::GetDirectoryName($outFile), [IO.Path]::GetFileNameWithoutExtension($outFile)) } else { '' }))
            $a = $a.Replace('$OUTDIR',  "$OutDir")
            $a = $a.Replace('$GPUIDX1', "$MemtestIndex")   # memtest_vulkan's own 1-based list
            $a = $a.Replace('$BIGFILE', "$bigTarget")
            $a = $a.Replace('$GPUIDX',  "$gpuIdx")
            $a = $a.Replace('$OUT',     "$outFile")
            $argv += $a
        }

        # GPU-Z shows a modal "Would you like to install GPU-Z?" on first run and then hangs
        # forever. Pre-answer it. One registry write turns a guaranteed silent failure into
        # a working tool.
        # FurMark's portable zip SHIPS _scores.csv already populated with the vendor's own
        # test results - an RTX 5070 at 3440x1440. Swept up unfiltered that would report
        # someone else's GPU as the seller's. Delete any pre-existing score file so the
        # only row that can appear is the one this run produced.
        # furmark1 and furmark2 both resolve to a file called furmark.exe, so on a machine
        # that only has FurMark 2 the furmark1 entry found the SAME binary and fed it
        # FurMark 1 flags. FurMark 2 answered 'option(1) /nogui : unused parameter' for
        # every one, benchmarked nothing, and it was still recorded as 'ran' - a false pass
        # in the slot meant to prove GPU rendering works.
        if ($t.key -eq 'furmark1') {
            $fmMajor = 0
            try { $fmMajor = (Get-Item $found.FullName).VersionInfo.FileMajorPart } catch { }
            if ($fmMajor -ge 2 -or $found.DirectoryName -match 'FurMark_win') {
                $R.tool_runs[$t.key] = @{ status = 'skipped'
                    reason = "redundant - the furmark.exe found is FurMark $fmMajor, already run as furmark2. FurMark 1 flags are rejected by FurMark 2." }
                continue
            }
        }
        if ($t.key -eq 'furmark2') {
            foreach ($stale in @('_scores.csv','_furmark_log.txt')) {
                Remove-Item -LiteralPath (Join-Path $found.DirectoryName $stale) -Force -ErrorAction SilentlyContinue
            }
        }
        if ($t.key -eq 'gpuz') {
            try {
                $k = 'HKCU:\Software\techPowerUp\GPU-Z'
                if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                Set-ItemProperty -Path $k -Name 'AskedInstall'  -Value 1 -Type DWord -ErrorAction SilentlyContinue
                Set-ItemProperty -Path $k -Name 'DontAskAgain'  -Value 1 -Type DWord -ErrorAction SilentlyContinue
            } catch { }
        }

        $secs = if ($t.timeout_s) { $t.timeout_s } else { 300 }
        $runStart = Get-Date
        Note "$($t.key): $($found.Name) $($argv -join ' ')  [max ${secs}s]"

        # Start-Process + redirect + timeout. Needed because memtest_vulkan, TM5, FurMark
        # and Novabench run until stopped rather than exiting by themselves.
        $so = Join-Path $env:TEMP "rig-$($t.key)-out.txt"
        $se = Join-Path $env:TEMP "rig-$($t.key)-err.txt"
        $timedOut = $false
        $exit = $null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $windowTitle = $null
        try {
            if ($t.args -contains 'CINEBENCH_WRAP') {
                # Cinebench is a GUI-subsystem exe and will NOT write to a redirected
                # stdout. It must go through cmd's `start /b /wait` to attach to a console,
                # otherwise stdout comes back empty and the run looks like a failure.
                $inner = "/c start /b /wait `"`" `"$($found.FullName)`"" +
                         $(if ($argv.Count) { ' ' + (ConvertTo-ArgString $argv) } else { '' })
                $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList $inner `
                          -WorkingDirectory $found.DirectoryName `
                          -RedirectStandardOutput $so -RedirectStandardError $se `
                          -PassThru -NoNewWindow
            } else {
                $spArgs = @{
                    FilePath               = $found.FullName
                    WorkingDirectory       = $found.DirectoryName
                    RedirectStandardOutput = $so
                    RedirectStandardError  = $se
                    PassThru               = $true
                    NoNewWindow            = $true
                }
                if ($argv.Count -gt 0) { $spArgs.ArgumentList = (ConvertTo-ArgString $argv) }
                $proc = Start-Process @spArgs
            }
            # If it stalls, grab the window title - a window called "License Agreement" while
            # stdout is empty positively identifies a modal dialog rather than a slow test.
            if (-not $proc.WaitForExit([math]::Min($secs, 20) * 1000)) {
                try { $proc.Refresh(); $windowTitle = $proc.MainWindowTitle } catch { }
                if (-not $proc.WaitForExit(($secs - [math]::Min($secs, 20)) * 1000)) {
                    $timedOut = $true
                    try { $proc.Kill() } catch { }
                    Start-Sleep -Milliseconds 500
                }
            }
            try { $exit = $proc.ExitCode } catch { }
        } catch {
            Set-Content -Path $so -Value "LAUNCH ERROR: $($_.Exception.Message)" -Encoding utf8
        }
        $sw.Stop()

        # Cap every blob. y-cruncher prints 500 million digits of Pi, PresentMon emits a
        # per-frame row for 20 seconds and dxdiag writes 190KB of XML - together they took
        # one report to 1.22MB, past the point where it can be pasted into a chat. The
        # diagnostic content is always in the first and last few KB, never the middle.
        $stdout  = Limit-Blob ([string](Get-Content $so -Raw -ErrorAction SilentlyContinue)) 12000 "stdout"
        $stderr  = Limit-Blob ([string](Get-Content $se -Raw -ErrorAction SilentlyContinue)) 8000  "stderr"
        $fileRaw = $null
        if ($outFile -and (Test-Path $outFile)) {
            $fileRaw = Limit-Blob ([string](Get-Content $outFile -Raw -ErrorAction SilentlyContinue)) 12000 "result file"
        }

        # THE important field. A tool that opened a dialog and got killed produces exit
        # code 0-ish, a plausible duration, and no evidence. Requiring the marker is the
        # only way to tell that apart from a test that genuinely worked.
        $haystack = "$stdout`n$stderr`n$fileRaw"
        $markerFound = $null
        if ($t.marker) { $markerFound = [bool]($haystack -like "*$($t.marker)*") }
        $producedOutput = [bool](($stdout -and $stdout.Trim()) -or $fileRaw)

        $status =
            if ($t.marker -and $markerFound -eq $false)      { 'produced_no_output' }
            elseif ($timedOut -and $t.self_exits -eq $true)   { 'FAILED_hung_probably_modal_dialog' }
            elseif ($timedOut)                                { 'killed_on_timeout_as_expected' }
            elseif (-not $producedOutput)                     { 'produced_no_output' }
            else                                              { 'ran' }

        $entry = [ordered]@{
            status                = $status
            exe_path              = $found.FullName
            tool_file_version     = (Try-Get 'ver' { (Get-Item $found.FullName).VersionInfo.FileVersion })
            tool_product_version  = (Try-Get 'pver' { (Get-Item $found.FullName).VersionInfo.ProductVersion })
            args                  = ($argv -join ' ')
            exit_code             = $exit
            seconds               = [math]::Round($sw.Elapsed.TotalSeconds, 1)
            planned_timeout_s     = $secs
            timed_out             = $timedOut
            expected_to_self_exit = $t.self_exits
            expected_marker       = $t.marker
            expected_marker_found = $markerFound
            produced_output       = $producedOutput
            window_title_if_stalled = $windowTitle
            stdout_raw            = $stdout
            stderr_raw            = $stderr
        }
        if ($fileRaw) {
            $entry.result_file     = $outFile
            $entry.result_file_raw = $fileRaw
        }
        Remove-Item $so, $se -Force -ErrorAction SilentlyContinue
        $R.tool_runs[$t.key] = $entry

        # Tools that write next to their own exe rather than to stdout (CPU-Z reports and
        # bench results, memtest_vulkan.log, FurMark logs). Sweep for anything fresh.
        # This is a SEPARATE path from the folder sweep below, so it needs its own Pi
        # exclusion - filtering only the sweep still let a 163KB digit dump through here.
        $fresh = Get-ChildItem $found.DirectoryName -File -ErrorAction SilentlyContinue |
                 Where-Object { $_.LastWriteTime -gt $runStart -and
                                $_.Extension -match '\.(txt|log|csv|xml|json|html)$' -and
                                $_.Name -notmatch '^Pi[ .\-]|Chudnovsky' }
        if ($fresh) {
            $entry.files_written_beside_exe = @($fresh | ForEach-Object {
                [ordered]@{
                    name = $_.Name; bytes = $_.Length
                    content = Limit-Blob ([string](Get-Content $_.FullName -Raw -ErrorAction SilentlyContinue)) 12000 "file written beside the exe"
                }
            })
        }
    }

    Step "Tool loop complete"
    # (no scratch file to clean up - diskspd runs read-only against an existing file,
    #  so nothing is ever written to the seller's drive)

    Step "Sweeping fixed result folders"
    # tools that write results somewhere fixed instead of stdout - sweep those folders
    $R.tool_result_files = [ordered]@{}
    $sweeps = @{
        occt      = "$env:USERPROFILE\Documents\OCCT"
        furmark   = "$env:USERPROFILE\Documents\FurMark"
        furmark2  = (Join-Path $ToolsDir \'furmark2\')
        cinebench = "$env:USERPROFILE\Documents\MAXON"
        diskinfo  = $ToolsDir
    }
    foreach ($k in $sweeps.Keys) {
        if (-not (Test-Path $sweeps[$k])) { continue }
        # -Depth 2, not -Recurse. A full recurse over the tools folder walks every
        # extracted archive and unpacked dependency tree - thousands of files, each
        # then read with -Raw. That was minutes of pure CPU for nothing.
        $recent = Get-ChildItem $sweeps[$k] -File -Depth 2 -Include *.csv,*.txt,*.xml,*.log -ErrorAction SilentlyContinue |
                  Where-Object { $_.LastWriteTime -gt $scriptStart -and
                                 $_.FullName -notmatch '\\_dl\\|\\_tmp\\' -and
                                 # y-cruncher dumps its Pi digits to a validation file. 195KB
                                 # of digits proves nothing the Spot Check line has not said.
                                 $_.Name -notmatch '^Pi[ .\-]|Chudnovsky' } |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 5
        if ($recent) {
            $R.tool_result_files[$k] = @($recent | ForEach-Object {
                [ordered]@{
                    file     = $_.FullName
                    modified = $_.LastWriteTime.ToString('o')
                    # cap it - OCCT monitoring CSVs get large
                    content  = [string](Get-Content $_.FullName -Raw -ErrorAction SilentlyContinue |
                                ForEach-Object { if ($_.Length -gt 200000) { $_.Substring(0,200000) + "`n...TRUNCATED..."     # y-cruncher leaves validation files behind. That is OUR litter on someone else's
    # drive, so clear it rather than leaving it for the seller to find.
    # 'Pi - *' with the space-dash, NOT 'Pi*': y-cruncher ships Binaries\Digits\Pi.txt as
    # the REFERENCE digit file the Spot Check compares against. A broader glob deleted it
    # and the next run reported 'Spot Check: Unavailable - Digit file not found.'
    Get-ChildItem $ToolsDir -Recurse -Depth 4 -File -Filter 'Pi - *.txt' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -gt $scriptStart } |
        Remove-Item -Force -ErrorAction SilentlyContinue
} else { $_ } })
                }
            })
        }
    }
} else {
    $R.tool_runs = @{ status = 'skipped'; reason = '-SkipTools' }
}

# ================================================================ COVERAGE
# The single most dangerous failure mode of a tool like this is a report that looks
# complete but measured nothing. This section states plainly what was and was not
# established, so an absent check can never be mistaken for a passed one.
$cov = [ordered]@{}
$cov.elevated = $isAdmin
$cov.profile  = if ($Quick) { 'QUICK (~5 min)' } else { 'FULL (~15 min)' }
$cov.benchmarks_valid = $R.preflight.benchmarks_valid
if ($R.preflight.blockers) { $cov.preflight_blockers = $R.preflight.blockers }

$ran = @(); $missing = @(); $blocked = @(); $failed = @()
if ($R.tool_runs -and $R.tool_runs.Keys) {
    foreach ($k in @($R.tool_runs.Keys)) {
        $st = "$($R.tool_runs[$k].status)"
        if     ($st -eq 'ran' -or $st -like 'killed_on_timeout_as_expected*') { $ran += $k }
        elseif ($st -eq 'unavailable_by_licence') { $blocked += "$k - $($R.tool_runs[$k].reason)" }
        elseif ($st -eq 'not_present')            { $missing += $k }
        else                                      { $failed  += "$k ($st)" }
    }
}
$cov.tools_ran            = $ran
$cov.tools_not_downloaded = $missing
$cov.tools_unobtainable   = $blocked
$cov.tools_failed         = $failed
$cov.tools_note           = "$($ran.Count) ran, $($missing.Count) not downloaded, $($blocked.Count) impossible to bundle (licence), $($failed.Count) present but did not produce output. Only tools_failed and tools_not_downloaded are fixable."

# per-question verdict on whether we actually have evidence
$smartOk = $false
if ($R.tool_runs.smartctl.devices) {
    $smartOk = @($R.tool_runs.smartctl.devices.Values | Where-Object { $_.json }).Count -gt 0
}
$cov.questions_answered = [ordered]@{
    'drive age / usage odometer' = if ($smartOk) { 'YES - SMART read' } else { 'NO - no SMART data. Drive age is UNKNOWN, not good.' }
    'real VRAM size + integrity' = if ($ran -contains 'memtest_vulkan') { 'YES - memtest_vulkan ran' } else { 'NO - VRAM was never tested. Absence of errors here means nothing.' }
    'GPU compute / real width'   = if ($ran -contains 'vkpeak' -or $ran -contains 'clpeak') { 'YES - measured throughput' } else { 'NO - GPU performance unmeasured.' }
    'CPU cache size (anti-spoof)'= if ($R.measured_cache.points) { 'YES - measured by timing' } else { 'NO' }
    # Do NOT blame elevation when we ARE elevated - that sends the reader off to fix the
    # wrong thing. Elevated with no temperature means the sensor library has no driver
    # support for this CPU: a permanent gap on this machine, not a rerun-with-admin.
    'CPU temperature'            = if ($R.sensors.cpu_temperature_available) { 'YES' }
                                   elseif (-not $isAdmin) { 'NO - not elevated. Rerun as Administrator. A CPU sensor reading 0 means no data, not a cold CPU.' }
                                   else { 'NO - elevated, but the sensor library exposes no CPU temperature for this CPU. Rerunning will not help; read it from the BIOS instead. A sensor reading 0 means no data, not a cold CPU.' }
    'CPU package power'          = if ($R.sensors.cpu_power_available) { 'YES' }
                                   elseif (-not $isAdmin) { 'NO - not elevated. Rerun as Administrator.' }
                                   else { 'NO - elevated, but no CPU power sensor is exposed for this CPU. Rerunning will not help.' }
    'storage speed'              = $(
        $dsRan = @($ran | Where-Object { $_ -like 'diskspd_seq*' })
        $nDisk = @($R.storage).Count
        if ($dsRan.Count -eq 0) { 'NO - no drive was speed-tested. Storage performance is UNKNOWN.' }
        elseif ($nDisk -gt 0 -and $dsRan.Count -lt $nDisk) { "PARTIAL - $($dsRan.Count) of $nDisk physical drives tested ($($dsRan -join ', ')). The untested drive(s) are UNVERIFIED." }
        else { "YES - $($dsRan.Count) target(s) tested: $($dsRan -join ', '). A __volX target is a VOLUME: two volumes on one physical disk still means only that one disk was measured." }
    )
    'GPU render performance'     = if ($ran -contains 'gravitymark_d3d12' -or $ran -contains 'furmark2' -or $ran -contains 'furmark1') { 'YES' } else { 'NO - GravityMark/FurMark not present. No gaming-style FPS number.' }
    'PSU behaviour under load'   = 'NO - not measurable in software. Photograph the PSU label.'
    'physical condition'         = 'NO - software cannot see dust, bulging capacitors, or burnt connectors. Look inside.'
}
$cov.reminder = 'Anything marked NO is UNKNOWN, not healthy. Do not treat a missing check as a passed one.'
$R.coverage = $cov

Step "Serializing JSON"
# ================================================================ WRITE
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$path = Join-Path $OutDir "rigreport-$stamp.json"
# Write to a temp name and rename. A run that gets killed mid-way must NOT leave a
# 0-byte rigreport-*.json behind - an empty file that looks like a report is worse
# than no file, because it reads as "collected, found nothing".
$tmp = "$path.partial"
$json = $null
# Serialize SECTION BY SECTION as the primary path, not as a fallback. One whole-object
# ConvertTo-Json can spin for many minutes on a single pathological value and gives no
# clue which one; per-section is bounded, names the offender, and never loses the rest.
$parts = @()
$secTimes = [ordered]@{}
foreach ($k in @($R.Keys)) {
    # Announce BEFORE serializing, not after. If a section hangs, printing afterwards
    # tells you nothing - the log just stops. Printing first names the culprit.
    Write-Host "    serializing: $k" -ForegroundColor DarkGray
    $sw2 = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ($k -eq 'tool_runs' -and $R[$k] -is [System.Collections.Specialized.OrderedDictionary]) {
            # tool_runs is the one section big enough that a single bad value inside it
            # can stall the whole serialization. Do it per tool: bounded, and the log
            # names the offending tool instead of just stopping.
            $tparts = @()
            foreach ($tk in @($R[$k].Keys)) {
                Write-Host "      tool: $tk" -ForegroundColor DarkGray
                try {
                    $tparts += ('"' + $tk + '":' + ($R[$k][$tk] | ConvertTo-Json -Depth 6 -Compress -ErrorAction Stop))
                } catch {
                    Write-Host "      tool '$tk' failed: $($_.Exception.Message)" -ForegroundColor Yellow
                    $tparts += ('"' + $tk + '":{"serialization_error":' + (("$($_.Exception.Message)") | ConvertTo-Json -Compress) + '}')
                }
            }
            $parts += ('"' + $k + '":{' + ($tparts -join ',') + '}')
        } else {
            $piece = $R[$k] | ConvertTo-Json -Depth 10 -Compress -ErrorAction Stop
            $parts += ('"' + $k + '":' + $piece)
        }
    } catch {
        Write-Host "  section '$k' failed to serialize: $($_.Exception.Message)" -ForegroundColor Yellow
        $parts += ('"' + $k + '":{"serialization_error":' + (("$($_.Exception.Message)") | ConvertTo-Json -Compress) + '}')
    }
    $sw2.Stop()
    $secTimes[$k] = [math]::Round($sw2.Elapsed.TotalSeconds, 2)
    if ($sw2.Elapsed.TotalSeconds -gt 3) { Note "slow section: $k took $([math]::Round($sw2.Elapsed.TotalSeconds,1))s" }
}
$parts += ('"_serialization_seconds":' + ($secTimes | ConvertTo-Json -Compress))
$json = '{' + ($parts -join ',') + '}'

if (-not $json) { $json = '{"fatal":"serialization produced nothing"}' }
Set-Content -LiteralPath $tmp -Value $json -Encoding utf8
if ((Get-Item $tmp).Length -gt 1KB) {
    Move-Item $tmp $path -Force
} else {
    Write-Host "Serialization produced a suspiciously small file - left as $tmp" -ForegroundColor Red
    $path = $tmp
}
# clean up empty reports from previously killed runs, and the bounded-exec scratch dir
Get-ChildItem (Join-Path $OutDir 'rigreport-*.json') -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -eq 0 } | Remove-Item -Force -ErrorAction SilentlyContinue
foreach ($scratch in @((Join-Path $OutDir '_tmp'), (Join-Path $OutDir '_run'))) {
    if (Test-Path $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`n================================================" -ForegroundColor Green
Write-Host " Report: $path" -ForegroundColor Green
Write-Host " Size:   $([math]::Round((Get-Item $path).Length/1KB,0)) KB" -ForegroundColor Green
Write-Host "================================================`n" -ForegroundColor Green

# obvious red flags that need no reference data at all
Write-Host "Quick sanity check (full read needs Claude):" -ForegroundColor Yellow
foreach ($d in $R.storage) {
    if ($d.smart -and $d.smart.power_on_hours) {
        $poh = $d.smart.power_on_hours
        Write-Host "  $($d.friendly_name): $poh power-on hours" -NoNewline
        if ($R.age.windows_age_days -and $poh -gt ($R.age.windows_age_days * 24 * 1.5)) {
            Write-Host "  <-- MORE THAN WINDOWS AGE ($($R.age.windows_age_days) days). Age claim is suspect." -ForegroundColor Red
        } else { Write-Host "" }
    }
}
if ($R.errors.whea_fatal_18.count -gt 0 -or $R.errors.whea_uncorrectable_1.count -gt 0) {
    Write-Host "  WHEA FATAL/UNCORRECTABLE errors - hardware fault." -ForegroundColor Red
}
if ($R.errors.whea_corrected_mce_19.count -gt 0) {
    Write-Host "  $($R.errors.whea_corrected_mce_19.count) corrected CPU machine-check errors (last $($R.errors.whea_corrected_mce_19.last))." -ForegroundColor Yellow
}
if ($R.errors.whea_corrected_pcie_17.count -gt 0) {
    Write-Host "  $($R.errors.whea_corrected_pcie_17.count) corrected PCIe errors (last $($R.errors.whea_corrected_pcie_17.last)) - riser/slot/cable." -ForegroundColor Yellow
}
if ($R.errors.bugcheck_1001.count -gt 0) { Write-Host "  $($R.errors.bugcheck_1001.count) BSODs logged." -ForegroundColor Red }
if ($R.errors.display_tdr_4101.count -gt 0) { Write-Host "  $($R.errors.display_tdr_4101.count) GPU driver crashes (TDR)." -ForegroundColor Yellow }
if ($R.software_traces.installed_by_category.miners.Count -gt 0) {
    Write-Host "  MINING SOFTWARE: $(($R.software_traces.installed_by_category.miners.name) -join ', ')" -ForegroundColor Red
}
if ($R.software_traces.installed_by_category.tuning_tools.Count -gt 0) {
    Write-Host "  OC/tuning tools: $(($R.software_traces.installed_by_category.tuning_tools.name) -join ', ')" -ForegroundColor Yellow
}
if ($R.age.windows_age_days -lt 30) {
    Write-Host "  Windows installed $($R.age.windows_age_days) days ago - history may be erased." -ForegroundColor Yellow
}
Write-Host "`nPaste the JSON to Claude for the full verdict.`n"
