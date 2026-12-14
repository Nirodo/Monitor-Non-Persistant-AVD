<#
.SYNOPSIS
    PRTG "EXE/Script Advanced" sensor (runs on the PRTG PROBE).
    Reads all AVD-SH-*.json files from a folder/share, ignores stale hosts and returns PRTG JSON.

.PARAMETER Metric        CPU | RAM | Disk | Sessions | Overview
.PARAMETER SharePath     Folder or UNC share that contains the <HOSTNAME>.json files (SMB variant: the share,
                         HTTP-push variant: the receiver's inbox folder). Unicode paths (e.g. umlauts) are supported.
.PARAMETER NamePattern   Regex for host names that are monitored (default: AVD-SH-<number>)
.PARAMETER PerHost       Additionally output one channel per host (PRTG recommends max. 50 channels per sensor)
.PARAMETER Drive         Only for Metric=Disk (default C:)
.PARAMETER StaleMinutes  Data older than this = host is treated as "not there" (NOT an error!)
.PARAMETER MaxChannels   Upper limit for channels per sensor

.NOTES
    PRTG parameter examples (quote paths with single quotes):
      -Metric CPU -PerHost
      -Metric Disk -Drive C: -PerHost
      -Metric Overview -SharePath '\\fileserver\PRTG-AVD$'
    The sensor only turns red if the folder/share is not readable (a real infrastructure error).
    "No / few hosts online" is NOT an error.
    Output is pure ASCII (non-ASCII characters are \uXXXX-escaped), so it does not depend on any console encoding.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('CPU','RAM','Disk','Sessions','Overview')][string]$Metric,
    [string]$SharePath    = '\\FILESERVER\PRTG-AVD$',   # <-- adjust
    [string]$NamePattern  = '^AVD-SH-\d+$',
    [string]$Drive        = 'C:',
    [int]   $StaleMinutes = 3,
    [switch]$PerHost,
    [int]   $MaxChannels  = 50
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }

# PRTG sometimes passes quotes through literally
$SharePath = $SharePath.Trim("'", '"')
$Drive     = $Drive.Trim("'", '"')
if ($Drive -notmatch ':$') { $Drive += ':' }
$Drive     = $Drive.ToUpperInvariant()   # part of the channel name: d: and D: would create two channels

