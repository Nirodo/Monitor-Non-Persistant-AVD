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
    [int]   $CleanupAfterHours = 24
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$logFile = Join-Path (Split-Path -Parent $InboxPath) 'receiver.log'
function Write-Log([string]$msg) {
    try {
        if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 1MB) { Remove-Item -LiteralPath $logFile -Force }
        Add-Content -LiteralPath $logFile -Value ('{0:u} {1}' -f (Get-Date).ToUniversalTime(), $msg)
    } catch { }
}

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
function ConvertTo-NumOrNull($v) { try { if ($null -eq $v -or "$v" -eq '') { $null } else { [double]$v } } catch { $null } }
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

function Write-Heartbeat {
    try {
        $hb = [ordered]@{ timestampUtc = (Get-Date).ToUniversalTime().ToString('o'); accepted = $script:accepted; rejected = $script:rejected }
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
            $disks += [ordered]@{ drive = ([string]$dk.drive).ToUpperInvariant(); sizeGB = (ConvertTo-NumOrNull $dk.sizeGB); freeGB = (ConvertTo-NumOrNull $dk.freeGB); freePercent = (ConvertTo-NumOrNull $dk.freePercent) }
        }
    }
    $clean = [ordered]@{
        schema         = 1
        host           = $hostName
        timestampUtc   = (Get-Date).ToUniversalTime().ToString('o')     # time of receipt, not the host's clock
        cpuPercent     = (ConvertTo-NumOrNull $d.cpuPercent)
        memTotalMB     = (ConvertTo-NumOrNull $d.memTotalMB)
        memUsedMB      = (ConvertTo-NumOrNull $d.memUsedMB)
        memUsedPercent = (ConvertTo-NumOrNull $d.memUsedPercent)
        uptimeHours    = (ConvertTo-NumOrNull $d.uptimeHours)
        disks          = $disks
        sessions       = [ordered]@{ active = (ConvertTo-NumOrNull $d.sessions.active); disconnected = (ConvertTo-NumOrNull $d.sessions.disconnected); total = (ConvertTo-NumOrNull $d.sessions.total) }
    }
    $json  = $clean | ConvertTo-Json -Depth 5
    $final = Join-Path $InboxPath "$hostName.json"
    $tmp   = Join-Path $InboxPath "$hostName.json.tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $final) { [IO.File]::Replace($tmp, $final, $null) } else { [IO.File]::Move($tmp, $final) }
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
        $ctx = $listener.EndGetContext($ar)
        $req = $ctx.Request; $res = $ctx.Response
        $ip  = $req.RemoteEndPoint.Address
        try {
            if ($req.Url.AbsolutePath -ine $expectedPath)        { Send-Status $res 404 'not found'; $script:rejected++; continue }
            if ($req.HttpMethod -ne 'POST')                      { Send-Status $res 405 'method not allowed'; $script:rejected++; continue }
            if (-not (Test-Token $req.Headers['X-AVD-Token']))   { Send-Status $res 401 'unauthorized'; $script:rejected++; Write-Log "401 from $ip"; continue }
            if ($req.ContentLength64 -gt $MaxBodyBytes)          { Send-Status $res 413 'too large'; $script:rejected++; continue }

            # Read the body with a hard limit (also for chunked requests)
            $ms = New-Object IO.MemoryStream
            $buf = New-Object byte[] 4096
            $tooBig = $false
            while (($r = $req.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
                $ms.Write($buf, 0, $r)
                if ($ms.Length -gt $MaxBodyBytes) { $tooBig = $true; break }
            }
            if ($tooBig) { Send-Status $res 413 'too large'; $script:rejected++; continue }

            $err = Save-Metrics ([Text.Encoding]::UTF8.GetString($ms.ToArray()))
            if ($err) { Send-Status $res 400 $err; $script:rejected++; Write-Log "400 from ${ip}: $err" }
            else      { Send-Status $res 204; $script:accepted++ }
        }
        catch { Write-Log "ERROR ($ip): $($_.Exception.Message)"; try { Send-Status $res 500 'error' } catch { } }
        finally { try { $res.Close() } catch { }; Invoke-Cleanup }
    }
}
finally {
    $listener.Stop(); $listener.Close()
    Write-Log 'Receiver stopped'
}
