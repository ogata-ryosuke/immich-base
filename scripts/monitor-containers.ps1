# Rancher (dockerd) の全コンテナを監視し、停止/異常を Webhook 通知する。
# 本システム(immich)に限らず、一度でも Running になったコンテナを「自動学習」して監視対象にする。
#
# 使い方（手動実行）:        .\scripts\monitor-containers.ps1
# 通知テスト:               .\scripts\monitor-containers.ps1 -Test
# 定期実行の登録(5分間隔):   .\scripts\register-monitor-task.ps1
#
# 必要な設定（.env に追記。example.env 参照）:
#   MONITOR_WEBHOOK_URL=https://discord.com/api/webhooks/...   または Slack Incoming Webhook URL
#   MONITOR_STATE_DIR=   （任意。状態ファイルの置き場。既定は C:\immich\monitor）
#
# 設計メモ:
#   - 「状態が変化した時だけ」通知する（毎回鳴らさない）。復旧時は「復旧」も送る。
#   - docker(dockerd) 自体が無応答のときも 1 度だけ通知する（キー __docker__）。
#   - 問題とみなす状態: exited / dead / restarting / unhealthy / 完全消失(docker rm 等)。
#     paused / created は意図的操作のことが多いので鳴らさない。

param(
    [string]$WebhookUrl,                 # 省略時は .env の MONITOR_WEBHOOK_URL
    [switch]$Test,                       # テスト通知を送って終了
    [switch]$Quiet                       # コンソール出力を抑制
)

$ErrorActionPreference = 'Stop'

function Write-Info($msg) { if (-not $Quiet) { Write-Host $msg } }

# --- .env 読み込み（backup-db.ps1 と同じ流儀） -------------------------------
$repoRoot = Split-Path -Parent $PSScriptRoot
$envFile  = Join-Path $repoRoot '.env'
$envMap = @{}
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*#') { return }
        if ($_ -match '^\s*([^=]+?)\s*=\s*(.*)$') { $envMap[$Matches[1]] = $Matches[2].Trim() }
    }
}

if (-not $WebhookUrl) { $WebhookUrl = $envMap['MONITOR_WEBHOOK_URL'] }
if (-not $WebhookUrl) {
    throw "通知先が未設定。.env に MONITOR_WEBHOOK_URL を設定するか -WebhookUrl で渡すこと。"
}

# 状態ファイルの保管先。リポジトリ(コード管理)には置かない。また F:(RAID) にも置かない
# ――監視は F: が落ちた時こそ動く必要があるため、常時マウントの内蔵SSDに置く。
# 既定は他の immich データ（DB/バックアップ）と同じ C:\immich 配下。
$stateDir = $envMap['MONITOR_STATE_DIR']
if (-not $stateDir) { $stateDir = 'C:\immich\monitor' }
if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
$stateFile = Join-Path $stateDir 'state.json'

$hostName = $env:COMPUTERNAME
$nowStr   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

