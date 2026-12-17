# monitor-containers.ps1 を Windows タスクスケジューラに「5分間隔」で登録する。
# 管理者 PowerShell で実行:  .\scripts\register-monitor-task.ps1
# 事前に .env の MONITOR_WEBHOOK_URL を設定しておくこと。

param(
    [int]$IntervalMinutes = 5,
    [string]$TaskName = 'immich-monitor'
)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'monitor-containers.ps1'

$action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -Quiet"

# 5分間隔で「無限」反復。起動直後からも動くよう At は現在時刻。
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
    -DontStopOnIdleEnd -RunOnlyIfNetworkAvailable:$false `
    -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force

Write-Host "登録した: タスク '$TaskName' $IntervalMinutes 分間隔" -ForegroundColor Green
Write-Host "まず通知テスト:  .\scripts\monitor-containers.ps1 -Test"
Write-Host "手動実行:        Start-ScheduledTask -TaskName $TaskName"
