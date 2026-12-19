<p align="center">
  <img src="app/assets/dropdrawer-icon.png" alt="DropDrawer のアプリアイコン" width="112" />
</p>

<h1 align="center">DropDrawer</h1>

<p align="center"><strong>画面端のドロワーにファイルを入れて、別のデバイスで取り出せます。</strong></p>

<p align="center">
  <a href="README.md">English</a> |
  <a href="README.zh-CN.md">简体中文</a> |
  <a href="README.zh-TW.md">繁體中文</a> |
  日本語 |
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/v/release/StackTao/DropDrawer?include_prereleases&amp;display_name=tag&amp;sort=semver" alt="最新リリース" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml/badge.svg?branch=main" alt="Windows のビルド状況" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml/badge.svg?branch=main" alt="Android のビルド状況" /></a>
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/downloads/StackTao/DropDrawer/total" alt="リリースの総ダウンロード数" /></a>
  <a href="https://github.com/StackTao/DropDrawer/stargazers"><img src="https://img.shields.io/github/stars/StackTao/DropDrawer?style=flat&amp;logo=github" alt="GitHub スター数" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT ライセンス" /></a>
</p>

<p align="center">
  <a href="#操作デモ">操作デモ</a> ·
  <a href="https://github.com/StackTao/DropDrawer/releases">ダウンロード</a> ·
  <a href="#クライアントのインストール">インストール</a> ·
  <a href="#サーバーをセルフホストする">セルフホスト</a> ·
  <a href="docs/ARCHITECTURE.md">アーキテクチャ（中国語）</a> ·
  <a href="https://github.com/StackTao/DropDrawer/issues">問題の報告</a> ·
  <a href="LICENSE">MIT License</a>
</p>

DropDrawer は、ファイルを転送・一時保管できるセルフホスト対応のクロスプラットフォームアプリです。デスクトップ版では画面端のドロワーを使い、モバイル版でもファイル、写真、テキストを送受信できます。両方のデバイスがオンラインのときは、まず P2P の直接接続を試みます。送信元がオフラインでも、設定したストレージにキャッシュ済みのファイルは取得できます。ブラウザーでダウンロードできる共有リンクも作成できます。

## 操作デモ

**ドラッグしてアップロード.** Finder からファイルを画面端に向かってドラッグします。ドロワーが開いたら、強調表示された領域にドロップしてください。クラウドキャッシュが有効なら、アップロード後に別のデバイスでも取得できます。

![Finder からファイルを画面端のドロワーにドラッグしてアップロードする様子](docs/images/macos-drag-upload.gif)

**別のデバイスで受け取る.** 同じアカウントでログインし、同期されたファイルの横にあるダウンロードボタンを押します。GIF では、保存したファイルが受信側の Finder フォルダに表示されます。

![受信側の DropDrawer で同期されたファイルをダウンロードし、Finder に表示する様子](docs/images/macos-receive-download.gif)

<details>
<summary>デスクトップ版の手順を画像で見る</summary>

1. ファイルをドラッグすると、画面端にガイドが表示されます。

   ![ファイルをドラッグすると、画面端にガイドが表示されます。](docs/images/macos-drag-hint.png)

2. ドロワーが開き、ドロップ先が強調表示されます。

   ![ドロワーが開き、ドロップ先が強調表示されます。](docs/images/macos-drop-target.png)

3. アップロードが完了すると、ファイルがドロワーに追加されます。

   ![アップロードが完了すると、ファイルがドロワーに追加されます。](docs/images/macos-upload-complete.png)

4. ダウンロードしたファイルが受信側のフォルダに表示されます。

   ![ダウンロードしたファイルが受信側のフォルダに表示されます。](docs/images/macos-download-complete.png)

**展開したデスクトップ版ドロワー**

<p align="center">
  <img src="docs/images/macos-drawer.png" alt="macOS で開いた DropDrawer のドロワーに、同期された画像、PDF、テキストが表示されている" width="368" />
</p>

</details>

### iPhone 版

ファイルや写真をすぐに選択したり、クリップボードから貼り付けたりできます。その下には、ダウンロードや共有ができる同期済みの項目が並びます。

<p align="center">
  <img src="docs/images/ios-drawer.png" alt="iPhone 版 DropDrawer のファイル選択、写真選択、貼り付けボタンと同期済みの項目" width="280" />
</p>

## 主な機能

