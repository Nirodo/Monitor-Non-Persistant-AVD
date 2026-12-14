<#
.SYNOPSIS
    HTTP-push variant: receiver for Entra-joined session hosts (runs on the PROBE or a server in the same network).
    Accepts JSON via HTTPS POST, validates token + content and writes <HOSTNAME>.json to a local folder
    (the same folder that Get-AVDPoolMetrics.ps1 reads via -SharePath).

.DESCRIPTION
    - Authentication: pre-shared token in the X-AVD-Token header (constant-time comparison). TLS is required (https:// prefix).
    - The host name comes from the JSON but is strictly checked against -NamePattern and a character whitelist
      (no path traversal). Only known fields are kept (whitelist), everything else is discarded.
    - The timestamp is set by the RECEIVER (the clock of the hosts does not matter).
    - Writes a heartbeat (_receiver.json) about every 30 s; the probe shows its age, so an outage of the receiver is visible.
    - Removes files of old/renamed hosts (-CleanupAfterHours).
#>
[CmdletBinding()]
param(
    [string]$Prefix            = 'https://+:8443/avd/',
    [string]$InboxPath         = (Join-Path $env:ProgramData 'AVD-PRTG\inbox'),
    [string]$TokenFile         = (Join-Path $env:ProgramData 'AVD-PRTG\receiver.key'),
    [string]$NamePattern       = '^AVD-SH-\d+$',
    [int]   $MaxBodyBytes      = 65536,
    [int]   $CleanupAfterHours = 24,
    [int]   $MaxHosts          = 500      # a token holder cannot flood the inbox with invented host names
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

# Own subfolder: the receiver account may write there, but not into the script folder
$logFile = Join-Path (Split-Path -Parent $InboxPath) 'logs\receiver.log'
function Write-Log([string]$msg) {
    try {
        $dir = Split-Path -Parent $logFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 1MB) { Remove-Item -LiteralPath $logFile -Force }
        Add-Content -LiteralPath $logFile -Value ('{0:u} {1}' -f (Get-Date).ToUniversalTime(), $msg)
    } catch { }
}
# Logs every unhandled error, e.g. a failed start (port in use, missing URL reservation or token)
trap { Write-Log "FATAL: $($_.Exception.Message)"; break }

if ($Prefix -notmatch '^https://|^http://(localhost|127\.0\.0\.1)[:/]') { throw 'Prefix must be https:// (http only on localhost for tests).' }
if (-not (Test-Path -LiteralPath $InboxPath)) { New-Item -ItemType Directory -Path $InboxPath -Force | Out-Null }
$token = (Get-Content -LiteralPath $TokenFile -Raw).Trim()
if ($token.Length -lt 16) { throw 'Token too short (at least 16 characters).' }
$sha = [Security.Cryptography.SHA256]::Create()
$tokenHash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($token))

function Test-Token([string]$provided) {
    # Hash both values, then compare in constant time
    $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$provided))
    $diff = 0
    for ($i = 0; $i -lt $tokenHash.Length; $i++) { $diff = $diff -bor ($h[$i] -bxor $tokenHash[$i]) }
    return ($diff -eq 0)
}
# Outside 0..$max (including NaN and Infinity) = no value
function ConvertTo-NumOrNull($v, [double]$max = 1e9) { try { if ($null -eq $v -or "$v" -eq '') { return $null }; $n = [double]$v; if ($n -ge 0 -and $n -le $max) { $n } else { $null } } catch { $null } }
function Send-Status($res, [int]$code, [string]$msg = '') {
    $res.StatusCode = $code
    if ($msg) {
        $b = [Text.Encoding]::UTF8.GetBytes($msg)
        $res.ContentType = 'text/plain; charset=utf-8'
        $res.ContentLength64 = $b.Length
        $res.OutputStream.Write($b, 0, $b.Length)
    }
}

# Derive the expected path from the prefix (https://+:8443/avd/ -> /avd/metrics)
$basePath = ([Uri]($Prefix -replace '\+|\*', 'localhost')).AbsolutePath
$expectedPath = $basePath.TrimEnd('/') + '/metrics'

$script:accepted = 0
$script:rejected = 0
$script:lastClean = [datetime]::MinValue
$script:lastBeat  = [datetime]::MinValue
$script:lastLog   = @{}                                                   # status code -> time of the last log line
$script:recent    = New-Object System.Collections.Generic.Queue[datetime] # rejections of the last 5 minutes

