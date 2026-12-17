# start-immich.ps1 を「ログオン時」に実行するタスクを登録する。
# マウント(RAID)が整ってから immich を起動させ、空マウントでの起動ループを防ぐ。
# 管理者 PowerShell で実行:  .\scripts\register-startup-task.ps1
#
# 補足: start-immich.ps1 自身がドライブ出現と dockerd/マウントを待つので、
#       Rancher の自動起動より少し遅れて走れば十分。Delay はさらなる保険。

param(
    [string]$Delay = 'PT1M',              # ログオン後の遅延（1分）
    [string]$TaskName = 'immich-startup'
)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'start-immich.ps1'

$action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`""

$trigger = New-ScheduledTaskTrigger -AtLogOn
$trigger.Delay = $Delay

$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
    -DontStopOnIdleEnd -RunOnlyIfNetworkAvailable:$false `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
    -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force

Write-Host "登録した: タスク '$TaskName' ログオン $Delay 後に start-immich.ps1" -ForegroundColor Green
Write-Host "手動実行テスト:  Start-ScheduledTask -TaskName $TaskName"
