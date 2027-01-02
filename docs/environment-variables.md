# Environment Variables

## Rails: `/etc/mitsubachi/rails.env`

| Name | Required | Secret | Example | Purpose | Operation after change |
| --- | --- | --- | --- | --- | --- |
| `RAILS_ENV` | yes | no | `production` | Rails environment | restart API/jobs |
| `RACK_ENV` | yes | no | `production` | Rack environment | restart API/jobs |
| `APP_HOST` | yes | no | `mitsubachi-api.shiosalt.com` | Rails host authorization and URL generation | restart API/jobs |
| `ALLOWED_HOSTS` | yes | no | `mitsubachi-api.shiosalt.com,127.0.0.1,localhost` | Rails Host Authorization allowlist | restart API/jobs |
| `FRONTEND_ORIGIN` | yes | no | `https://mitsubachi.shiosalt.com` | CORS / CSRF origin | restart API/jobs |
| `FRONTEND_URL` | yes | no | `https://mitsubachi.shiosalt.com` | Mail and frontend links | restart API/jobs |
| `SESSION_COOKIE_SECURE` | yes | no | `true` | Secure Cookie | restart API/jobs |
| `DATABASE_URL` | yes | yes | redacted | primary DB | restart API/jobs |
| `DATABASE_CACHE_URL` | yes | yes | redacted | Rails cache DB | restart API/jobs |
| `DATABASE_QUEUE_URL` | yes | yes | redacted | Solid Queue DB | restart API/jobs |
| `DATABASE_CABLE_URL` | yes | yes | redacted | Action Cable DB | restart API/jobs |
| `RAILS_MASTER_KEY` | yes | yes | redacted | credentials decrypt | restart API/jobs |
| `SECRET_KEY_BASE` | yes | yes | redacted | cookies/signing | restart API/jobs |
| `RESEND_API_KEY` | yes | yes | redacted | Rails mail delivery | restart API/jobs |
| `MAIL_FROM` | yes | no | `Mitsubachi <no-reply@shiosalt.com>` | verified sender | restart API/jobs |
| `DISCORD_CLIENT_ID` | no | no | `123456789012345678` | Discord でのログイン。`DISCORD_CLIENT_SECRET` とそろうまで無効 | restart API/jobs |
| `DISCORD_CLIENT_SECRET` | no | yes | redacted | Discord でのログイン | restart API/jobs |
| `VAPID_PUBLIC_KEY` | no | no | base64url 87文字 | プッシュ通知。3つの `VAPID_` がそろうまで無効 | restart API/jobs |
| `VAPID_PRIVATE_KEY` | no | yes | redacted | プッシュ通知の署名 | restart API/jobs |
| `VAPID_SUBJECT` | no | no | `mailto:admin@example.com` | 通知の配信元からの連絡先。`mailto:` か `https:` の URL | restart API/jobs |
| `MEDIA_FFMPEG_PATH` | no | no | `ffmpeg` | 動画 Preview と MP3 の再生専用ファイルの生成に使う FFmpeg。未指定時も `ffmpeg` を PATH から解決 | restart API |
| `MEDIA_PLAYBACK_CACHE_MAX_BYTES` | no | no | `21474836480`（20GiB） | MP3 の再生専用ファイルの合計容量の上限。変換の前に、超える分を最後の再生が古い順に削除し、空かなければ元の MP3 を再生 | restart API/jobs |
| `MEDIA_PLAYBACK_MIN_FREE_BYTES` | no | no | `10737418240`（10GiB） | MP3 の再生専用ファイルを作った後も Preview の disk に残す空き容量。下回るなら変換せず元の MP3 を再生 | restart API/jobs |

`MEDIA_FFMPEG_PATH` は HTTP 入力ではなく、管理者が Rails service の実行環境へ
設定する executable 名または path です。通常の Ubuntu package 配置では未指定の
まま systemd の `/usr/bin` を含む PATH から解決できます。

### Discord でのログイン

`DISCORD_CLIENT_ID` と `DISCORD_CLIENT_SECRET` の両方を設定すると、Discord での新規登録・ログイン・アカウント連携が有効になります。片方でも空なら、画面にボタンを出しません。

