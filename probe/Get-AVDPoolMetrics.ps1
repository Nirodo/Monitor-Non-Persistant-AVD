<#
.SYNOPSIS
    PRTG "EXE/Script Advanced"-Sensor (läuft auf der PROBE).
    Liest alle AVD-SH-*.json von der Freigabe, ignoriert veraltete Hosts und liefert PRTG-JSON.

.PARAMETER Metric     CPU | RAM | Disk | Sessions | Overview
.PARAMETER PerHost    zusätzlich ein Kanal je Host (max. 50 Kanäle je Sensor, PRTG-Empfehlung)
.PARAMETER Drive      nur bei Metric=Disk (Standard C:)
.PARAMETER StaleMinutes  Daten älter als X Minuten = Host gilt als "nicht da" (kein Fehler!)

.NOTES
    PRTG-Parameter (Beispiele, ohne Anführungszeichen):
      -Metric CPU -PerHost
      -Metric Disk -Drive C: -PerHost
      -Metric Overview
    Der Sensor wird nur dann rot, wenn die Freigabe nicht lesbar ist (echter Infrastrukturfehler).
    Keine/wenige Hosts online ist KEIN Fehler.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('CPU','RAM','Disk','Sessions','Overview')][string]$Metric,
    [string]$SharePath    = '\\FILESERVER\PRTG-AVD$',   # <-- anpassen
    [string]$NamePattern  = '^AVD-SH-\d+$',
    [string]$Drive        = 'C:',
    [int]   $StaleMinutes = 3,
    [switch]$PerHost,
    [int]   $MaxChannels  = 50
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }

# PRTG reicht Anführungszeichen teils literal durch
$SharePath = $SharePath.Trim("'", '"')
$Drive     = $Drive.Trim("'", '"')
if ($Drive -notmatch ':$') { $Drive += ':' }

