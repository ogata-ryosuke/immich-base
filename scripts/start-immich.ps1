# immich を「マウントが整ってから」安全に起動する。
# 2026-12-17 の障害（F: RAID の WSL マウントが dockerd に伝播せず、immich が空マウントを掴んで
# 整合性チェックで再起動ループ）の再発防止。詳細は docs/07-monitoring.md。
#
# やること:
#   1. UPLOAD_LOCATION のドライブ(例 F:)が Windows から見えるまで待つ
#   2. dockerd(Rancher) が応答するか確認。ダメなら rdctl start
#   3. ★肝: dockerd 側から UPLOAD_LOCATION の .immich マーカーが見えるか検証（コンテナで実測）
#      見えない=空マウントを掴んでいる → Rancher を貼り直して再検証
#   4. 検証を通ったときだけ docker compose up -d する（空マウントには絶対 up しない）
#
# 使い方:            .\scripts\start-immich.ps1
# ログオン時に自動実行: .\scripts\register-startup-task.ps1

param(
    [int]$MountWaitSec = 180,   # ドライブ出現を待つ最大秒
    [int]$DockerWaitSec = 240,  # dockerd 復帰を待つ最大秒
    [switch]$NoNotify           # 失敗時の Webhook 通知を抑制
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

# --- .env 読み込み ----------------------------------------------------------
$envFile = Join-Path $repoRoot '.env'
if (-not (Test-Path $envFile)) { throw ".env が見つからない: $envFile" }
$envMap = @{}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*#') { return }
    if ($_ -match '^\s*([^=]+?)\s*=\s*(.*)$') { $envMap[$Matches[1]] = $Matches[2].Trim() }
}
$uploadLoc = $envMap['UPLOAD_LOCATION']
if (-not $uploadLoc) { throw ".env に UPLOAD_LOCATION が無い。" }
$webhook = $envMap['MONITOR_WEBHOOK_URL']

# 'F:/immich/uploads' → ドライブ 'F' と WSL パス '/mnt/f/immich/uploads'
function ConvertTo-WslPath([string]$winPath) {
    $p = $winPath -replace '\\', '/'
    if ($p -match '^([A-Za-z]):/(.*)$') {
        return "/mnt/$($Matches[1].ToLower())/$($Matches[2])"
    }
    throw "ドライブレター付きパスでない: $winPath"
}
$driveLetter = ($uploadLoc -replace '\\','/') -replace '^([A-Za-z]):.*$','$1'
$wslUpload   = ConvertTo-WslPath $uploadLoc

$rdctl = Join-Path $env:ProgramFiles 'Rancher Desktop\resources\resources\win32\bin\rdctl.exe'

function Notify([string]$msg) {
    if ($NoNotify -or -not $webhook) { return }
    try {
        $payload = @{ content = $msg; text = $msg } | ConvertTo-Json -Compress
        Invoke-RestMethod -Uri $webhook -Method Post -ContentType 'application/json; charset=utf-8' `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
    } catch { Write-Host "[start] 通知失敗: $($_.Exception.Message)" }
}

function Wait-Dockerd([int]$sec) {
    $deadline = (Get-Date).AddSeconds($sec)
    while ((Get-Date) -lt $deadline) {
        $null = docker version --format '{{.Server.Version}}' 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 4
    }
    return $false
}

# dockerd 側から .immich マーカーが見えるか（空マウントなら false）
function Test-MountVisible {
    # UPLOAD_LOCATION 配下は immich が各サブフォルダに .immich を置く。encoded-video で代表チェック。
    docker run --rm -v "$($wslUpload):/u" alpine test -f /u/encoded-video/.immich 2>$null
    return ($LASTEXITCODE -eq 0)
}

# --- 1. ドライブ出現待ち -----------------------------------------------------
Write-Host "[start] ドライブ $($driveLetter): を待機..."
$deadline = (Get-Date).AddSeconds($MountWaitSec)
while (-not (Test-Path "$($driveLetter):\") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
if (-not (Test-Path "$($driveLetter):\")) {
    Notify "🔴 [$env:COMPUTERNAME] immich 起動中止: ドライブ $($driveLetter): が $MountWaitSec 秒待っても見えない。"
    throw "ドライブ $($driveLetter): が見えない。RAID/接続を確認すること。"
}
Write-Host "[start] ドライブ OK。"

# --- 2. dockerd 確認 ---------------------------------------------------------
if (-not (Wait-Dockerd 10)) {
    Write-Host "[start] dockerd 未応答。rdctl start を試す..."
    if (Test-Path $rdctl) { & $rdctl start --application.start-in-background 2>$null }
    if (-not (Wait-Dockerd $DockerWaitSec)) {
        Notify "🔴 [$env:COMPUTERNAME] immich 起動中止: dockerd(Rancher) が復帰しない。"
        throw "dockerd が応答しない。Rancher Desktop を確認すること。"
    }
}
Write-Host "[start] dockerd OK。"

# --- 3. ★マウント検証（空マウント検出＆自動リペア） -------------------------
if (-not (Test-MountVisible)) {
    Write-Host "[start] 警告: dockerd から UPLOAD_LOCATION が空に見える。Rancher を貼り直す..."
    if (Test-Path $rdctl) {
        & $rdctl shutdown 2>$null
        Start-Sleep -Seconds 5
        & $rdctl start --application.start-in-background 2>$null
        [void](Wait-Dockerd $DockerWaitSec)
    }
    if (-not (Test-MountVisible)) {
        Notify "🔴 [$env:COMPUTERNAME] immich 起動中止: dockerd から $uploadLoc が空に見える（マウント未伝播）。空マウントへの起動は中止した。手動で wsl --shutdown → Rancher 再起動を。"
        throw "マウント検証に失敗。空マウントには起動しない（データ保護）。"
    }
}
Write-Host "[start] マウント検証 OK（.immich マーカーが dockerd から見える）。"

# --- 4. 起動 -----------------------------------------------------------------
Push-Location $repoRoot
try {
    docker compose up -d
    if ($LASTEXITCODE -ne 0) { throw "docker compose up に失敗。" }
} finally { Pop-Location }
Write-Host "[start] immich を起動した。'docker compose ps' で healthy を確認すること。"