1. [Discord Developer Portal](https://discord.com/developers/applications) でアプリケーションを作り、OAuth2 の画面で Client ID と Client Secret を控える
2. 同じ画面の Redirects に `<FRONTEND_URL>/auth/discord/callback` を登録する。本番は `https://mitsubachi.shiosalt.com/auth/discord/callback` で、完全に一致する必要がある
3. Public Client は無効のままにする（サーバーがシークレットを持つ Confidential Client のため）。Bot の追加や、`identify` 以外の権限は要らない
4. `sudoedit /etc/mitsubachi/rails.env` で2つの値を設定し、API と jobs を再起動する

既存の `rails.env` は `install` でも上書きされないので、変数は手で追加します。Client Secret はほかの秘密値と同じく `rails.env`（`root:deploy 0640`）だけに置き、`frontend.env`・`config.yml`・Git・チャットには書きません。漏れたときは Developer Portal の Reset Secret で作り直し、手順4をやり直します。

X でのログインは廃止しました。`rails.env` に `X_TWITTER_CLIENT_ID` と `X_TWITTER_CLIENT_SECRET` が残っていれば行ごと削除し、X の開発者画面でもアプリの認証情報を失効させてください。

### プッシュ通知

`VAPID_PUBLIC_KEY`、`VAPID_PRIVATE_KEY`、`VAPID_SUBJECT` の3つを設定すると、利用者は「ユーザー情報」の画面で、AI素材整理の完了通知を端末ごとに有効にできます。1つでも空なら、画面に設定を出しません。

1. 鍵の組を環境ごとに1つ作る。開発用と本番用で同じ鍵を使わない
   - 開発環境: Rails のリポジトリで `bin/rails runner 'puts PushNotifications::Vapid.generate'`
   - 本番環境: 配備済みの release のディレクトリで、`rails.env` を読み込んで同じコマンドを実行する。秘密鍵が表示されるので、端末の記録やチャットに残さない
2. `sudoedit /etc/mitsubachi/rails.env` で3つの値を設定し、API と jobs を再起動する
3. サーバーから次の宛先へ HTTPS（443）で出られることを確かめる: `fcm.googleapis.com`、`*.push.services.mozilla.com`、`web.push.apple.com`、`*.notify.windows.com`

元に戻すときは、3つの値を空にして API と jobs を再起動します。登録済みの端末の記録は残り、同じ鍵を設定し直すと再び届きます。鍵を替えると、それまでの登録には送れなくなり、各利用者が次に画面を開いたときに新しい鍵で登録し直します。

## Frontend: `/etc/mitsubachi/frontend.env`

| Name | Required | Secret | Example | Purpose | Operation after change |
| --- | --- | --- | --- | --- | --- |
| `VITE_API_BASE_URL` | yes | no | `https://mitsubachi-api.shiosalt.com` | Vite build-time API base URL | rebuild frontend |

`frontend.env` is managed as `root:deploy 0640`. `VITE_` variables are embedded in browser assets. Do not put `RESEND_API_KEY`, `DISCORD_CLIENT_SECRET`, `VAPID_PRIVATE_KEY`, DB passwords, Rails master key, SMTP password, signing keys, certificate private keys, or ACME credentials into frontend env.

Production:

```env
VITE_API_BASE_URL=https://mitsubachi-api.shiosalt.com
```

LAN verification:

```env
VITE_API_BASE_URL=http://192.168.10.151
```

After changing this value, rebuild only the frontend:

```bash
sudo mitsubachi-infra config show
sudo mitsubachi-infra deploy frontend --ref main
```

## HTTPS config: `/etc/mitsubachi/config.yml`

HTTPS の公開 host は Rails/frontend env ではなく infra config で管理します。frontend と Rails API は別 host です。

```yaml
deployment_mode: public

https:
  frontend_host: mitsubachi.shiosalt.com
  api_host: mitsubachi-api.shiosalt.com
  email: admin@example.com
  challenge: http-01
  acme_webroot: /var/lib/mitsubachi/acme
  enable_hsts: false
```

`https.host` は旧 schema であり拒否されます。`staging` は永続設定ではなく、`mitsubachi-infra https enable --staging` の CLI オプションとしてだけ指定します。証明書秘密鍵や ACME account credential は config/env に保存しません。
