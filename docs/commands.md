# Commands

すべての本番操作は、利用者が本番 Ubuntu へ SSH 接続した後、その本番 Ubuntu 上で実行します。`mitsubachi-infra` が開発 Ubuntu から SSH を自動実行する設計ではありません。

## 実行場所ごとの入口

初回構築前はPATH上のCLIがまだ存在しないため、cloneしたInfraリポジトリで次を実行します。system Ruby、Git、sudoが未導入のUbuntuでは最小bootstrapを使います。

```bash
cd /path/to/mitsubachi-infra
sudo ./scripts/install_local.sh --interactive
```

必要なコマンドが既に揃っている場合や、更新内容を先に確認する場合はリポジトリ版CLIを直接使います。

```bash
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run install
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml install
```

初回install後の日常運用は、`/usr/local/bin`へ導入されたCLIをPATHから実行します。

```bash
sudo mitsubachi-infra <command>
```

`--config`と`--dry-run`はグローバルオプションなので、正規の記載ではcommandより前に置きます。

```bash
sudo mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run deploy frontend --ref main
```

`ruby exe/mitsubachi-infra`、`deploy-backend`、`deploy-frontend`、`rollback-backend`などの旧入口・別名は通常手順では使用しません。互換用スクリプトを使う必要がある障害対応を除き、以降の用途別コマンドを使用してください。

## install / bootstrap

目的: Nginx、Certbot、systemd、UFW、deploy ユーザー、directory、env 雛形を冪等に整備します。

```bash
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run install
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml install --interactive
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml install --interactive --remove-nginx-default-site
```

root 権限が必要な操作は `sudo -n` または root 実行で行います。Git clone、bundle、npm は deploy ユーザーで実行します。

`--remove-nginx-default-site` は `/etc/nginx/sites-enabled/default` が symlink の場合にその symlink だけを外します。`sites-available/default` の原本や他の Nginx 設定は変更しません。Mitsubachi の Nginx 設定は通常 `default_server` を付けません。

## 通常のアプリ更新

backend と frontend を Git repository から取得し、release directory を新規作成して成功時だけ `current` を切り替えます。

```bash
sudo mitsubachi-infra deploy
sudo mitsubachi-infra deploy backend --ref main
sudo mitsubachi-infra deploy frontend --ref main
```

未 push の開発 Ubuntu 作業ツリーは本番へ入りません。本番では設定された Git repository と ref だけを取得します。

`/etc/mitsubachi/frontend.env` の `VITE_API_BASE_URL` を変更した場合は frontend だけを再ビルドできます。

```bash
sudo mitsubachi-infra config show
sudo mitsubachi-infra --dry-run deploy frontend --ref main
sudo mitsubachi-infra deploy frontend --ref main
```

backendとfrontendを別々のrefへ固定し、DBバックアップ、migration、smoke test、release reportを一体で扱う本番リリースには統合リリースを使います。

```bash
sudo mitsubachi-infra --dry-run deploy release --backend-ref <commit-or-tag> --frontend-ref <commit-or-tag>
sudo mitsubachi-infra deploy release --backend-ref <commit-or-tag> --frontend-ref <commit-or-tag>
```

### GitHub Deploymentへの記録

デプロイが成功すると、配置したコミットを各アプリのGitHubリポジトリ（`mitsubachi-ruby`・`mitsubachi-front`・`mitsubachi-go`）へ Deployment（Environment: `production`）として記録します。GitHubのリポジトリ画面の「Deployments」や `production` Environment から、いま本番にあるコミットを確認できます。

| コマンド | 記録対象 |
| --- | --- |
| `deploy` / `deploy release` | backend・frontend（`--go-ref` 指定時や `deploy` の既定ではGoも） |
| `deploy backend` / `deploy-backend` | backend |
| `deploy frontend` / `deploy-frontend` | frontend |
| `deploy audio-worker` | Go |

