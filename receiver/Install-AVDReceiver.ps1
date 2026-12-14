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
    [string]$TaskName = 'AVD-PRTG-Receiver'
)

$ErrorActionPreference = 'Stop'
$cert = Get-Item "Cert:\LocalMachine\My\$($CertThumbprint -replace '\s','')" -ErrorAction Stop
$base  = Join-Path $env:ProgramData 'AVD-PRTG'
$inbox = Join-Path $base 'inbox'
$key   = Join-Path $base 'receiver.key'
$prefix = "https://+:$Port/avd/"
$ns = 'NT AUTHORITY\NETWORK SERVICE'

# --- Folders + permissions ---
New-Item -ItemType Directory -Path $inbox -Force | Out-Null
icacls $base  /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "${ns}:(OI)(CI)RX" | Out-Null
icacls $inbox /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "${ns}:(OI)(CI)M"  | Out-Null
# Note: if the PRTG probe service does NOT run as SYSTEM, grant that account read access to $inbox.

# --- Token (only generated if none exists yet) ---
if (-not (Test-Path -LiteralPath $key)) {
    New-Item -ItemType File -Path $key -Force | Out-Null
    icacls $key /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' "${ns}:R" | Out-Null
    $b = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($b)
    [IO.File]::WriteAllText($key, [Convert]::ToBase64String($b), (New-Object Text.UTF8Encoding($false)))
    Write-Host "New token generated: $key  (use it for the golden image: Install-AVDCollectorTask.ps1 -TokenSourceFile)"
} else { Write-Host "Existing token left unchanged: $key" }

# --- Receiver script ---
Copy-Item -Path (Join-Path $PSScriptRoot 'Receive-AVDMetrics.ps1') -Destination $base -Force
$script = Join-Path $base 'Receive-AVDMetrics.ps1'

# --- URL reservation + TLS binding (http.sys) ---
netsh http delete urlacl url=$prefix 2>&1 | Out-Null
netsh http add urlacl url=$prefix user="$ns" | Out-Null
netsh http delete sslcert ipport=0.0.0.0:$Port 2>&1 | Out-Null
$appId = '{' + [guid]::NewGuid().ToString() + '}'
netsh http add sslcert ipport=0.0.0.0:$Port certhash=$($cert.Thumbprint) appid=$appId certstorename=MY | Out-Null

# --- Firewall: only from the AVD subnet ---
Get-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'AVD-PRTG Receiver' -Direction Inbound -Protocol TCP -LocalPort $Port `
    -RemoteAddress $AllowedSource -Action Allow | Out-Null

# --- Scheduled task (starts at boot, restarts on failure) ---
$action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -Prefix `"$prefix`" -InboxPath `"$inbox`" -TokenFile `"$key`""
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId $ns -LogonType ServiceAccount
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName

Write-Host "Receiver running: $prefix  -> $inbox"
Write-Host "PRTG sensors: -SharePath '$inbox'   (quote the parameter with single quotes)"
