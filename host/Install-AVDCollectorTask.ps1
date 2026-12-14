<#
.SYNOPSIS
    Beim Bau des Golden Images einmalig ausfuehren (als Administrator).
    Kopiert den Collector nach C:\ProgramData\AVD-PRTG und registriert den Scheduled Task (SYSTEM, jede Minute + beim Start).

.EXAMPLE
    # Variante A: SMB-Share (domaenen-joined)
    .\Install-AVDCollectorTask.ps1 -SharePath '\\fileserver01\PRTG-AVD$'

.EXAMPLE
    # Variante B: HTTP-Push (Entra-joined)
    .\Install-AVDCollectorTask.ps1 -PushUrl 'https://prtg-probe01.contoso.local:8443/avd/metrics' -TokenSourceFile .\receiver.key
#>
[CmdletBinding(DefaultParameterSetName = 'Share')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Share')][string]$SharePath,
    [Parameter(Mandatory, ParameterSetName = 'Http')] [string]$PushUrl,
    [Parameter(ParameterSetName = 'Http')][string]$Token,            # alternativ zu -TokenSourceFile
    [Parameter(ParameterSetName = 'Http')][string]$TokenSourceFile,  # Datei mit dem Token (wird kopiert)
    [string]$TaskName = 'AVD-PRTG-Collector'
)

$ErrorActionPreference = 'Stop'
$target = Join-Path $env:ProgramData 'AVD-PRTG'
New-Item -ItemType Directory -Path $target -Force | Out-Null
# Ordner absichern: auf Multi-Session-Hosts duerfen Benutzer in ProgramData sonst Dateien anlegen (SYSTEM-Task!)
icacls $target /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
Copy-Item -Path (Join-Path $PSScriptRoot 'Collect-AVDMetrics.ps1') -Destination $target -Force
$script = Join-Path $target 'Collect-AVDMetrics.ps1'

if ($PSCmdlet.ParameterSetName -eq 'Http') {
    if (-not $Token -and $TokenSourceFile) { $Token = (Get-Content -LiteralPath $TokenSourceFile -Raw).Trim() }
    if (-not $Token) { throw 'Bitte -Token oder -TokenSourceFile angeben.' }
    # Token-Datei: nur SYSTEM + Administratoren (NICHT die Benutzer der Multi-Session-Hosts!)
    $keyFile = Join-Path $target 'collector.key'
    New-Item -ItemType File -Path $keyFile -Force | Out-Null
    icacls $keyFile /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
    [IO.File]::WriteAllText($keyFile, $Token, (New-Object Text.UTF8Encoding($false)))
    $scriptArgs = "-PushUrl `"$PushUrl`" -TokenFile `"$keyFile`""
    $dest = $PushUrl
} else {
    $SharePath = $SharePath.TrimEnd('\')   # ein abschliessendes \ wuerde das Task-Argument zerstoeren
    $scriptArgs = "-SharePath `"$SharePath`""
    $dest = $SharePath
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" $scriptArgs"

# Einmal-Trigger in der Vergangenheit + Wiederholung jede Minute (unbegrenzt, Windows 10/11 / Server 2016+) + Start-Trigger
$trigger   = @(
    (New-ScheduledTaskTrigger -Once -At '2000-01-01 00:00' -RepetitionInterval (New-TimeSpan -Minutes 1)),
    (New-ScheduledTaskTrigger -AtStartup)
)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

# Kontrolle: Wiederholung muss 1 Minute sein
(Get-ScheduledTask -TaskName $TaskName).Triggers | ForEach-Object { Write-Host "Trigger: $($_.CimClass.CimClassName) Repetition=$($_.Repetition.Interval)" }
Write-Host "Task '$TaskName' registriert. Collector: $script -> $dest"