function ConvertTo-AsciiJson([string]$json) {
    # Nicht-ASCII als \uXXXX escapen -> Ausgabe ist unabhaengig von Konsolen-Encoding
    [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}
function Out-Prtg($channels, [string]$text) {
    $r = [ordered]@{ prtg = [ordered]@{ result = [object[]]$channels; text = $text } }
    ConvertTo-AsciiJson ($r | ConvertTo-Json -Depth 6 -Compress)
}
function Out-PrtgError([string]$text) {
    # Nur für echte Infrastrukturfehler (Share nicht erreichbar) -> Sensor rot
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
        # Limits werden von PRTG nur beim ERSTELLEN des Kanals übernommen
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

# --- Share lesen ---------------------------------------------------------------------------
try {
    if (-not (Test-Path -LiteralPath $SharePath)) { throw "Freigabe/Ordner nicht erreichbar: $SharePath" }
    $files = @(Get-ChildItem -LiteralPath $SharePath -File -ErrorAction Stop |
               Where-Object { $_.BaseName -match $NamePattern -and $_.Extension -eq '.json' })
} catch {
    Out-PrtgError $_.Exception.Message
    exit 0
}

$now   = [DateTimeOffset]::UtcNow
$live  = New-Object System.Collections.Generic.List[object]
$stale = 0
$bad   = 0   # defekte / unlesbare / unplausible Dateien
function ConvertTo-NumOrNull($v) { try { if ($null -eq $v -or "$v" -eq '') { $null } else { [double]$v } } catch { $null } }
foreach ($f in $files) {
    try {
        if ($f.Length -gt 64KB -or $f.Length -eq 0) { throw 'Dateigroesse unplausibel' }
        $d = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        # PS 5.1 liefert String, PS 7 wandelt ISO-Strings selbst in DateTime um
        $raw = $d.timestampUtc
        $ts  = if ($raw -is [datetime]) { [DateTimeOffset]::new($raw.ToUniversalTime()) }
               else { [DateTimeOffset]::Parse([string]$raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal) }
        # Alter: Zeitstempel im Inhalt UND Aenderungszeit der Datei (Uhr des Fileservers) -> der schlechtere Wert zaehlt
        $ageJson = ($now - $ts).TotalMinutes
        $ageFile = ($now.UtcDateTime - $f.LastWriteTimeUtc).TotalMinutes
        if ($ageJson -lt -$StaleMinutes) { throw 'Zeitstempel in der Zukunft (Uhr des Hosts?)' }
        $age = [math]::Max($ageJson, $ageFile)

        # Host-Identitaet = Dateiname (nicht der Inhalt); alle Werte defensiv normalisieren
        $disks = @()
        foreach ($dk in @($d.disks)) {
            if ($dk -and $dk.drive) { $disks += [pscustomobject]@{ drive = ([string]$dk.drive).ToUpperInvariant(); freePercent = (ConvertTo-NumOrNull $dk.freePercent); freeGB = (ConvertTo-NumOrNull $dk.freeGB) } }
        }
        $h = [pscustomobject]@{
            host           = $f.BaseName.ToUpperInvariant()
            cpuPercent     = (ConvertTo-NumOrNull $d.cpuPercent)
            memUsedPercent = (ConvertTo-NumOrNull $d.memUsedPercent)
            uptimeHours    = (ConvertTo-NumOrNull $d.uptimeHours)
            disks          = $disks
            sessions       = [pscustomobject]@{ active = (ConvertTo-NumOrNull $d.sessions.active); disconnected = (ConvertTo-NumOrNull $d.sessions.disconnected); total = (ConvertTo-NumOrNull $d.sessions.total) }
            ageSec         = [int][math]::Max(0, $age * 60)
        }
        if ($age -le $StaleMinutes) { $live.Add($h) }
        elseif ($age -le 60)        { $stale++ }
    } catch { $bad++; continue }   # defekte/halbe/unplausible Datei -> zaehlen und ueberspringen
}
# Natuerliche Sortierung (AVD-SH-99 vor AVD-SH-100) -> stabile Kanalauswahl bei >50 Hosts
$hosts = @($live | Sort-Object { [regex]::Replace($_.host, '\d+', { param($m) $m.Value.PadLeft(8, '0') }) })
$n     = $hosts.Count

$ch  = New-Object System.Collections.Generic.List[object]
$txt = ''

$truncated = $false

# Nur Hosts mit gueltigem Wert beruecksichtigen (null = Collector konnte den Wert nicht ermitteln)
function Get-Valid([string]$prop) { @($hosts | Where-Object { $null -ne $_.$prop }) }

switch ($Metric) {

    'CPU' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'cpuPercent'
        if ($v.Count -gt 0) {
            $vals = $v | ForEach-Object { $_.cpuPercent }
            $ch.Add((New-Chan 'CPU max (Pool)' ([math]::Round(($vals | Measure-Object -Maximum).Maximum,1)) 'Percent' 1 80 95 $null $null))
            $ch.Add((New-Chan 'CPU avg (Pool)' ([math]::Round(($vals | Measure-Object -Average).Average,1)) 'Percent' 1 70 90 $null $null))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) CPU" $h.cpuPercent 'Percent' 1 80 95 $null $null)) } }
            $top = $v | Sort-Object cpuPercent -Descending | Select-Object -First 1
            $txt = "$n Hosts online; hoechste CPU: $($top.host) ($($top.cpuPercent) %)"
        }
    }

    'RAM' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'memUsedPercent'
        if ($v.Count -gt 0) {
            $vals = $v | ForEach-Object { $_.memUsedPercent }
            $ch.Add((New-Chan 'RAM belegt max (Pool)' ([math]::Round(($vals | Measure-Object -Maximum).Maximum,1)) 'Percent' 1 85 95 $null $null))
            $ch.Add((New-Chan 'RAM belegt avg (Pool)' ([math]::Round(($vals | Measure-Object -Average).Average,1)) 'Percent' 1 80 90 $null $null))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) RAM belegt" $h.memUsedPercent 'Percent' 1 85 95 $null $null)) } }
            $top = $v | Sort-Object memUsedPercent -Descending | Select-Object -First 1
            $txt = "$n Hosts online; meiste RAM: $($top.host) ($($top.memUsedPercent) %)"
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
            $ch.Add((New-Chan "$Drive frei min % (Pool)"  ([math]::Round($minPct,1)) 'Percent' 1 $null $null 15 10))
            $gbRows = @($rows | Where-Object { $null -ne $_.gb })
            if ($gbRows.Count -gt 0) { $ch.Add((New-Chan "$Drive frei min GB (Pool)" ([math]::Round(($gbRows | Measure-Object gb -Minimum).Minimum,1)) 'Custom' 1 -CustomUnit 'GB')) }
            if ($PerHost) {
                foreach ($r in $rows) {
                    if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                    $ch.Add((New-Chan "$($r.host) $Drive frei %" ([math]::Round($r.pct,1)) 'Percent' 1 $null $null 15 10))
                }
            }
            $low = $rows | Sort-Object pct | Select-Object -First 1
            $txt = "$n Hosts online; wenigster freier Platz auf $Drive $($low.host) ($([math]::Round($low.pct,1)) %)"
        }
        elseif ($n -gt 0) { $txt = "$n Hosts online, aber Laufwerk $Drive nicht gefunden (Parameter -Drive pruefen)." }
    }

    'Sessions' {
        $ch.Add((New-Chan 'Hosts online' $n 'Count'))
        $v = Get-Valid 'sessions'
        $v = @($v | Where-Object { $null -ne $_.sessions.total })
        if ($v.Count -gt 0) {
            $act = [int](($v | ForEach-Object { [int]$_.sessions.active }       | Measure-Object -Sum).Sum)
            $dis = [int](($v | ForEach-Object { [int]$_.sessions.disconnected } | Measure-Object -Sum).Sum)
            $tot = [int](($v | ForEach-Object { [int]$_.sessions.total }        | Measure-Object -Sum).Sum)
            $ch.Add((New-Chan 'Sessions gesamt (Pool)'   $tot 'Count'))
            $ch.Add((New-Chan 'Sessions aktiv (Pool)'    $act 'Count'))
            $ch.Add((New-Chan 'Sessions getrennt (Pool)' $dis 'Count'))
            if ($PerHost) { foreach ($h in $v) {
                if ($ch.Count -ge $MaxChannels) { $truncated = $true; break }
                $ch.Add((New-Chan "$($h.host) Sessions" ([int]$h.sessions.total) 'Count')) } }
            $txt = "$n Hosts online; $tot Sessions ($act aktiv, $dis getrennt)"
        }
    }

    'Overview' {
        $ch.Add((New-Chan 'Pool Status'   $(if ($n -gt 0) { 0 } else { 1 }) -Lookup 'prtg.customlookup.avd.poolstate'))
        $ch.Add((New-Chan 'Hosts online'  $n 'Count'))
        $ch.Add((New-Chan 'Hosts vor <1h verschwunden' $stale 'Count'))   # rein informativ
        # Defekte/unlesbare Dateien: Warnung, damit ein stiller Totalausfall der Collector auffaellt
        $ch.Add((New-Chan 'Dateien defekt' $bad 'Count' 0 0 $null $null $null))
        # HTTP-Push-Variante: Heartbeat des Empfaengers (_receiver.json); fehlt die Datei, wird der Kanal nicht ausgegeben
        $hbFile = Join-Path $SharePath '_receiver.json'
        if (Test-Path -LiteralPath $hbFile) {
            $hbAge = [int][math]::Max(0, ($now.UtcDateTime - (Get-Item -LiteralPath $hbFile).LastWriteTimeUtc).TotalSeconds)
            $ch.Add((New-Chan 'Receiver Alter' $hbAge 'TimeSeconds' 0 120 300 $null $null))
            try { $hb = Get-Content -LiteralPath $hbFile -Raw | ConvertFrom-Json; $ch.Add((New-Chan 'Receiver abgelehnt' ([int]$hb.rejected) 'Count')) } catch { }
        }
        if ($n -gt 0) {
            $v = @($hosts | Where-Object { $null -ne $_.sessions.total })
            $ch.Add((New-Chan 'Sessions gesamt (Pool)' ([int](($v | ForEach-Object { [int]$_.sessions.total } | Measure-Object -Sum).Sum)) 'Count'))
            $u = Get-Valid 'uptimeHours'
            if ($u.Count -gt 0) { $ch.Add((New-Chan 'Laengste Uptime' ([math]::Round(($u | ForEach-Object { $_.uptimeHours } | Measure-Object -Maximum).Maximum,1)) 'TimeHours' 1)) }
            $ch.Add((New-Chan 'Aelteste Messung' ([int](($hosts | ForEach-Object { [int]$_.ageSec } | Measure-Object -Maximum).Maximum)) 'TimeSeconds'))
            $txt = "$n Hosts online: " + (($hosts | ForEach-Object { $_.host }) -join ', ')
        }
    }
}

if (-not $txt) { $txt = 'Keine Session Hosts online (kein Fehler).' }
if ($truncated) { $txt += " | Hinweis: Kanal-Limit ($MaxChannels) erreicht, nicht alle Hosts als Einzelkanal."}
if ($bad -gt 0 -and $files.Count -gt 0) {
    $txt += " | ACHTUNG: $bad von $($files.Count) Dateien defekt/unplausibel (Collector/Uhrzeit/Rechte pruefen)"
}
if ($txt.Length -gt 1800) { $txt = $txt.Substring(0, 1800) }

Out-Prtg $ch.ToArray() $txt
exit 0
