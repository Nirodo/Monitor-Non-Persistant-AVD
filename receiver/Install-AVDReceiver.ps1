<#
.SYNOPSIS
    Sets up the HTTP-push receiver on the PROBE (run as administrator):
    folder + permissions, token, URL reservation, TLS certificate binding, firewall rule, scheduled task (starts at boot).

.EXAMPLE
    .\Install-AVDReceiver.ps1 -CertThumbprint 'A1B2...' -AllowedSource '10.20.0.0/24'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CertThumbprint,   # certificate in LocalMachine\My (CN/SAN = the name the hosts use)
    [Parameter(Mandatory)][string]$AllowedSource,    # e.g. the subnet of the AVD hosts: '10.20.0.0/24'
    [int]$Port = 8443,
    [int]$MaxHosts = 500,
    [string]$NamePattern = '^AVD-SH-\d+$',   # host names to accept
    [string]$TaskName = 'AVD-PRTG-Receiver'
)

$ErrorActionPreference = 'Stop'
$cert = Get-Item "Cert:\LocalMachine\My\$($CertThumbprint -replace '\s','')" -ErrorAction Stop
$base  = Join-Path $env:ProgramData 'AVD-PRTG'
$inbox = Join-Path $base 'inbox'
$key   = Join-Path $base 'receiver.key'
$prefix = "https://+:$Port/avd/"
$logs  = Join-Path $base 'logs'
# NETWORK SERVICE by SID: the account name is localized (e.g. German Windows)
$ns = ([Security.Principal.SecurityIdentifier]'S-1-5-20').Translate([Security.Principal.NTAccount]).Value
# Native tools do not throw on failure
function Assert-Native([string]$what) { if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" } }

# --- Folders + permissions ---
New-Item -ItemType Directory -Path $inbox, $logs -Force | Out-Null
icacls $base  /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-20:(OI)(CI)RX' | Out-Null
Assert-Native "icacls $base"
foreach ($dir in $inbox, $logs) {
    icacls $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-20:(OI)(CI)M' | Out-Null
    Assert-Native "icacls $dir"
}
# Note: if the PRTG probe service does NOT run as SYSTEM, grant that account read access to $inbox.

# --- Token (only generated if none exists yet) ---
if (-not (Test-Path -LiteralPath $key)) {
    New-Item -ItemType File -Path $key -Force | Out-Null
    $b = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($b)
    [IO.File]::WriteAllText($key, [Convert]::ToBase64String($b), (New-Object Text.UTF8Encoding($false)))
    Write-Host "New token generated: $key  (use it for the golden image: Install-AVDCollectorTask.ps1 -TokenSourceFile)"
} else { Write-Host "Existing token left unchanged: $key" }
# Always re-applied, so an existing key with wrong permissions gets fixed
icacls $key /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' '*S-1-5-20:R' | Out-Null
Assert-Native "icacls $key"

# --- Receiver script ---
Copy-Item -Path (Join-Path $PSScriptRoot 'Receive-AVDMetrics.ps1') -Destination $base -Force
$script = Join-Path $base 'Receive-AVDMetrics.ps1'

# --- URL reservation + TLS binding (http.sys) ---
$appId = '{7c1f0e52-9a4b-4f3d-8b6a-2d5e9c0a41f7}'   # fixed, identifies our own certificate binding
$bound = (netsh http show sslcert ipport=0.0.0.0:$Port) -join "`n"
if ($bound -match '\{[0-9a-fA-F-]{36}\}' -and $Matches[0] -ne $appId) {
    throw "Port $Port already has a certificate binding of another application ($($Matches[0])). Use -Port, or if it is an old AVD receiver: netsh http delete sslcert ipport=0.0.0.0:$Port"
}
netsh http delete urlacl url=$prefix | Out-Null
netsh http add urlacl url=$prefix 'sddl=D:(A;;GX;;;NS)' | Out-Null
Assert-Native 'netsh add urlacl'
netsh http delete sslcert ipport=0.0.0.0:$Port | Out-Null
netsh http add sslcert ipport=0.0.0.0:$Port certhash=$($cert.Thumbprint) appid=$appId certstorename=MY | Out-Null
Assert-Native 'netsh add sslcert'

# --- Firewall: only from the AVD subnet ---
Get-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -Direction Inbound -Protocol TCP -LocalPort $Port `
    -RemoteAddress $AllowedSource -Action Allow | Out-Null

# --- Scheduled task (starts at boot, restarts on failure) ---
$action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -Prefix `"$prefix`" -InboxPath `"$inbox`" -TokenFile `"$key`" -MaxHosts $MaxHosts -NamePattern `"$NamePattern`""
# The repetition restarts a crashed receiver (ignored while it is running)
$trigger   = @(
    (New-ScheduledTaskTrigger -Once -At '2000-01-01 00:00' -RepetitionInterval (New-TimeSpan -Minutes 1)),
    (New-ScheduledTaskTrigger -AtStartup)
)
$principal = New-ScheduledTaskPrincipal -UserId $ns -LogonType ServiceAccount
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Stop-ScheduledTask -TaskName $TaskName   # a running old version would keep the port
Start-ScheduledTask -TaskName $TaskName

Write-Host "Receiver running: $prefix  -> $inbox"
Write-Host "PRTG sensors: -SharePath '$inbox'   (quote the parameter with single quotes)"