- **画面端のドロワー**。macOS と Windows では、ファイルをドラッグして出し入れしたり、ドロワーを別のディスプレイに移したりできます。グローバルショートカット、クリップボードからの貼り付け、画像プレビューに対応し、通常のウィンドウにも切り替えられます。
- **モバイルでの送受信**。Android と iOS では、ファイルや写真の選択、貼り付け、システムの共有機能による送信、画像の写真ライブラリへの保存ができます。Android では共有メニューから、iOS では「DropDrawer で開く」からファイルを取り込めます。
- **P2P を優先**。iroh QUIC を使用し、LAN またはインターネット経由で直接接続を試みます。必要な場合は暗号化リレーを使用します。中断した転送の再開、BLAKE3 による整合性チェック、受信完了通知、両端末からのキャンセルに対応しています。
- **セルフホストとオフライン時の取得**。Rust 製のサーバーがアカウント、デバイスのオンライン状態、ドロワーの同期を管理します。Google Drive、Quark Drive、Baidu Netdisk、S3 互換ストレージ（Cloudflare R2 を含む）、WebDAV、サーバーのローカルディスクを利用できます。
- **リンクで共有**。ファイルを単体で共有したり、複数まとめてダウンロードできるようにしたりできます。受信者はブラウザーからダウンロードできます。パスコード、有効期限、ダウンロード回数の上限を設定でき、リンクはいつでも無効化できます。管理者は管理コンソールの「ファイルプレビュー」で、プレビューする形式とサイズ上限を選べます。既定では PDF、画像（SVG、TIFF、HEIC を含む）、Office 文書、テキストとソースコード、Markdown、CSV、JSON、動画と音声、ZIP アーカイブをプレビューできます。新規インストールでは HTML、EPUB、3D モデル、フォントは既定で無効です。管理者が個別に有効にできます。 外部ビューアーへの原本の提供には確認が必要です。分割読み込みはストレージによって異なります。同じページの全ファイルを 2 時間、1 回分の利用枠でプレビュー・ダウンロードできます。回数制限がある場合はテキストの表示も対象です。再読み込みすると再認証が必要です。HTML の実行には[独立したプレビューサイト](docs/CONFIGURATION.md#交互网页预览)を設定してください。

## クライアントのインストール

| プラットフォーム | インストーラーまたはビルド方法 |
| --- | --- |
| macOS（Apple silicon） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-arm64.dmg) |
| macOS（Intel x64） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-x64.dmg) |
| Windows（x64） | [Setup.exe](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Windows-x64-Setup.exe) |
| Linux（x64、プレビュー） | [AppImage](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.AppImage) · [tar.gz](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.tar.gz) (`./install.sh`) |
| Android | [ARM64 APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-arm64.apk) · [Universal APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-universal.apk) |
| iOS 16.2+ | [IPA](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-iOS-native-arm64-unsigned.ipa) (署名してからインストール) · [iOS ローカルテスト](docs/IOS_PRIVATE.md) |

Wayland では設定からショートカットを有効にしてシステムの許可を与えます。許可がない場合はウィンドウ内でのみ有効です。画面端のドロワーには X11 または XWayland が必要です。

M シリーズは Apple Silicon、Intel 搭載 Mac は x64 を選択してください。AI ファイル送信を含む全機能の利用には macOS 14 以降を推奨します。

Windows と Linux で v0.1.26 以前から更新する場合は、[公式ダウンロードページ](https://drop.stacktao.cn/#download)から更新用公開鍵を含む版を手動でインストールしてください。以降は署名付きの更新をアプリ内でインストールできます。

### CLI と Skill を一行でインストール

デスクトップ版にログイン済みなら、環境設定で AI ファイル送信を有効にすると現在のアカウントを使えます。単独で使う場合は、次のコマンドを AI に実行してもらうか、ターミナルで実行してください。x64 と ARM64 に対応し、Python や Node.js の追加インストールは不要です。

**[Skill の導入手順とツール別コマンド](https://drop.stacktao.cn/?lang=en#ai-install)** · Codex / Claude Code / Cursor / Gemini CLI / OpenCode / GitHub Copilot

v0.1.23 以降、デスクトップ版と CLI は既存の設定先を検出し、共有先の `~/.agents/skills` にもインストールします。対象を限定する場合はガイドで選択してください。ツールを追加したらアプリを再起動するか再インストールしてください。Linux では `unzip` または `bsdtar` が必要です。

macOS / Linux

```sh
bash -o pipefail -c 'curl -fsSL https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.sh | sh'
```

Windows PowerShell

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.ps1)))
```

インストーラーが表示するコマンドでログインし、新しい AI チャットで「build/report.pdf を自分のドロワーに送って」と頼んでください。同じアカウントのスマートフォンや別のパソコンでダウンロードできます。

### はじめての転送

同じネットワーク内ではログインせずに近くのデバイスに送れます。受信側で検出を許可し、受信を承認してください。

1. 既定のサービスか、両方から接続できる自前のサーバーを選びます。
2. 両方で同じアカウントにログインします。自前のサーバーでは同じアドレスを入力します。
3. デスクトップではドロワーにファイルをドラッグし、モバイルではファイルを選択します。もう一方のデバイスでドロワーを開いてダウンロードします。

送信元がオフラインの間にもファイルをダウンロードするには、クラウドキャッシュを有効にし、選択したストレージへのアップロードが完了していることを確認してください。

## サーバーをセルフホストする

リポジトリのルートで Docker Compose または Cargo を実行します。Docker Compose ではデータは既定で `deploy/data/server` に保存されます。サーバーを直接実行する場合は `./data` を使用します。

```bash
cp -n .env.example .env
docker compose --env-file .env -f deploy/docker-compose.yml up -d --build

