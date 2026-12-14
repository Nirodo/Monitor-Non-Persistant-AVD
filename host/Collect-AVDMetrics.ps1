<#
.SYNOPSIS
    Runs on every AVD session host (part of the golden image).
    Collects local metrics and either writes them as <HOSTNAME>.json to a central share (SMB variant)
    or pushes them via HTTPS to the receiver (HTTP-push variant, e.g. for Entra-joined hosts).

.DESCRIPTION
    - Only runs on hosts whose name matches -NamePattern (default: AVD-SH-<number>).
    - Started every minute by a scheduled task (SYSTEM), see Install-AVDCollectorTask.ps1.
    - Writes atomically (.tmp first, then replace) so the probe never reads half-written files.
    - Cleans up old JSON files of vanished hosts (older than -CleanupAfterHours), SMB variant only.
    - Language independent (no localized performance counter paths), works on non-English Windows.
#>
[CmdletBinding()]
param(
    [string]$SharePath         = '\\FILESERVER\PRTG-AVD$',   # <-- adjust (SMB variant)
    [string]$NamePattern       = '^AVD-SH-\d+$',
    [int]   $CleanupAfterHours = 24,
    # HTTP push (for Entra-joined hosts without SMB access): if set, push instead of writing to the share
    [string]$PushUrl           = '',
    [string]$TokenFile         = (Join-Path $env:ProgramData 'AVD-PRTG\collector.key'),
    [int]   $TimeoutSec        = 20,
    [int]   $MaxJitterSec      = 20   # random delay so that not all hosts send in the same second
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$hostName = $env:COMPUTERNAME
if ($hostName -notmatch $NamePattern) { exit 0 }   # safety net: only AVD-SH-* hosts

$logDir  = Join-Path $env:ProgramData 'AVD-PRTG'
$logFile = Join-Path $logDir 'collector.log'
function Write-Log([string]$msg) {
    try {
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 1MB) { Remove-Item $logFile -Force }
        Add-Content -Path $logFile -Value ("{0:u} {1}" -f (Get-Date).ToUniversalTime(), $msg)
    } catch { }
}

try {
    # before measuring, so the timestamp stays fresh
    if ($MaxJitterSec -gt 0) { Start-Sleep -Milliseconds (Get-Random -Maximum ($MaxJitterSec * 1000)) }

    # --- CPU: average of 3 samples, 1 s apart ----------------------------------------------
    $cpu = $null
    try {
        $pc = New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total')
        [void]$pc.NextValue()
        $vals = 1..3 | ForEach-Object { Start-Sleep -Seconds 1; $pc.NextValue() }
        $cpu = ($vals | Measure-Object -Average).Average
        $pc.Dispose()
    } catch {
        $cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
    }

    # --- RAM -------------------------------------------------------------------------------
    $os       = Get-CimInstance Win32_OperatingSystem
    $memTotal = [math]::Round($os.TotalVisibleMemorySize / 1024, 0)          # MB
    $memFree  = [math]::Round($os.FreePhysicalMemory     / 1024, 0)
    $memUsed  = $memTotal - $memFree
    $uptimeH  = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1)

    # --- Disks (local fixed disks only) ----------------------------------------------------
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Where-Object { $_.Size -gt 0 } | ForEach-Object {
        [ordered]@{
            drive       = $_.DeviceID
            sizeGB      = [math]::Round($_.Size      / 1GB, 1)
            freeGB      = [math]::Round($_.FreeSpace / 1GB, 1)
            freePercent = [math]::Round(100 * $_.FreeSpace / $_.Size, 1)
        }
    })

    # --- Sessions (language independent, via WMI performance class) ------------------------
    $sessions = [ordered]@{ active = $null; disconnected = $null; total = $null }
    try {
        $ts = Get-CimInstance Win32_PerfFormattedData_LocalSessionManager_TerminalServices
        $sessions.active       = [int]$ts.ActiveSessions
        # The counters include session 0 (services), which is never a user and always disconnected
        $sessions.disconnected = [math]::Max(0, [int]$ts.InactiveSessions - 1)
        $sessions.total        = [math]::Max(0, [int]$ts.TotalSessions - 1)
    } catch { Write-Log "Sessions not readable: $($_.Exception.Message)" }

    $payload = [ordered]@{
        schema         = 1
        host           = $hostName
        timestampUtc   = (Get-Date).ToUniversalTime().ToString('o')
        cpuPercent     = [math]::Round([double]$cpu, 1)
        memTotalMB     = $memTotal
        memUsedMB      = $memUsed
        memUsedPercent = [math]::Round(100 * $memUsed / $memTotal, 1)
        uptimeHours    = $uptimeH
        disks          = $disks
        sessions       = $sessions
    }
    $json = $payload | ConvertTo-Json -Depth 5

    if ($PushUrl) {
        # --- HTTP push to the receiver (Receive-AVDMetrics.ps1) ----------------------------
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $token = (Get-Content -LiteralPath $TokenFile -Raw).Trim()
        $body  = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
        Invoke-RestMethod -Uri $PushUrl -Method Post -Body $body -ContentType 'application/json; charset=utf-8' `
            -Headers @{ 'X-AVD-Token' = $token } -TimeoutSec $TimeoutSec | Out-Null
        exit 0
    }

    # --- Write atomically to the share -----------------------------------------------------
    $final = Join-Path $SharePath "$hostName.json"
    $tmp   = Join-Path $SharePath "$hostName.json.tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    # Atomic replace (Move-Item -Force deletes the target first on PS 5.1)
    # [NullString]::Value: a plain $null becomes "" and Replace throws. Retry: the probe may hold the file briefly.
    for ($try = 1; ; $try++) {
        try {
            if (Test-Path -LiteralPath $final) { [IO.File]::Replace($tmp, $final, [NullString]::Value) } else { [IO.File]::Move($tmp, $final) }
            break
        } catch { if ($try -ge 5) { throw }; Start-Sleep -Milliseconds 100 }
    }

    # --- Clean up: files of old/renamed hosts ----------------------------------------------
    Get-ChildItem -LiteralPath $SharePath -File -ErrorAction SilentlyContinue |
        Where-Object { ($_.Name -replace '\.json(\.tmp)?$', '') -match $NamePattern -and $_.Name -match '\.json(\.tmp)?$' -and
                       $_.LastWriteTimeUtc -lt (Get-Date).ToUniversalTime().AddHours(-$CleanupAfterHours) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}