# --- Webhook 送信（Discord / Slack 両対応） ---------------------------------
# Discord は content、Slack は text を読む。両方のキーを入れておけばどちらでも動く
# （相手が知らないキーは無視される）。
function Send-Notify([string]$message) {
    $payload = @{ content = $message; text = $message } | ConvertTo-Json -Compress
    try {
        Invoke-RestMethod -Uri $WebhookUrl -Method Post -ContentType 'application/json; charset=utf-8' `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
        Write-Info "[notify] sent"
    } catch {
        Write-Info "[notify] 送信失敗: $($_.Exception.Message)"
    }
}

if ($Test) {
    Send-Notify "✅ [$hostName] 監視のテスト通知です（$nowStr）。これが届けば通知設定は正常です。"
    Write-Info "[monitor] テスト通知を送信した。"
    return
}

# --- 状態ファイルの読み込み -------------------------------------------------
# state = @{ known = @(名前...) ; down = @(名前...) }
$known = New-Object System.Collections.Generic.HashSet[string]
$down  = New-Object System.Collections.Generic.HashSet[string]
if (Test-Path $stateFile) {
    try {
        $loaded = Get-Content $stateFile -Raw | ConvertFrom-Json
        foreach ($n in @($loaded.known)) { if ($n) { [void]$known.Add([string]$n) } }
        foreach ($n in @($loaded.down))  { if ($n) { [void]$down.Add([string]$n) } }
    } catch { Write-Info "[monitor] 状態ファイルが壊れていたので作り直す: $stateFile" }
}

function Save-State {
    $obj = [ordered]@{ known = @($known); down = @($down); updated = $nowStr }
    ($obj | ConvertTo-Json -Depth 4) | Set-Content -Path $stateFile -Encoding UTF8
}

$downNotify = New-Object System.Collections.Generic.List[string]  # 今回新たに落ちた
$upNotify   = New-Object System.Collections.Generic.List[string]  # 今回復旧した

# --- docker 応答チェック ----------------------------------------------------
$raw = $null
try {
    $raw = docker ps -a --no-trunc --format '{{.Names}}`t{{.State}}`t{{.Status}}' 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($raw -join "`n") }
} catch {
    # dockerd 無応答 / Rancher 停止
    if (-not $down.Contains('__docker__')) {
        [void]$down.Add('__docker__')
        Save-State
        Send-Notify "🔴 [$hostName] Docker(Rancher) が応答しません。全コンテナが停止している可能性があります。`n時刻: $nowStr"
        Write-Info "[monitor] docker 無応答を通知した。"
    } else {
        Write-Info "[monitor] docker 無応答が継続中（通知済み）。"
    }
    return
}
# docker が復活した
if ($down.Contains('__docker__')) {
    [void]$down.Remove('__docker__')
    $upNotify.Add("Docker(Rancher) が復旧")
}

# --- 現在のコンテナ状態をパース --------------------------------------------
$current = @{}   # name -> @{ state=..; status=.. }
foreach ($line in @($raw)) {
    if (-not $line) { continue }
    $cols = ([string]$line) -split '`t'
    if ($cols.Count -lt 3) { continue }
    $name = $cols[0].Trim()
    if (-not $name) { continue }
    $current[$name] = @{ state = $cols[1].Trim(); status = $cols[2].Trim() }
}

# running かつ unhealthy でない = 正常。学習対象に加える
function Test-Healthy($info) {
    if (-not $info) { return $false }
    if ($info.state -ne 'running') { return $false }
    if ($info.status -match '\(unhealthy\)') { return $false }
    return $true
}
# 問題あり = 停止/再起動ループ/異常
function Test-Problem($info) {
    if (-not $info) { return $true }                              # 完全消失
    if ($info.state -in @('exited','dead','restarting')) { return $true }
    if ($info.status -match '\(unhealthy\)') { return $true }
    return $false
}

# 現在 running なものを学習
foreach ($name in $current.Keys) {
    if (Test-Healthy $current[$name]) { [void]$known.Add($name) }
}

# --- 学習済み各コンテナを判定 ----------------------------------------------
foreach ($name in @($known)) {
    $info = $current[$name]
    $isProblem = Test-Problem $info
    if ($isProblem -and -not $down.Contains($name)) {
        [void]$down.Add($name)
        if ($info) { $detail = "$($info.state) ($($info.status))" } else { $detail = "消失（コンテナが存在しない）" }
        $downNotify.Add("$name — $detail")
    } elseif (-not $isProblem -and $down.Contains($name)) {
        [void]$down.Remove($name)
        $upNotify.Add("$name — 復旧")
    }
}

Save-State

# --- まとめて通知（停止・復旧それぞれ1通） ----------------------------------
if ($downNotify.Count -gt 0) {
    $body = "🔴 [$hostName] コンテナの停止/異常を検知`n" + (($downNotify | ForEach-Object { "• $_" }) -join "`n") + "`n時刻: $nowStr"
    Send-Notify $body
    Write-Info "[monitor] 停止検知を通知: $($downNotify.Count) 件"
}
if ($upNotify.Count -gt 0) {
    $body = "🟢 [$hostName] コンテナが復旧`n" + (($upNotify | ForEach-Object { "• $_" }) -join "`n") + "`n時刻: $nowStr"
    Send-Notify $body
    Write-Info "[monitor] 復旧を通知: $($upNotify.Count) 件"
}
if ($downNotify.Count -eq 0 -and $upNotify.Count -eq 0) {
    Write-Info "[monitor] 変化なし（監視中 $($known.Count) 件 / 異常 $($down.Count) 件）。"
}