curl -fsS http://localhost:8080/health
```

ローカル開発には `cargo run --bin dropdrawer-server` も使えます。同じ LAN 上にある別のデバイスでは、`http://192.168.1.10:8080` のように、サーバーを実行しているホストのアドレスを入力します。

`DROPDRAWER_JWT_SECRET` を設定しない場合、サーバーは初回起動時にランダムなシークレットを生成し、データベースと同じ場所の `jwt_secret` に保存します。十分に長いランダムな値を自分で設定することもできます。必要なアカウントをすべて作成したら、`DROPDRAWER_ALLOW_REGISTRATION=false` を設定して新規登録を停止してください。本番環境では、WebSocket のアップグレードに対応する HTTPS リバースプロキシも必要です。大きなファイルを転送する場合はプロキシのバッファリングを無効にし、アップロードサイズの上限を環境に合わせて調整してください。共有リンクを受け取った人も、サーバーにアクセスできる必要があります。[本番用 Compose テンプレート](deploy/compose.baota.yml) · [アーキテクチャ（中国語）](docs/ARCHITECTURE.md)

[Google ログインの設定ガイド](docs/GOOGLE_SIGN_IN.md)に沿って Google ログインを有効にできます。各端末で同じ Google アカウントを使うと、同じドロワーにアクセスできます。

### 管理コンソール

`DROPDRAWER_ADMIN_ENABLED=true` を設定して管理者アカウントを作成し、サーバーの `/admin` を開くと、ユーザー、ストレージ、ログイン、保存期間、共有ポリシーを管理できます。管理者アカウント、Google ログイン、Turnstile、SMTP、ストレージ容量、リバースプロキシの設定は[サーバー環境変数（中国語）](docs/CONFIGURATION.md)を参照してください。「ファイルプレビュー」では、kkFileView、OnlyOffice Docs、Collabora Online などの WOPI サービスや URL テンプレートも利用できます。詳しくは[共有ページのプレビュー（中国語）](docs/ARCHITECTURE.md#分享页预览)を参照してください。

## ソースからビルド

Rust と Flutter の安定版を用意してください。macOS と iOS のビルドには Xcode が必要です。Windows と Android は、上記の GitHub Actions ワークフローを利用できます。

### macOS

```bash
./scripts/build_macos_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter run -d macos)
```

`./scripts/build_macos_release.sh` で DMG を作成できます。`--install` を付けると、「アプリケーション」内の DropDrawer を更新します。グローバルショートカットを使う場合は、必要に応じて「アクセシビリティ」と「入力監視」の権限を許可してください。

### iOS

```bash
./scripts/build_ios_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter build ios --simulator --no-codesign)
```

実機で動作を確認するには、Xcode で `app/ios/Runner.xcworkspace` を開き、署名を設定してから実行します。

## プロジェクト構成とコントリビュート

| パス | 内容 |
| --- | --- |
| [app](app) | Flutter クライアントと macOS、Windows、iOS、Android のネイティブ連携 |
| [crates/server](crates/server) | Axum、SQLite、WebSocket、ストレージアダプター、共有リンクからのダウンロード |
| [crates/p2p-core](crates/p2p-core) | iroh QUIC 転送エンジンとネイティブ FFI |
| [crates/protocol](crates/protocol) · [crates/p2p-cli](crates/p2p-cli) | 共通プロトコルと P2P デバッグツール |
| [deploy](deploy) · [scripts](scripts) | コンテナデプロイ、インストーラー、各プラットフォームのビルドスクリプト |

バグ報告や機能の提案は [GitHub Issues](https://github.com/StackTao/DropDrawer/issues) へお願いします。バグ報告にはプラットフォーム、バージョン、再現手順を記載してください。コードを提出する前に、[開発ガイド（中国語）](AGENTS.md)に沿って関連するチェックを実行してください。

```bash
cargo test --workspace
(cd app && flutter analyze && flutter test)
```

P2P の動作だけを確認するには、`cargo run --bin dropdrawer-p2p-cli -- seed ./sample.zip` で転送チケットを発行し、受信側で `cargo run --bin dropdrawer-p2p-cli -- pull '<TICKET_JSON>' <TOKEN> ./received.zip` を実行してください。

コミュニティでの交流には [LINUX DO](https://linux.do/) をご利用ください。

## スター数の推移

<a href="https://www.star-history.com/?repos=StackTao%2FDropDrawer&amp;type=date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date&amp;theme=dark" />
    <img src="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date" alt="スター数の推移" />
  </picture>
</a>

## ライセンス

DropDrawer は [MIT License](LICENSE) のもとで配布されています。
