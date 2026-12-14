<#
.SYNOPSIS
    Run once while building the golden image (as administrator).
    Copies the collector to C:\ProgramData\AVD-PRTG and registers the scheduled task (SYSTEM, every minute + at startup).

.EXAMPLE
    # Variant A: SMB share (domain-joined hosts)
    .\Install-AVDCollectorTask.ps1 -SharePath '\\fileserver01\PRTG-AVD$'

.EXAMPLE
    # Variant B: HTTP push (Entra-joined hosts)
    .\Install-AVDCollectorTask.ps1 -PushUrl 'https://prtg-probe01.contoso.local:8443/avd/metrics' -TokenSourceFile .\receiver.key
#>
[CmdletBinding(DefaultParameterSetName = 'Share')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Share')][string]$SharePath,
    [Parameter(Mandatory, ParameterSetName = 'Http')] [string]$PushUrl,
    [Parameter(ParameterSetName = 'Http')][string]$Token,            # alternative to -TokenSourceFile
    [Parameter(ParameterSetName = 'Http')][string]$TokenSourceFile,  # file that contains the token (is copied)
    [string]$TaskName = 'AVD-PRTG-Collector',
    [string]$NamePattern = '^AVD-SH-\d+$'    # host names to monitor
)

$ErrorActionPreference = 'Stop'
$target = Join-Path $env:ProgramData 'AVD-PRTG'
New-Item -ItemType Directory -Path $target -Force | Out-Null
# Lock down the folder: on multi-session hosts, users may otherwise create files in ProgramData (the task runs as SYSTEM!)
icacls $target /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls $target failed (exit code $LASTEXITCODE)" }
Copy-Item -Path (Join-Path $PSScriptRoot 'Collect-AVDMetrics.ps1') -Destination $target -Force
$script = Join-Path $target 'Collect-AVDMetrics.ps1'

if ($PSCmdlet.ParameterSetName -eq 'Http') {
    if (-not $Token -and $TokenSourceFile) { $Token = (Get-Content -LiteralPath $TokenSourceFile -Raw).Trim() }
    if (-not $Token) { throw 'Please provide -Token or -TokenSourceFile.' }
    # Token file: SYSTEM + administrators only (NOT the users of the multi-session hosts!)
    $keyFile = Join-Path $target 'collector.key'
    New-Item -ItemType File -Path $keyFile -Force | Out-Null
    icacls $keyFile /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls $keyFile failed (exit code $LASTEXITCODE)" }
    [IO.File]::WriteAllText($keyFile, $Token, (New-Object Text.UTF8Encoding($false)))
    $scriptArgs = "-PushUrl `"$PushUrl`" -TokenFile `"$keyFile`""
    $dest = $PushUrl
} else {
    $SharePath = $SharePath.TrimEnd('\')   # a trailing \ would break the quoted task argument
    $scriptArgs = "-SharePath `"$SharePath`""
    $dest = $SharePath
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -NamePattern `"$NamePattern`" $scriptArgs"

# One-time trigger in the past + repetition every minute (indefinite on Windows 10/11 / Server 2016+) + startup trigger
$trigger   = @(
    (New-ScheduledTaskTrigger -Once -At '2000-01-01 00:00' -RepetitionInterval (New-TimeSpan -Minutes 1)),
    (New-ScheduledTaskTrigger -AtStartup)
)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

# Check: the repetition interval must be 1 minute
(Get-ScheduledTask -TaskName $TaskName).Triggers | ForEach-Object { Write-Host "Trigger: $($_.CimClass.CimClassName) Repetition=$($_.Repetition.Interval)" }
Write-Host "Task '$TaskName' registered. Collector: $script -> $dest"
