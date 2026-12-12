# 06. Docker Desktop から Rancher Desktop への移行

Docker Desktop は **従業員250人超 または 年商1,000万ドル超の企業での業務利用**に有償サブスクリプションが必要。
サービス数（コンテナ数）は課金区分に関係なく、抵触するとすれば「商用利用 × 企業規模」の軸。
これを回避するため、オープンソース・無料の **Rancher Desktop** に移行する手順をまとめる。

> **OrbStack は macOS / Linux 専用で Windows では動かない。** Windows での Docker Desktop 代替は
> Rancher Desktop / Podman Desktop / WSL2 直 Docker Engine のいずれか。本書は Rancher Desktop を採る。

この構成の compose（`docker-compose.yml`）とスクリプト（`scripts\*.ps1`）は
`docker` / `docker compose`（v2）しか使っていないため、**Rancher Desktop を dockerd バックエンドで動かせば YAML もスクリプトも書き換え不要**で動く。

## 移行前チェック（必須）

1. 自社の企業規模が Docker Desktop の有償区分に該当するかを確認する（該当するなら移行またはライセンス購入が必要）。
2. **DB ダンプを取る**（安全網）。これさえあれば最悪やり直せる。
   ```powershell
   cd <repoのパス>\immich-base
   .\scripts\backup-db.ps1
   ```
3. 写真実体（`UPLOAD_LOCATION` / `EXTERNAL_LIBRARY`）と DB データ（`DB_DATA_LOCATION`）は
   Windows ディスク上の bind mount なので移行で消えないが、大型作業前なのでコピーも最新化しておくと安心。

## 手順

### ① Docker Desktop を停止

```powershell
cd <repoのパス>\immich-base
docker compose down          # immich を停止（-v は付けない。named volume を消さない）
```

その後、**Docker Desktop を終了（またはアンインストール）する。**

> Rancher Desktop と Docker Desktop を**同時起動しない**こと。
> 両方が `docker` CLI / context / WSL を奪い合って競合する。

### ② Rancher Desktop をインストール・設定

[Rancher Desktop](https://rancherdesktop.io/) をインストールし、初回設定で必ず以下を選ぶ。

| 設定 | 値 | 理由 |
|---|---|---|
| **Container Engine** | **`dockerd (moby)`** | `containerd` だと `docker compose` が使えず全スクリプトが動かない |
| **WSL Integration** | 有効 | `docker` CLI を Windows / WSL から使うため |
| **Kubernetes** | 無効でよい | immich に不要。メモリ節約 |

### ③ docker の接続先（コンテキスト）を Rancher に切り替える ★重要

Windows には GUI の「Path management」設定は無い（あれは macOS/Linux 用）。
Rancher Desktop は moby エンジンを **名前付きパイプ `\\.\pipe\docker_engine`** で公開し、
これは **`default` コンテキスト**が指している。一方 `docker` CLI は Docker Desktop を使っていた名残で
`desktop-linux` コンテキストに固定されたままになりがち。これが「Docker Desktop を止めると
`open //./pipe/dockerDesktopLinuxEngine: ... cannot find the file` で失敗する」原因。

```powershell
docker context ls                       # desktop-linux に * が付いていたらそれが原因
docker context use default              # Rancher が公開するパイプに切り替え（設定は保存される）
docker version --format '{{.Server.Version}}'   # 29.x 等が返ればRancherのdockerdに繋がった
docker ps                               # エラーなく一覧が返ればOK
```

> `.rd\bin` の PATH 追加や GUI 設定は不要。コンテキスト切り替えだけで繋がる。
> Docker Desktop を再起動すると `docker_engine` パイプを奪い合うため、Docker Desktop は
> 自動起動 OFF（Settings → General）かアンインストールしておくこと。

### ④ 起動して確認

```powershell
cd <repoのパス>\immich-base
docker compose up -d
docker compose ps            # 全サービスが healthy / running か
```

> Rancher のエンジンはイメージキャッシュが空なので、初回は全イメージを再プルする（数分）。
> Postgres は既存データをマウントするため `initdb` は走らない。
> `docker compose logs database` に `database system is ready to accept connections` が出て、
> `initdb` 系のログが無ければ既存 DB を正しく読めている。

## データがどう移るか

| 対象 | .env の値（例） | 実体 | 移行時の挙動 |
|---|---|---|---|
| アップロード | `UPLOAD_LOCATION=F:/immich/uploads` | Windows bind mount | **自動で引き継がれる**（同じパスを読む） |
| 外部ライブラリ | `EXTERNAL_LIBRARY=F:/immich/externals` | Windows bind mount | 同上 |
| Postgres データ | `DB_DATA_LOCATION=C:/immich/postgres` | Windows bind mount | 同上。ダンプも安全網として確保済み |
| ML モデルキャッシュ | `model-cache`（compose の named volume） | Docker Desktop の VM 内 | **引き継がれない**。ただし再ダウンロードキャッシュなので実害なし（初回だけ再取得） |

`.env` のパス表記（`C:/immich/postgres` 形式）はそのままで動く。compose が `/mnt/c/...` へ変換する。

## 移行後の確認

```powershell
docker compose ps                       # 全サービスが healthy / running か
docker compose logs -f immich-server    # エラーが出ていないか（Ctrl+C で抜ける）
```

- Web（`http://localhost:2283`）にログインできるか
- 写真・アルバム・顔が表示されるか（DB データが読めている証拠）
- スマホアプリから接続できるか（Tailscale 経由含む）
- バックアップ／更新スクリプトが動くか
  ```powershell
  .\scripts\backup-db.ps1                # docker exec / cp が通るか
  ```

### 復元リハーサル（強く推奨）

移行直後に、①で取ったダンプから復元できることを**1回確認**してから本運用に戻す。
**一度も戻せていないバックアップはバックアップではない。**

```powershell
.\scripts\restore-db.ps1 -DumpPath C:\immich\backups\immich-db-YYYYMMDD-HHmmss.sql.gz
```

詳細は [docs/03-backup-restore.md](03-backup-restore.md) を参照。

## 既知の注意点

### Postgres を Windows パスに bind mount している件

現状 `DB_DATA_LOCATION` は Windows の NTFS を bind mount している。
「Linux コンテナ → Windows FS」のファイル共有層（Rancher Desktop は WSL 経由）を挟むため、
fsync の信頼性・性能の面で理想的ではない。Docker Desktop で動いていれば Rancher Desktop でも動くが、
**将来的に DB を WSL2 の Linux ネイティブ FS に移す**と性能・堅牢性が大きく向上する。
ただし `.env` のパス設計と移行手順が変わる別作業なので、まずは現状維持で移行→動作確認を優先する。

### 起動直後に immich_server が再起動を繰り返す

Postgres のクラッシュリカバリ中に起きる既知の挙動。原因と対処は
[docs/05-update.md](05-update.md) の「再起動直後に immich_server が再起動を繰り返す」を参照。

## ロールバック（Rancher Desktop で問題が出たとき）

bind mount のデータ（写真・DB）はそのまま Windows ディスクに残っているため、
Docker Desktop に戻すのも容易。

```powershell
docker compose down              # Rancher Desktop 側で停止
# Rancher Desktop を終了 → Docker Desktop を起動
docker compose up -d             # 同じ bind mount を読み直す
```

> それでも DB が不整合になった場合のみ、①で取ったダンプを `restore-db.ps1` で戻す。
