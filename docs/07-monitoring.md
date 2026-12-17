# 07. コンテナ監視・通知と、マウント起因の起動ループ対策

Rancher(dockerd) 上のコンテナが停止/異常になったら Webhook（Discord / Slack）で通知する仕組みと、
2026-12-17 に起きた「F: マウント未伝播による immich_server 再起動ループ」の原因・復旧・再発防止をまとめる。

## 1. 監視・通知（本システムに限らず全コンテナ）

一度でも Running になったコンテナを**自動学習**し、停止/異常になったら通知する。
immich 以外のコンテナも自動でカバーする。

### 使い方

```powershell
# 1) .env に通知先 Webhook を設定（Discord か Slack の Incoming Webhook URL）
#    MONITOR_WEBHOOK_URL=https://discord.com/api/webhooks/...
# 2) まず通知テスト
.\scripts\monitor-containers.ps1 -Test
# 3) 5分間隔のタスクに登録（管理者 PowerShell）
.\scripts\register-monitor-task.ps1
```

### 仕様

- **検知する状態**: `exited` / `dead` / `restarting`（ループ）/ `unhealthy` / コンテナの完全消失、
  および `dockerd(Rancher)` 自体の無応答。
- **通知は状態変化時だけ**。同じ停止を毎回鳴らさない。復旧したら「🟢 復旧」も送る。
- **自動学習**: running かつ healthy になったコンテナを学習対象に追加。状態は
  `C:\immich\monitor\state.json` に保存（`.env` の `MONITOR_STATE_DIR` で変更可）。
  意図的に `docker rm` したコンテナは「消失」として一度通知されるので、不要なら
  この state.json を削除して学習し直す。
  > 保管先は**リポジトリ内や F:(RAID) に置かない**。監視は F: が落ちた時こそ動く必要があるため、
  > 常時マウントの内蔵SSD（DB/バックアップと同じ `C:\immich` 配下）に置くのが既定。
- Discord / Slack は payload に `content` と `text` の両方を入れて自動両対応。

> 補足: Rancher の Kubernetes を有効にしていると `k8s_...` コンテナが多数現れる。
> Kubernetes を使っていないなら Rancher Desktop の設定で**無効化**しておくと監視も軽くなる
> （[docs/06](06-rancher-desktop.md) 参照）。

## 2. 障害事例（2026-12-17）: immich_server 再起動ループ

### 症状
`immich_server` が終了コード 1 で約60秒ごとに無限再起動。Web が開けない。

### ログ（直接原因）
```
ERROR [StorageService] Failed to read (/usr/src/app/upload/encoded-video/.immich): ENOENT
microservices worker exited with code 1  →  Killing api process
```
immich は起動時にストレージ整合性チェック（folder-check）を行い、各メディアフォルダ
（thumbs/upload/backups/library/profile/encoded-video）に置かれた `.immich` マーカーを読む。
読めないと**データ消失防止のため起動を拒否して落ちる**。`restart: always` なので落ち続ける。

### 真因: F: マウントが dockerd からだけ空に見えていた
同じパスを3つの視点で見ると食い違っていた。

| 視点 | `uploads/encoded-video/.immich` |
|---|---|
| Windows ホスト（F: 直接） | ✅ 存在（データ無傷） |
| rancher-desktop ログインシェル（`/mnt/f`） | ✅ 存在（9p で正常マウント） |
| **dockerd / コンテナ（bind `/mnt/f/...`）** | ❌ **空ディレクトリ**（空の器を掴んでいた） |

→ **dockerd のマウント名前空間に F: の 9p マウントが伝播しておらず、空のプレースホルダを掴んでいた。**
`C:` / `D:` は dockerd からも見えるのに `F:` だけ空、という状態だった。

### なぜ起きたか
F: は **RAID1 の固定ドライブ**。PC 再起動時に **RAID アレイのオンライン化が WSL/dockerd の起動より遅れ**、
dockerd が中身の無い `/mnt/f` を掴んだまま起動。immich は `restart: always` で未準備マウントに起動を試みた。
**この状態は restart: always では自己回復しない**（新しいコンテナも同じ空マウントを見るため）。
WSL/dockerd を貼り直すまで直らない。

> [docs/05](05-update.md) の「Postgres リカバリ(57P03)」とは**別原因**。あちらは待てば直る、こちらは待っても直らない。

### 復旧手順（データは無傷。マウントを見せ直すだけ）
```powershell
docker compose down                 # 再起動ループを止め、DBを安全に停止
wsl --shutdown                      # 全WSLを停止（マウントを貼り直す。Ubuntu等も一旦停止）
# Rancher がバックエンドを自動再起動しない場合は rdctl で冷間起動:
& "$env:ProgramFiles\Rancher Desktop\resources\resources\win32\bin\rdctl.exe" shutdown
& "$env:ProgramFiles\Rancher Desktop\resources\resources\win32\bin\rdctl.exe" start --application.start-in-background
# dockerd 復帰後、dockerd 側からマウントが見えることを検証（空でないこと）:
docker run --rm -v /mnt/f/immich/uploads:/u alpine ls -la /u/encoded-video/.immich
docker compose up -d
docker compose ps                   # 全サービス healthy を確認
```

> ⚠️ `.immich` マーカーを `touch` で作る対処は**絶対にしない**。空マウント側に書き込むことになり、
> immich が「ライブラリが空」と誤認してメタデータを失う危険がある。マーカーは immich に任せる。

## 3. 再発防止

### (A) マウント検証つきの安全起動 — `start-immich.ps1`
Rancher の素の自動起動に任せず、**マウントが整ってから**起動する。
`docker compose up` の前に、ドライブ出現待ち → dockerd 応答確認 → **dockerd 側から `.immich`
マーカーが見えるか実測**し、見えなければ Rancher を貼り直す。それでも空なら**起動せず通知**する
（空マウントには絶対 up しない）。

```powershell
.\scripts\start-immich.ps1              # 手動起動はこれを使う
.\scripts\register-startup-task.ps1     # ログオン1分後に自動実行（管理者 PowerShell）
```

### (B) 監視で早期検知
万一また起動ループに入っても、`monitor-containers.ps1`（§1）が `restarting` を検知して通知する。

### (C) 設定・運用面
- **RAID を OS 起動時に確実にオンライン**にする（ドライバ/省電力でのスピンダウン・遅延接続を避ける）。
- 可能なら将来、頻繁に使うデータを**常時マウントの内蔵ディスク**へ寄せる（[docs/06](06-rancher-desktop.md) の DB 移行検討と同じ論点）。
- `IMMICH_IGNORE_MOUNT_CHECK_ERRORS=true` は**使わない**。整合性ガードを無効化するだけで、
  今回まさにデータを守ったチェックを殺すことになる。
