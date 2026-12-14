<#
.SYNOPSIS
    Läuft auf jedem AVD Session Host (Teil des Golden Images).
    Sammelt lokale Kennzahlen und legt sie als <HOSTNAME>.json auf einer zentralen Freigabe ab.

.DESCRIPTION
    - Läuft nur auf Hosts, deren Name zu -NamePattern passt (Standard: AVD-SH-<Zahl>).
    - Wird per Scheduled Task (SYSTEM) jede Minute gestartet (siehe Install-AVDCollectorTask.ps1).
    - Schreibt atomar (erst .tmp, dann Rename), damit die Probe nie halbe Dateien liest.
    - Räumt alte JSON-Dateien verschwundener Hosts auf (älter als -CleanupAfterHours).
    - Sprachunabhängig (keine lokalisierten Performance-Counter-Pfade).
#>
[CmdletBinding()]
param(
    [string]$SharePath        = '\\FILESERVER\PRTG-AVD$',   # <-- anpassen
    [string]$NamePattern      = '^AVD-SH-\d+$',
    [int]   $CleanupAfterHours = 24,
    # HTTP-Push (fuer Entra-joined Hosts ohne SMB-Zugriff): wenn gesetzt, wird gepusht statt auf die Share geschrieben
    [string]$PushUrl           = '',
    [string]$TokenFile         = (Join-Path $env:ProgramData 'AVD-PRTG\collector.key'),
    [int]   $TimeoutSec        = 20
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$hostName = $env:COMPUTERNAME
if ($hostName -notmatch $NamePattern) { exit 0 }   # Sicherheitsnetz: nur AVD-SH-*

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
    # --- CPU: Mittelwert aus 3 Messungen im 1s-Abstand -------------------------------------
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

    # --- Disks (nur lokale Festplatten) ----------------------------------------------------
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Where-Object { $_.Size -gt 0 } | ForEach-Object {
        [ordered]@{
            drive       = $_.DeviceID
            sizeGB      = [math]::Round($_.Size      / 1GB, 1)
            freeGB      = [math]::Round($_.FreeSpace / 1GB, 1)
            freePercent = [math]::Round(100 * $_.FreeSpace / $_.Size, 1)
        }
    })

    # --- Sessions (sprachunabhängig über WMI-Perf-Klasse) ----------------------------------
    $sessions = [ordered]@{ active = $null; disconnected = $null; total = $null }
    try {
        $ts = Get-CimInstance Win32_PerfFormattedData_LocalSessionManager_TerminalServices
        $sessions.active       = [int]$ts.ActiveSessions
        $sessions.disconnected = [int]$ts.InactiveSessions
        $sessions.total        = [int]$ts.TotalSessions
    } catch { Write-Log "Sessions nicht lesbar: $($_.Exception.Message)" }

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
        # --- HTTP-Push an den Empfaenger (Receive-AVDMetrics.ps1) ------------------------------
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $token = (Get-Content -LiteralPath $TokenFile -Raw).Trim()
        $body  = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
        Invoke-RestMethod -Uri $PushUrl -Method Post -Body $body -ContentType 'application/json; charset=utf-8' `
            -Headers @{ 'X-AVD-Token' = $token } -TimeoutSec $TimeoutSec | Out-Null
        exit 0
    }

    # --- Atomar auf die Freigabe schreiben -------------------------------------------------
    $final = Join-Path $SharePath "$hostName.json"
    $tmp   = Join-Path $SharePath "$hostName.json.tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    # Atomarer Austausch (Move-Item -Force loescht unter PS 5.1 erst das Ziel)
    if (Test-Path -LiteralPath $final) { [IO.File]::Replace($tmp, $final, $null) } else { [IO.File]::Move($tmp, $final) }

    # --- Aufräumen: Dateien alter/umbenannter Hosts ----------------------------------------
    Get-ChildItem -Path $SharePath -File -ErrorAction SilentlyContinue |
        Where-Object { ($_.Name -replace '\.json(\.tmp)?$', '') -match $NamePattern -and $_.Name -match '\.json(\.tmp)?$' -and
                       $_.LastWriteTimeUtc -lt (Get-Date).ToUniversalTime().AddHours(-$CleanupAfterHours) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
catch {
    Write-Log "FEHLER: $($_.Exception.Message)"
    exit 1
}
