# Downloads every bundleable benchmark into tools\. Each item is independent: one failure
# must not stop the rest. Nothing is installed - installers are unpacked with 7z instead.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = 'Continue'
$T   = Join-Path $PSScriptRoot 'tools'
$DL  = Join-Path $T '_dl'
$SVZ = Join-Path $T '7z.exe'
New-Item -ItemType Directory -Force -Path $DL | Out-Null

function Say($m) { Write-Host $m }

function Get-File($url, $out, $label) {
    try {
        if (Test-Path $out) { Say "  [skip] $label already downloaded"; return $true }
        $wc = New-Object Net.WebClient
        $wc.Headers.Add('User-Agent','Mozilla/5.0')
        $wc.DownloadFile($url, $out)
        $mb = [math]::Round((Get-Item $out).Length/1MB,1)
        Say "  [ok]   $label  ${mb}MB"
        return $true
    } catch { Say "  [FAIL] $label : $($_.Exception.Message)"; return $false }
}

function Expand-With7z($archive, $dest, $label) {
    try {
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        $p = Start-Process -FilePath $SVZ -ArgumentList "x `"$archive`" -o`"$dest`" -y -bso0 -bsp0" `
                           -NoNewWindow -PassThru -Wait
        $n = @(Get-ChildItem $dest -Recurse -File -ErrorAction SilentlyContinue).Count
        Say "  [x7z]  $label -> $n files (exit $($p.ExitCode))"
        return ($n -gt 0)
    } catch { Say "  [FAIL] extract $label : $($_.Exception.Message)"; return $false }
}

# ------------------------------------------------------------------ zstd
Say 'zstd'
$f = Join-Path $DL 'zstd.zip'
if (Get-File 'https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-v1.5.7-win64.zip' $f 'zstd') {
    Expand-With7z $f (Join-Path $T 'zstd') 'zstd' | Out-Null
}

# ------------------------------------------------------------------ PresentMon
Say 'PresentMon'
try {
    $j = (Invoke-WebRequest 'https://api.github.com/repos/GameTechDev/PresentMon/releases/latest' -UseBasicParsing -TimeoutSec 30).Content | ConvertFrom-Json
    $a = $j.assets | Where-Object { $_.name -match '^PresentMon-.*-x64\.exe$' } | Select-Object -First 1
    if ($a) {
        New-Item -ItemType Directory -Force -Path (Join-Path $T 'presentmon') | Out-Null
        Get-File $a.browser_download_url (Join-Path $T 'presentmon\PresentMon.exe') 'PresentMon' | Out-Null
    } else { Say '  [FAIL] no x64 exe asset' }
} catch { Say "  [FAIL] PresentMon: $($_.Exception.Message)" }

# ------------------------------------------------------------------ y-cruncher
Say 'y-cruncher'
try {
    $pg = Invoke-WebRequest 'http://www.numberworld.org/y-cruncher/' -UseBasicParsing -TimeoutSec 30
    $u  = ($pg.Links | Where-Object { $_.href -match '\.zip$' } | Select-Object -First 1).href
    if ($u) {
        $f = Join-Path $DL 'ycruncher.zip'
        if (Get-File $u $f 'y-cruncher') { Expand-With7z $f (Join-Path $T 'ycruncher') 'y-cruncher' | Out-Null }
    } else { Say '  [FAIL] no zip link found' }
} catch { Say "  [FAIL] y-cruncher: $($_.Exception.Message)" }

# ------------------------------------------------------------------ FurMark 2 (installer, unpacked not installed)
Say 'FurMark 2'
$f = Join-Path $DL 'furmark2.zip'
if (Get-File 'https://geeks3d.com/dl/get/830' $f 'FurMark 2.10.2 portable') {
    Expand-With7z $f (Join-Path $T 'furmark2') 'FurMark 2' | Out-Null
}

# ------------------------------------------------------------------ CPU-Z
Say 'CPU-Z'
try {
    $pg = Invoke-WebRequest 'https://www.cpuid.com/softwares/cpu-z.html' -UseBasicParsing -TimeoutSec 30
    $u  = ([regex]::Matches($pg.Content,'(?i)https?://download\.cpuid\.com/[^"''<>\s]*cpu-z[^"''<>\s]*\.zip') |
           ForEach-Object { $_.Value } | Select-Object -First 1)
    if (-not $u) { $u = 'https://download.cpuid.com/cpu-z/cpu-z_2.17-en.zip' ; Say '  (page scrape failed, trying known pattern)' }
    $f = Join-Path $DL 'cpuz.zip'
    if (Get-File $u $f 'CPU-Z') { Expand-With7z $f (Join-Path $T 'cpuz') 'CPU-Z' | Out-Null }
} catch { Say "  [FAIL] CPU-Z: $($_.Exception.Message)" }

# ------------------------------------------------------------------ GPU-Z
Say 'GPU-Z'
foreach ($u in @('https://us1-dl.techpowerup.com/files/GPU-Z.2.65.0.exe',
                 'https://www.techpowerup.com/download/techpowerup-gpu-z/')) {
    $f = Join-Path $DL 'gpuz.exe'
    if (Get-File $u $f 'GPU-Z') {
        if ((Get-Item $f).Length -gt 1MB) {
            New-Item -ItemType Directory -Force -Path (Join-Path $T 'gpuz') | Out-Null
            Copy-Item $f (Join-Path $T 'gpuz\GPU-Z.exe') -Force
            Say '  [ok]   GPU-Z placed'
            break
        } else { Say '  (too small - probably an HTML page, trying next)'; Remove-Item $f -Force -ErrorAction SilentlyContinue }
    }
}

# ------------------------------------------------------------------ CrystalDiskInfo
Say 'CrystalDiskInfo'
$f = Join-Path $DL 'cdi.zip'
if (Get-File 'https://sourceforge.net/projects/crystaldiskinfo/files/latest/download' $f 'CrystalDiskInfo') {
    Expand-With7z $f (Join-Path $T 'crystaldiskinfo') 'CrystalDiskInfo' | Out-Null
}

# ------------------------------------------------------------------ 7za (7-Zip extra: standalone console)
Say '7za (7-Zip extra)'
$f = Join-Path $DL '7z-extra.7z'
if (Get-File 'https://www.7-zip.org/a/7z2501-extra.7z' $f '7z extra') {
    Expand-With7z $f (Join-Path $T '7zextra') '7z extra' | Out-Null
}

Say ''
Say '================ RESULT ================'
Get-ChildItem $T -Recurse -File -Include *.exe -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch '\\_dl\\' } |
    ForEach-Object { "  $($_.FullName.Substring($T.Length+1))  $([math]::Round($_.Length/1MB,2))MB" } |
    Sort-Object

# ------------------------------------------------------------------ fix-ups
# CPU-Z ships cpuz_x64.exe; the collector looks for cpuz.exe.
if (Test-Path "$T\cpuz\cpuz_x64.exe") { Copy-Item "$T\cpuz\cpuz_x64.exe" "$T\cpuz\cpuz.exe" -Force }
# FurMark's zip SHIPS _scores.csv filled in with Geeks3D's own RTX 5070 results.
# Delete it: left in place it can be read back as if it were this machine's score.
Get-ChildItem $T -Recurse -File -Include '_scores*.csv','_furmark_log.txt' -EA SilentlyContinue | Remove-Item -Force -EA SilentlyContinue
Say ''
Say 'Done. Run RUN-ME.bat next.'