function ConvertTo-AsciiJson([string]$json) {
    # Escape non-ASCII as \uXXXX -> output is independent of the console encoding
    [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}
function Out-Prtg($channels, [string]$text) {
    $r = [ordered]@{ prtg = [ordered]@{ result = [object[]]$channels; text = $text } }
    ConvertTo-AsciiJson ($r | ConvertTo-Json -Depth 6 -Compress)
}
function Out-PrtgError([string]$text) {
    # Only for real infrastructure errors (share not reachable) -> sensor turns red
    ConvertTo-AsciiJson ([ordered]@{ prtg = [ordered]@{ error = 1; text = $text } } | ConvertTo-Json -Compress)
}
function New-Chan {
    param([string]$Name, $Value, [string]$Unit = 'Count', [int]$Float = 0,
          $MaxWarn, $MaxErr, $MinWarn, $MinErr, [string]$Lookup, [string]$CustomUnit)
    $c = [ordered]@{ channel = $Name; value = $Value }
    if ($Lookup) { $c.valuelookup = $Lookup }
    else {
        $c.unit  = $Unit
        $c.float = $Float
        if ($CustomUnit) { $c.customunit = $CustomUnit }
        # PRTG only applies limits when the channel is CREATED
        if ($null -ne $MaxWarn -or $null -ne $MaxErr -or $null -ne $MinWarn -or $null -ne $MinErr) {
            $c.limitmode = 1
            if ($null -ne $MaxWarn) { $c.limitmaxwarning = $MaxWarn }
            if ($null -ne $MaxErr)  { $c.limitmaxerror   = $MaxErr }
            if ($null -ne $MinWarn) { $c.limitminwarning = $MinWarn }
            if ($null -ne $MinErr)  { $c.limitminerror   = $MinErr }
        }
    }
    $c
}

# --- Read the share -----------------------------------------------------------------------
try {
    if (-not (Test-Path -LiteralPath $SharePath)) { throw "Share/folder not reachable: $SharePath" }
    $files = @(Get-ChildItem -LiteralPath $SharePath -File -ErrorAction Stop |
               Where-Object { $_.BaseName -match $NamePattern -and $_.Extension -eq '.json' })
} catch {
    Out-PrtgError $_.Exception.Message
    exit 0
}

$now   = [DateTimeOffset]::UtcNow
$live  = New-Object System.Collections.Generic.List[object]
$stale = 0
$bad   = 0   # corrupt / unreadable / implausible files
# Outside 0..$max (including NaN and Infinity) = no value
function ConvertTo-NumOrNull($v, [double]$max = 1e9) { try { if ($null -eq $v -or "$v" -eq '') { return $null }; $n = [double]$v; if ($n -ge 0 -and $n -le $max) { $n } else { $null } } catch { $null } }
# Shared read so the writers can replace the file meanwhile; retry if we hit the replace itself
function Read-SharedText([string]$path) {
    for ($try = 1; ; $try++) {
        try {
            $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
        } catch { if ($try -ge 3) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
foreach ($f in $files) {
    try {
        if ($f.Length -gt 64KB -or $f.Length -eq 0) { throw 'Implausible file size' }
        $d = Read-SharedText $f.FullName | ConvertFrom-Json
        # PS 5.1 returns a string, PS 7 converts ISO strings to DateTime on its own
        $raw = $d.timestampUtc
        # No offset in the text = UTC, the same as the string branch below
        if ($raw -is [datetime] -and $raw.Kind -eq 'Unspecified') { $raw = [datetime]::SpecifyKind($raw, 'Utc') }
        $ts  = if ($raw -is [datetime]) { [DateTimeOffset]::new($raw.ToUniversalTime()) }
               else { [DateTimeOffset]::Parse([string]$raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal) }
        # Age: timestamp inside the file AND file modification time (clock of the file server) -> the worse value counts
        $ageJson = ($now - $ts).TotalMinutes
        $ageFile = ($now.UtcDateTime - $f.LastWriteTimeUtc).TotalMinutes
        if ($ageJson -lt -$StaleMinutes) { throw 'Timestamp in the future (host clock?)' }
        $age = [math]::Max($ageJson, $ageFile)

        # Host identity = file name (not the content); normalize all values defensively
        $disks = @()
        foreach ($dk in @($d.disks)) {
            if ($dk -and $dk.drive) { $disks += [pscustomobject]@{ drive = ([string]$dk.drive).ToUpperInvariant(); freePercent = (ConvertTo-NumOrNull $dk.freePercent 100); freeGB = (ConvertTo-NumOrNull $dk.freeGB) } }
        }
        $h = [pscustomobject]@{
            host           = $f.BaseName.ToUpperInvariant()
            cpuPercent     = (ConvertTo-NumOrNull $d.cpuPercent 100)
            memUsedPercent = (ConvertTo-NumOrNull $d.memUsedPercent 100)
            uptimeHours    = (ConvertTo-NumOrNull $d.uptimeHours 1e6)
            disks          = $disks
            sessions       = [pscustomobject]@{ active = (ConvertTo-NumOrNull $d.sessions.active 10000); disconnected = (ConvertTo-NumOrNull $d.sessions.disconnected 10000); total = (ConvertTo-NumOrNull $d.sessions.total 10000) }
            ageSec         = [int][math]::Max(0, $age * 60)
        }
        if ($age -le $StaleMinutes) { $live.Add($h) }
        elseif ($age -le 60)        { $stale++ }
    } catch { $bad++; continue }   # corrupt/partial/implausible file -> count and skip
}
# Natural sort (AVD-SH-99 before AVD-SH-100) -> stable channel selection with >50 hosts
$hosts = @($live | Sort-Object { [regex]::Replace($_.host, '\d+', { param($m) $m.Value.PadLeft(8, '0') }) })
$n     = $hosts.Count

$ch  = New-Object System.Collections.Generic.List[object]
$txt = ''

$truncated = $false

# Only consider hosts with a valid value (null = collector could not determine it)
# The leading comma keeps a single result an array (PS 5.1 has no .Count on a lone object)
function Get-Valid([string]$prop) { ,@($hosts | Where-Object { $null -ne $_.$prop }) }

switch ($Metric) {

    'CPU' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'cpuPercent'
        if ($v.Count -gt 0) {
            $vals = $v | ForEach-Object { $_.cpuPercent }
            $ch.Add((New-Chan 'CPU max (pool)' ([math]::Round(($vals | Measure-Object -Maximum).Maximum,1)) 'Percent' 1 80 95 $null $null))
            $ch.Add((New-Chan 'CPU avg (pool)' ([math]::Round(($vals | Measure-Object -Average).Average,1)) 'Percent' 1 70 90 $null $null))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) CPU" $h.cpuPercent 'Percent' 1 80 95 $null $null)) } }
            $top = $v | Sort-Object cpuPercent -Descending | Select-Object -First 1
            $txt = "$n hosts online; highest CPU: $($top.host) ($($top.cpuPercent) %)"
        }
    }

    'RAM' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'memUsedPercent'
        if ($v.Count -gt 0) {
            $vals = $v | ForEach-Object { $_.memUsedPercent }
            $ch.Add((New-Chan 'RAM used max (pool)' ([math]::Round(($vals | Measure-Object -Maximum).Maximum,1)) 'Percent' 1 85 95 $null $null))
            $ch.Add((New-Chan 'RAM used avg (pool)' ([math]::Round(($vals | Measure-Object -Average).Average,1)) 'Percent' 1 80 90 $null $null))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) RAM used" $h.memUsedPercent 'Percent' 1 85 95 $null $null)) } }
            $top = $v | Sort-Object memUsedPercent -Descending | Select-Object -First 1
            $txt = "$n hosts online; most RAM used: $($top.host) ($($top.memUsedPercent) %)"
        }
    }

    'Disk' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $rows = @()
        foreach ($h in $hosts) {
            $dk = @($h.disks) | Where-Object { $_.drive -eq $Drive.ToUpperInvariant() -and $null -ne $_.freePercent } | Select-Object -First 1
            if ($dk) { $rows += [pscustomobject]@{ host = $h.host; pct = $dk.freePercent; gb = $dk.freeGB } }
        }
        if ($rows.Count -gt 0) {
            $minPct = ($rows | Measure-Object pct -Minimum).Minimum
            $ch.Add((New-Chan "$Drive free min % (pool)"  ([math]::Round($minPct,1)) 'Percent' 1 $null $null 15 10))
            $gbRows = @($rows | Where-Object { $null -ne $_.gb })
            if ($gbRows.Count -gt 0) { $ch.Add((New-Chan "$Drive free min GB (pool)" ([math]::Round(($gbRows | Measure-Object gb -Minimum).Minimum,1)) 'Custom' 1 -CustomUnit 'GB')) }
            if ($PerHost) {
                foreach ($r in $rows) {
                    if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                    $ch.Add((New-Chan "$($r.host) $Drive free %" ([math]::Round($r.pct,1)) 'Percent' 1 $null $null 15 10))
                }
            }
            $low = $rows | Sort-Object pct | Select-Object -First 1
            $txt = "$n hosts online; least free space: $($low.host) on $Drive ($([math]::Round($low.pct,1)) %)"
        }
        elseif ($n -gt 0) { $txt = "$n hosts online, but drive $Drive not found (check the -Drive parameter)." }
    }

    'Sessions' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'sessions'
        $v = @($v | Where-Object { $null -ne $_.sessions.total })
        if ($v.Count -gt 0) {
            $act = [int](($v | ForEach-Object { [int]$_.sessions.active }       | Measure-Object -Sum).Sum)
            $dis = [int](($v | ForEach-Object { [int]$_.sessions.disconnected } | Measure-Object -Sum).Sum)
            $tot = [int](($v | ForEach-Object { [int]$_.sessions.total }        | Measure-Object -Sum).Sum)
            $ch.Add((New-Chan 'Sessions total (pool)'        $tot 'Count'))
            $ch.Add((New-Chan 'Sessions active (pool)'       $act 'Count'))
            $ch.Add((New-Chan 'Sessions disconnected (pool)' $dis 'Count'))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) sessions" ([int]$h.sessions.total) 'Count')) } }
            $txt = "$n hosts online; $tot sessions ($act active, $dis disconnected)"
        }
    }

    'Overview' {
        $ch.Add((New-Chan 'Pool state'   $(if ($n -gt 0) { 0 } else { 1 }) -Lookup 'prtg.customlookup.avd.poolstate'))
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $ch.Add((New-Chan 'Hosts gone <1h' $stale 'Count'))   # informational only
        # Corrupt/unreadable files: warning, so that a silent total failure of the collectors becomes visible
        $ch.Add((New-Chan 'Corrupt files' $bad 'Count' 0 0 $null $null $null))
        # HTTP-push variant: heartbeat of the receiver (_receiver.json); if the file is missing, the channels are omitted
        $hbFile = Join-Path $SharePath '_receiver.json'
        if (Test-Path -LiteralPath $hbFile) {
            $hbAge = [int][math]::Max(0, ($now.UtcDateTime - (Get-Item -LiteralPath $hbFile).LastWriteTimeUtc).TotalSeconds)
            $ch.Add((New-Chan 'Receiver age' $hbAge 'TimeSeconds' 0 120 300 $null $null))
            try { $hb = Get-Content -LiteralPath $hbFile -Raw | ConvertFrom-Json; $ch.Add((New-Chan 'Receiver rejected (5 min)' ([int]$hb.recentRejected) 'Count' 0 0 $null $null $null)) } catch { }
        }
        if ($n -gt 0) {
            $v = @($hosts | Where-Object { $null -ne $_.sessions.total })
            $ch.Add((New-Chan 'Sessions total (pool)' ([int](($v | ForEach-Object { [int]$_.sessions.total } | Measure-Object -Sum).Sum)) 'Count'))
            $u = Get-Valid 'uptimeHours'
            if ($u.Count -gt 0) { $ch.Add((New-Chan 'Longest uptime' ([math]::Round(($u | ForEach-Object { $_.uptimeHours } | Measure-Object -Maximum).Maximum,1)) 'TimeHours' 1)) }
            $ch.Add((New-Chan 'Oldest data' ([int](($hosts | ForEach-Object { [int]$_.ageSec } | Measure-Object -Maximum).Maximum)) 'TimeSeconds'))
            $txt = "$n hosts online: " + (($hosts | Select-Object -First 30 | ForEach-Object { $_.host }) -join ', ')   # short, so warnings stay visible
            if ($n -gt 30) { $txt += ", and $($n - 30) more" }
        }
    }
}

if (-not $txt) { $txt = 'No session hosts online (not an error).' }
if ($truncated) { $txt += " | Note: channel limit ($MaxChannels) reached, not all hosts have their own channel." }
if ($bad -gt 0 -and $files.Count -gt 0) {
    $txt += " | WARNING: $bad of $($files.Count) files corrupt/implausible (check collector / clock / permissions)"
}
if ($txt.Length -gt 1800) { $txt = $txt.Substring(0, 1800) }

Out-Prtg $ch.ToArray() $txt
exit 0
