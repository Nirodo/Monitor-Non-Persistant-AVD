<#
.SYNOPSIS
    Richtet den HTTP-Push-Empfaenger auf der PROBE ein (als Administrator ausfuehren):
    Ordner + Rechte, Token, URL-Reservierung, TLS-Zertifikat-Bindung, Firewall-Regel, Scheduled Task (Start beim Boot).

.EXAMPLE
    .\Install-AVDReceiver.ps1 -CertThumbprint 'A1B2...' -AllowedSource '10.20.0.0/24'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CertThumbprint,   # Zertifikat in LocalMachine\My (CN/SAN = Name, den die Hosts verwenden)
    [Parameter(Mandatory)][string]$AllowedSource,    # z. B. Subnetz der AVD-Hosts: '10.20.0.0/24'
    [int]$Port = 8443,
    [string]$TaskName = 'AVD-PRTG-Receiver'
)

$ErrorActionPreference = 'Stop'
$cert = Get-Item "Cert:\LocalMachine\My\$($CertThumbprint -replace '\s','')" -ErrorAction Stop
$base  = Join-Path $env:ProgramData 'AVD-PRTG'
$inbox = Join-Path $base 'inbox'
$key   = Join-Path $base 'receiver.key'
$prefix = "https://+:$Port/avd/"
$ns = 'NT AUTHORITY\NETWORK SERVICE'

# --- Ordner + Rechte ---
New-Item -ItemType Directory -Path $inbox -Force | Out-Null
icacls $base  /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "${ns}:(OI)(CI)RX" | Out-Null
icacls $inbox /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "${ns}:(OI)(CI)M"  | Out-Null
# Hinweis: Laeuft der PRTG-Probe-Dienst NICHT als SYSTEM, dort Leserecht auf $inbox ergaenzen.

# --- Token (nur erzeugen, wenn noch keiner existiert) ---
if (-not (Test-Path -LiteralPath $key)) {
    New-Item -ItemType File -Path $key -Force | Out-Null
    icacls $key /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' "${ns}:R" | Out-Null
    $b = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($b)
    [IO.File]::WriteAllText($key, [Convert]::ToBase64String($b), (New-Object Text.UTF8Encoding($false)))
    Write-Host "Neuer Token erzeugt: $key  (Inhalt fuer das Golden Image: Install-AVDCollectorTask.ps1 -TokenSourceFile)"
} else { Write-Host "Vorhandener Token bleibt unveraendert: $key" }

# --- Empfaenger-Skript ---
Copy-Item -Path (Join-Path $PSScriptRoot 'Receive-AVDMetrics.ps1') -Destination $base -Force
$script = Join-Path $base 'Receive-AVDMetrics.ps1'

# --- URL-Reservierung + TLS-Bindung (http.sys) ---
netsh http delete urlacl url=$prefix 2>&1 | Out-Null
netsh http add urlacl url=$prefix user="$ns" | Out-Null
netsh http delete sslcert ipport=0.0.0.0:$Port 2>&1 | Out-Null
$appId = '{' + [guid]::NewGuid().ToString() + '}'
netsh http add sslcert ipport=0.0.0.0:$Port certhash=$($cert.Thumbprint) appid=$appId certstorename=MY | Out-Null

# --- Firewall: nur aus dem AVD-Subnetz ---
Get-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -Direction Inbound -Protocol TCP -LocalPort $Port `
    -RemoteAddress $AllowedSource -Action Allow | Out-Null

# --- Scheduled Task (Start beim Boot, Neustart bei Absturz) ---
$action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -Prefix `"$prefix`" -InboxPath `"$inbox`" -TokenFile `"$key`""
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId $ns -LogonType ServiceAccount
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName

Write-Host "Empfaenger laeuft: $prefix  -> $inbox"
Write-Host "PRTG-Sensoren: -SharePath '$inbox'   (Parameter in einfachen Anfuehrungszeichen)"