- 失敗したデプロイ、dry-run、rollbackは記録しません。
- 記録はデプロイ完了後の付帯処理です。GitHub API の失敗やトークン未配置ではデプロイを失敗にせず、`[GITHUB] WARN` を出力して続行します。統合リリースでは結果を `release.json` の `github_deployments` に残します。
- 新しい成功記録が作られると、同じEnvironmentの古い記録はGitHub側で自動的に inactive になります。

#### トークンの準備（初回のみ・リリース用Ubuntu）

GitHubで fine-grained personal access token を作成します。

- Repository access: `mitsubachi-ruby`・`mitsubachi-front`・`mitsubachi-go` のみ
- Repository permissions: `Deployments` を Read and write（他の権限は付けない）

deploy key（読み取り専用）とは別の資格情報です。Contents の書き込み権限は不要で、ブランチやタグへの push はできません。

```bash
sudo install -d -o root -g root -m 0755 /etc/mitsubachi
sudo install -o root -g root -m 0600 /dev/null /etc/mitsubachi/github-deployments-token
sudoedit /etc/mitsubachi/github-deployments-token   # トークン1行だけを書く
sudo stat -c '%U:%G %a' /etc/mitsubachi/github-deployments-token   # root:root 600
```

トークンファイルが group / other から読める場合は使わずにスキップします。記録を止めたい場合は `/etc/mitsubachi/config.yml` で `github_deployments.enabled: false` にします。トークンの有効期限が切れると記録だけが止まるため、期限前に同じ手順で差し替えます。

## rollback

直前の release へ `current` symlink を戻します。backend rollback は DB migration を戻しません。

```bash
sudo mitsubachi-infra --dry-run rollback backend
sudo mitsubachi-infra rollback backend
sudo mitsubachi-infra rollback frontend
```

## AI ワーカーの設定と起動

アプリケーションの本番反映は Infra CLI から実行します。Ruby と Front を含む全サービスの反映は `deploy all`、バージョンを個別指定する場合は `deploy release --backend-ref RUBY_SHA --frontend-ref FRONT_SHA --go-ref GO_SHA` を使います。`deploy backend`、`deploy frontend`、`deploy audio-worker` は個別に反映します。従来の `deploy release` から `--go-ref` を省くと Ruby と Front のみを更新します。

全サービスの反映は Ruby の依存解決・Front と Go のビルドを先に完了させ、次に Ruby・Go の順で DB を更新します。切替後に systemd と Nginx の設定を反映し、サービス状態と既存の本番スモークを検証します。失敗時は直前のアプリと引き継いだ AI ENV に戻し、マイグレーション済みの DB は維持します。初期構築では、Go リポジトリの `go.mod` に対応する Go と FFmpeg を利用できるようにし、既存の [ストレージ設定](media-previews.md) を済ませます。

Cloudflare Workers は独立した配備先です。Gateway の `Deploy Gateway` と `cf-workers` Environment が Worker コード・Cloudflare側のSecretを管理します。Gatewayに変更があるときは、その配備と検証を済ませてから対応するサーバー側のリリースを行います。ただし、Gatewayの新しい失敗コードを扱う版の音声ワーカーを先に配備する必要がある変更では、各PRに記載された順序に従います。

外部AIの利用枠はGatewayの `cf-workers` Environment の Variable `PROVIDER_LIMITS`（プロバイダー・モデルごとのRPM・TPM・RPDなど）で設定し、Gatewayの利用枠台帳が送信前に確保します。金額による上限はありません。値は各プロバイダーで実際に割り当てられている枠を確認して設定します（GeminiはGoogle Cloudプロジェクト単位、Workers AIはアカウント単位で、互いに独立しています）。サーバー側に上限の設定項目はありません。各リポジトリの CI はテストとビルド検証を担当します。

初回だけ Infra のチェックアウトで雛形をコピーし、`sudoedit` で実値を入力します。接続先は Rails と同じプライマリ DB です。DB ロールには Go が管理するテーブルのマイグレーションと実行時の読み書きに必要な権限を付与します。Go が作成する `ai_provider_quota_status` は Rails がシステム管理画面の表示に読み取るため、Rails の DB ロールにも SELECT 権限が必要です（同じロールで運用している場合は追加作業なし）。移行時は既存の `MITSUBACHI_AI_DATABASE_URL` を維持します。値は引用符なしで記入し、DB パスワードの URL 特殊文字はパーセントエンコードします。
`MITSUBACHI_AI_GATEWAY_URL` に本番 Gateway の `https://mitsubachi-ai-gateway.<subdomain>.workers.dev`、
`MITSUBACHI_AI_GATEWAY_TOKEN` に Gateway の Secret と同じ 64 文字の小文字 16 進値を設定します。