function Add-Rejected([int]$code, [string]$msg) {
    $script:rejected++
    if ($script:recent.Count -lt 1000) { $script:recent.Enqueue((Get-Date)) }
    # at most one line per status and minute: a flood must not slow down or rotate away the log
    if ($msg -and (-not $script:lastLog.ContainsKey($code) -or ((Get-Date) - $script:lastLog[$code]).TotalSeconds -ge 60)) { $script:lastLog[$code] = Get-Date; Write-Log $msg }
}
function Write-Heartbeat {
    if (((Get-Date) - $script:lastBeat).TotalSeconds -lt 25) { return }
    $script:lastBeat = Get-Date
    try {
        while ($script:recent.Count -and $script:recent.Peek() -lt (Get-Date).AddMinutes(-5)) { [void]$script:recent.Dequeue() }
        $hb = [ordered]@{ timestampUtc = (Get-Date).ToUniversalTime().ToString('o'); accepted = $script:accepted; rejected = $script:rejected; recentRejected = $script:recent.Count }
        [IO.File]::WriteAllText((Join-Path $InboxPath '_receiver.json'), ($hb | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    } catch { Write-Log "Heartbeat: $($_.Exception.Message)" }
}
function Invoke-Cleanup {
    if (((Get-Date) - $script:lastClean).TotalMinutes -lt 10) { return }
    $script:lastClean = Get-Date
    try {
        $limit = (Get-Date).ToUniversalTime().AddHours(-$CleanupAfterHours)
        Get-ChildItem -LiteralPath $InboxPath -File -ErrorAction SilentlyContinue |
            Where-Object { ($_.Name -replace '\.json(\.tmp)?$', '') -match $NamePattern -and $_.LastWriteTimeUtc -lt $limit } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Save-Metrics($raw) {
    # returns $null on success, otherwise an error text
    try { $d = $raw | ConvertFrom-Json } catch { return 'invalid JSON' }
    $hostName = ([string]$d.host).Trim().ToUpperInvariant()
    if ($hostName -notmatch '^[A-Z0-9-]{1,63}$' -or $hostName -notmatch $NamePattern) { return 'host name not allowed' }

    $disks = @()
    foreach ($dk in @($d.disks | Select-Object -First 16)) {
        if ($dk -and ([string]$dk.drive) -match '^[A-Za-z]:$') {
            $disks += [ordered]@{ drive = ([string]$dk.drive).ToUpperInvariant(); sizeGB = (ConvertTo-NumOrNull $dk.sizeGB); freeGB = (ConvertTo-NumOrNull $dk.freeGB); freePercent = (ConvertTo-NumOrNull $dk.freePercent 100) }
        }
    }
    $clean = [ordered]@{
        schema         = 1
        host           = $hostName
        timestampUtc   = (Get-Date).ToUniversalTime().ToString('o')     # time of receipt, not the host's clock
        cpuPercent     = (ConvertTo-NumOrNull $d.cpuPercent 100)
        memTotalMB     = (ConvertTo-NumOrNull $d.memTotalMB)
        memUsedMB      = (ConvertTo-NumOrNull $d.memUsedMB)
        memUsedPercent = (ConvertTo-NumOrNull $d.memUsedPercent 100)
        uptimeHours    = (ConvertTo-NumOrNull $d.uptimeHours 1e6)
        disks          = $disks
        sessions       = [ordered]@{ active = (ConvertTo-NumOrNull $d.sessions.active 10000); disconnected = (ConvertTo-NumOrNull $d.sessions.disconnected 10000); total = (ConvertTo-NumOrNull $d.sessions.total 10000) }
    }
    $json  = $clean | ConvertTo-Json -Depth 5
    $final = Join-Path $InboxPath "$hostName.json"
    $tmp   = Join-Path $InboxPath "$hostName.json.tmp"
    if (-not (Test-Path -LiteralPath $final)) {
        # only recently active hosts count: files of rebuilt hosts stay for hours and must not lock out new ones
        $since  = (Get-Date).ToUniversalTime().AddMinutes(-10)
        $active = @(Get-ChildItem -LiteralPath $InboxPath -Filter '*.json' -File | Where-Object { $_.Name -ne '_receiver.json' -and $_.LastWriteTimeUtc -gt $since })
        if ($active.Count -ge $MaxHosts) { return 'too many hosts' }
    }
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    # [NullString]::Value: a plain $null becomes "" and Replace throws. Retry: the probe may hold the file briefly.
    for ($try = 1; ; $try++) {
        try {
            if (Test-Path -LiteralPath $final) { [IO.File]::Replace($tmp, $final, [NullString]::Value) } else { [IO.File]::Move($tmp, $final) }
            break
        } catch { if ($try -ge 5) { throw }; Start-Sleep -Milliseconds 100 }
    }
    return $null
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Prefix)
$listener.Start()
Write-Log "Receiver started: $Prefix -> $InboxPath"
Write-Heartbeat

try {
    while ($listener.IsListening) {
        $ar = $listener.BeginGetContext($null, $null)
        while (-not $ar.AsyncWaitHandle.WaitOne(30000)) { Write-Heartbeat; Invoke-Cleanup }
        $res = $null; $ip = $null
        try {
            $ctx = $listener.EndGetContext($ar)
            $req = $ctx.Request; $res = $ctx.Response
            $ip  = $req.RemoteEndPoint.Address
            # 404/405 are port scans, not rejected host data: not counted
            if ($req.Url.AbsolutePath -ine $expectedPath)        { Send-Status $res 404 'not found'; continue }
            if ($req.HttpMethod -ne 'POST')                      { Send-Status $res 405 'method not allowed'; continue }
            if (-not (Test-Token $req.Headers['X-AVD-Token']))   { Send-Status $res 401 'unauthorized'; Add-Rejected 401 "401 from $ip"; continue }
            if ($req.ContentLength64 -gt $MaxBodyBytes)          { Send-Status $res 413 'too large'; Add-Rejected 413 "413 from $ip"; continue }

            # Read the body with a hard limit (also for chunked requests)
            $ms = New-Object IO.MemoryStream
            $buf = New-Object byte[] 4096
            $tooBig = $false
            while (($r = $req.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
                $ms.Write($buf, 0, $r)
                if ($ms.Length -gt $MaxBodyBytes) { $tooBig = $true; break }
            }
            if ($tooBig) { Send-Status $res 413 'too large'; Add-Rejected 413 "413 from $ip"; continue }

            $err = Save-Metrics ([Text.Encoding]::UTF8.GetString($ms.ToArray()))
            if ($err) { Send-Status $res 400 $err; Add-Rejected 400 "400 from ${ip}: $err" }
            else      { Send-Status $res 204; $script:accepted++ }
        }
        catch { Write-Log "ERROR ($ip): $($_.Exception.Message)"; try { Send-Status $res 500 'error' } catch { } }
        finally { try { $res.Close() } catch { }; Write-Heartbeat; Invoke-Cleanup }
    }
}
finally {
    $listener.Stop(); $listener.Close()
    Write-Log 'Receiver stopped'
}
