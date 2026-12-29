# Media Preview 運用

Mitsubachi の一覧用 Preview は Original から再生成できる派生キャッシュです。
Original は `/mnt/external-hdd/mitsubachi/files/drive_items`、Preview は
`/mnt/external-hdd/mitsubachi/files/previews` に分離します。Rails が生成と認可を
担当し、画像本体は Nginx の `internal` location から X-Accel-Redirect で配信します。

## Ubuntu 24.04 の手動セットアップ

OS package は deploy / bootstrap script から導入しません。サーバー管理者が
メンテナンス手順として次を手動実行してください。`ffmpeg` package には
`ffprobe` も含まれ、`libvips-tools` は Ruby の `ruby-vips` が利用する libvips
runtime と確認用 `vips` command を導入します。

```bash
sudo apt update
sudo apt install ffmpeg libvips-tools
```

管理者 shell だけでなく、mitsubachi-api の実行 user と同じ `deploy` user から
確認します。systemd unit の PATH には `/usr/bin` が含まれます。

```bash
ffmpeg -version
ffprobe -version
vips --version
sudo -u deploy env PATH=/home/deploy/.rbenv/shims:/home/deploy/.rbenv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ffmpeg -version
sudo -u deploy env PATH=/home/deploy/.rbenv/shims:/home/deploy/.rbenv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ffprobe -version
sudo -u deploy env PATH=/home/deploy/.rbenv/shims:/home/deploy/.rbenv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin vips --version
sudo -u deploy ./scripts/check-media-tools.sh
```

`scripts/check-media-tools.sh` は executable の存在と version 表示だけを行い、
package、設定、filesystem を変更しません。標準外の FFmpeg を使う場合だけ、
`/etc/mitsubachi/rails.env` の運用手順で `MEDIA_FFMPEG_PATH` を設定し API を
再起動します。repository 内の `.env` や credentials は変更しません。

## AI素材管理のデプロイ前確認

AI素材管理は、管理者が2026年12月6日に本番で確認した FFmpeg / FFprobe
`4.4.2-0ubuntu0.22.04.1` を再利用します。Goサービスの実行ユーザーと同じ
PATH・一時ディレクトリ設定で `scripts/check-media-tools.sh --ai-audio` を実行し、
無音の検出、`libmp3lame` でのMP3生成、FFprobeでの読み戻しを確認します。
この確認でパッケージの導入や更新は行いません。

Go が組織の機能フラグを照会する際は、`mitsubachi-ai-internal.service` の
Unix socket `/run/mitsubachi-ai-internal/ruby.sock` を使用します。インストーラーは
専用 unit を配置し、実行サービスの有効化は行いません。Rubyの対応releaseとmigration
を反映してから、管理者が `mitsubachi-ai-internal` グループを準備してGo実行ユーザー
を所属させ、unitを起動します。Rubyのrelease切替後は、このunitも再起動します。

ローカル分割は `mitsubachi-audio-worker.service` が処理します。Goの
`cmd/audio-worker` をビルドし、実行ファイルを
`/opt/mitsubachi-go/current/audio-worker` に配置します。専用の
`mitsubachi-audio` ユーザー・グループを作成し、既存の
`mitsubachi-files` グループ経由で元音声を読み取れることを確認します。
Goには既存ストレージへの書き込みを許可せず、新しいMP3の登録はRubyが行います。
本番の専用ユーザーでメディアツールを確認してから、管理者がこのunitを有効化します。

## Preview cache directory

通常の初期構築では `scripts/bootstrap_ubuntu.sh` が mountpoint を確認した後、
次の directory を冪等に作成します。既存サーバーへ適用する場合は infra の
install/update 手順を実行し、owner/group/mode を確認してください。

```text
/mnt/external-hdd/mitsubachi/files/previews
owner: deploy
group: mitsubachi-files
mode: 2750
```

Rails (`deploy`) は生成のため write、Nginx (`www-data`) は配信のため read のみ
必要です。`mitsubachi-files` group の setgid directory により、atomic rename 後も
Nginx から読める group を維持します。

```bash
sudo -u deploy test -w /mnt/external-hdd/mitsubachi/files/previews
sudo -u www-data test -r /mnt/external-hdd/mitsubachi/files/previews
sudo -u www-data test ! -w /mnt/external-hdd/mitsubachi/files/previews
sudo nginx -t
```

`/internal/previews/` は Nginx の `internal;` location です。外部 URL から直接
取得できず、Rails が login organization または external share の対象 item を
認可した後に返す X-Accel-Redirect でのみ配信されます。

## MP3 の再生専用ファイル

ブラウザの MP3 シークは VBR で数秒ずれるため、Rails は MP3 のプレビュー再生時に
音声を再エンコードせず MP4 へ格納し直したファイル（`playback-v1/*.mp4`）を
item ごとの Preview directory に作ります。Original とほぼ同じ容量を使います。

- 公開 HTTPS の `/internal/previews/` は、`/internal/storage/drive_items/` と同じ
  CORS header を返します。Rails・Front より**先に** Nginx 設定を反映してください。
  未反映でも Front は従来の MP3 再生へ戻りますが、シークのずれは直りません。
- 容量は `mitsubachi-jobs` が1時間ごとに整理します（最後の再生から14日、合計20GBまで）。
  上限は `/etc/mitsubachi/rails.env` の `MEDIA_PLAYBACK_CACHE_MAX_BYTES` で変更できます。
- 派生ファイルなので、手動で削除しても次の再生時に作り直されます。

```bash
sudo find /mnt/external-hdd/mitsubachi/files/previews -path '*/playback-v1/*.mp4' -printf '%s\n' | awk '{s+=$1} END {print s/1e9 " GB"}'
```

## Tool がない場合

FFmpeg や libvips を systemd の必須起動条件にはしていません。未導入でも
Mitsubachi API、download、share、通常 Drive は起動します。libvips がなければ
画像 Preview、FFmpeg がなければ動画 Preview と MP3 の再生専用ファイルの生成 request
だけが失敗し、Frontend は既存の file type icon または元の MP3 の再生へフォールバックします。Rails log には
organization ID、DriveItem ID、generator type と失敗理由が記録されます。