```bash
sudo install -o root -g root -m 0600 env/audio-worker.env.example /root/audio-worker.env
sudoedit /root/audio-worker.env
sudo mitsubachi-infra --dry-run deploy audio-worker --go-ref GO_SHA --audio-env-file /root/audio-worker.env
sudo mitsubachi-infra deploy audio-worker --go-ref GO_SHA --audio-env-file /root/audio-worker.env
```

更新する AI ENV を指定すると、Infra は値を表示せず、成功時に `/etc/mitsubachi/audio-worker.env` に `root:root 0600` で反映します。省略時は既存ファイルを使います。Rails と Front の既存管理ファイルも引き継ぎます。Go の単独デプロイは、対応する Ruby と Rails のマイグレーションが適用済みの環境で実行します。Go が管理する DB マイグレーションと内部 Unix socket の疎通は Infra が検証します。Cloudflare の Bearer 認証は自宅回線から確認してください。

最初は検証用の組織・メンバーだけに AI 素材整理を許可し、アップロードから全体補正まで確認します。

### 認証情報の更新と復旧

- Gateway の [本番設定手順](https://github.com/ShioPy0101/mitsubachi-ai-gateway#本番運用) に従い、新しいトークンを準備します。計画的な更新では音声ワーカーを停止し、Gateway の Secret を交換してから、`sudoedit /root/audio-worker.env` でトークンを更新します。dry-run と `ai configure` を実行してからサービスを起動します。漏洩時は Gateway 側で旧トークンを先に失効させます。
- 自宅サーバーのグローバル IPv4・IPv6 アドレスが変わった場合は、Gateway の `GATEWAY_ALLOWED_IPS` を更新して反映します。自宅サーバーから疎通を確認し、古いアドレスを許可リストから削除します。
- 同じ認証方式の直前の設定に戻す場合は、有効なトークンを含む ENV ファイルを `ai configure` で適用し、再起動します。旧方式へ切り戻す場合は、停止中に直前の Go バイナリと対応する旧 Gateway の ENV ファイルをセットで復元してから起動します。復元する配置ファイルは `root:root 0600` とし、失効済みの資格情報は復元先にも使いません。

### 切替と切り戻しの判定

1. 本番相当の検証用DBで旧版のスキーマからGoの追加マイグレーションを適用し、全体補正を実行します。同じDBを旧バイナリでも起動し、既存の取得・完了経路が動作することを確認します。
2. 推論を停止した検証用Gatewayで自宅のIPv4・IPv6から認証を確認します。許可外回線からの拒否、旧トークン失効、新トークンの認証成功も確認します。有効化後はテストジョブで利用枠の使用量と待機・再開を確認します。
3. 切替前は新規ジョブを抑え、実行中の分割・分析・全体補正と予約状態を確認します。音声workerを停止し、新バイナリと `ai configure` で配置した新ENVをセットで反映します。検証用組織のジョブで完了・失敗・監査表示を確認してから受付を再開します。
4. 切り戻し時もworkerを停止し、旧バイナリと対応する旧Gateway・旧ENVをセットで戻します。DBスキーマは維持し、旧バイナリで未処理ジョブを取得できることを確認します。通信断や停止時に推論済みか不明なジョブは、利用量と監査を確認してから個別に再実行します。

新旧Cloudflareアカウントの利用枠台帳は独立しています。確認時は使用するGatewayを一つに絞ります。旧トークンを含む失効済みのENVやGatewayバージョンは復元対象から外します。


## production-check / doctor

production-check は未登録のサーバー ID を初期登録したうえで、本番 service、Nginx、TLS endpoint、Minecraft port 設定を確認します。設定を書き込む可能性があるため root 権限が必要です。doctor はローカル command availability も併せて確認し、識別情報の初期登録は行いません。

```bash
sudo mitsubachi-infra production-check
mitsubachi-infra doctor
mitsubachi-infra doctor frontend
mitsubachi-infra config show
```

既存環境で `server.server_id is required` が出ていた場合、infra の更新後に `sudo mitsubachi-infra production-check` を実行すると初期登録できます。手動の UUID 発行・config 編集は不要です。まだ PATH 上の CLI を更新していない場合は、更新したリポジトリで次を実行できます。この確認処理はサービスを再起動しません。

```bash
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run production-check
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml production-check
```

## https

public mode の HTTPS は Nginx + Certbot で管理します。Certbot が Let's Encrypt 証明書を取得・更新し、Nginx は取得済み証明書で TLS 終端、frontend 静的配信、Rails API reverse proxy、HTTP -> HTTPS redirect、ACME HTTP-01 challenge 配信を行います。

設定キーは frontend/API の2ホストです。旧 `https.host` と永続 `https.staging` は使いません。

```yaml
https:
  frontend_host: mitsubachi.shiosalt.com
  api_host: mitsubachi-api.shiosalt.com
  email: admin@example.com
  challenge: http-01
  acme_webroot: /var/lib/mitsubachi/acme
  enable_hsts: false
```

```bash
sudo mitsubachi-infra https check
sudo mitsubachi-infra https enable --staging
sudo mitsubachi-infra https enable
sudo mitsubachi-infra https renew
sudo mitsubachi-infra https status
sudo mitsubachi-infra https status --json
```

`https enable` は通常 production endpoint を使います。`--staging` を明示した場合だけ Certbot へ `--staging` を渡します。dry-run は subcommand 後にも指定できます。

```bash
sudo mitsubachi-infra https enable --staging --dry-run
sudo mitsubachi-infra https renew --dry-run
```

## mail-test

本番 Rails の Action Mailer 設定を使ってテストメールを送信します。`RESEND_API_KEY` は引数へ渡しません。

```bash
sudo mitsubachi-infra mail-test --to test@example.com
```

## postgres wal-archive

PostgreSQL の WAL アーカイブを外付け HDD へ保存する設定です。PostgreSQL version / cluster は `pg_lsclusters` から自動検出します。稼働中 cluster が複数ある場合は、`/etc/mitsubachi/config.yml` の `postgresql.wal_archive.version` と `cluster` を指定してください。

```yaml
postgresql:
  wal_archive:
    mount_point: /mnt/external-hdd
    root_directory: /mnt/external-hdd/mitsubachi/postgresql
    archive_directory: /mnt/external-hdd/mitsubachi/postgresql/wal-archive
    base_backup_directory: /mnt/external-hdd/mitsubachi/postgresql/base-backups
    scripts_directory: /mnt/external-hdd/mitsubachi/postgresql/scripts
    archive_script: /usr/local/lib/mitsubachi-infra/postgresql/archive-wal
    version:
    cluster:
    archive_timeout: 300s
    base_backup_retention_days: 30
    minimum_base_backups: 2
```

```bash
sudo mitsubachi-infra postgres wal-archive enable
sudo mitsubachi-infra postgres wal-archive enable --verify
sudo mitsubachi-infra postgres wal-archive test
sudo mitsubachi-infra postgres wal-archive status
sudo mitsubachi-infra postgres wal-archive status --json
sudo mitsubachi-infra postgres wal-archive disable
sudo mitsubachi-infra postgres base-backup create
sudo mitsubachi-infra postgres base-backup list
sudo mitsubachi-infra postgres base-backup prune --dry-run
```

`enable` は `/mnt/external-hdd` が mount point であることを確認してから、`postgres:postgres 0700` の保存先、root所有の `/usr/local/lib/mitsubachi-infra/postgresql/archive-wal` を冪等に配置し、`ALTER SYSTEM SET` で `wal_level=replica`、`archive_mode=on`、`archive_command`、`archive_timeout=300s` を設定します。`wal_level` または `archive_mode` が変わる場合は `pg_ctlcluster <version> <cluster> restart` を実行します。

WAL アーカイブだけでは復旧できません。PITR にはベースバックアップが必要です。`base-backup create` は `pg_basebackup --wal-method=stream --manifest-checksums=SHA256` を使い、`.partial` ディレクトリから成功時だけ正式名へ rename します。`prune` は保持対象外のベースバックアップだけを削除し、WAL は自動削除しません。保持中の最古ベースバックアップに必要なWALを誤削除しないためです。

同じ物理ディスクへ保存したバックアップは、DB本体ディスクの故障対策になりません。別ディスク、NAS、またはoffsite backupへ複製してください。

## dry-run

破壊的変更を行わず、予定コマンドを表示します。秘密値は表示しません。

```bash
sudo mitsubachi-infra --dry-run install
sudo mitsubachi-infra --dry-run deploy
```

## Infra自身の更新

アプリの`deploy`はbackend/frontendだけを更新し、Infra CLIやNginx/systemdテンプレートは更新しません。Infra自身は、本番Ubuntu上のclone済みリポジトリを管理ユーザーで更新した後、そのチェックアウトに含まれるCLIから`install`を再実行して反映します。Git操作に`sudo`は付けません。

まずリポジトリと対象branchを確認します。次の`<infra-repository>`と`<branch>`は実際のclone先・リリース対象branchへ置き換えてください。

```bash
cd <infra-repository>
git status --short
git branch --show-current
git remote -v
git rev-parse HEAD
```

未コミット変更が表示された場合は停止し、内容と作成者を確認します。`git pull`、`git reset --hard`、`git clean`で破棄してはいけません。branchが正しいことを確認できた場合だけfast-forwardで取得し、反映対象commitを記録します。

```bash
git pull --ff-only origin <branch>
git rev-parse HEAD
git log -1 --oneline
```

`--ff-only`で失敗した場合は履歴不一致として停止し、自動merge/rebaseを行いません。取得後は、インストール済みの旧CLIではなく、更新したリポジトリの`./bin/mitsubachi-infra`を使う点が重要です。

```bash
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run install
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml install
```

`install`は新しいCLI releaseを`/opt/mitsubachi-infra/releases/`へ作成し、`/opt/mitsubachi-infra/current`と`/usr/local/bin/mitsubachi-infra`をsymlinkで切り替えます。更新元CLIから新CLIへ一度だけ再実行した後、Nginx、systemd、directory、env雛形などを冪等に適用します。開発Ubuntuでのcommit/pushだけでは、この工程は実行されません。

反映後はCLIの実体、生成・配置された設定、serviceを本番Ubuntuで確認します。

```bash
readlink -f /usr/local/bin/mitsubachi-infra
readlink -f /opt/mitsubachi-infra/current
sudo mitsubachi-infra status
sudo mitsubachi-infra production-check
sudo nginx -T
sudo systemctl cat mitsubachi-api.service
sudo systemctl cat mitsubachi-worker.service
sudo systemctl status mitsubachi-api.service mitsubachi-worker.service nginx.service --no-pager
```

### Infra更新のロールバック

適用前のcommit SHAを確認し、そのcommitを通常のGit手順でbranchまたはtagとして取得できる状態にしてから、旧commitのチェックアウトに含まれる`./bin/mitsubachi-infra install`を再実行します。`/opt/mitsubachi-infra/current`を手作業で付け替えるだけでは、既に配置されたNginx/systemd設定を戻せないため、通常のロールバック手段にはしません。

```bash
git status --short
git branch --show-current
git remote -v
git switch <rollback-branch>
git rev-parse HEAD
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml --dry-run install
sudo ./bin/mitsubachi-infra --config /etc/mitsubachi/config.yml install
```

未コミット変更がある場合や、旧commitを指すbranchが用意されていない場合はここで停止します。反映後は上記と同じ`nginx -T`、`systemctl cat`、`status`、`production-check`で確認してください。アプリreleaseのrollbackとDB復元はInfra自身の更新とは別作業です。
