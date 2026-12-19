<p align="center">
  <img src="app/assets/dropdrawer-icon.png" alt="DropDrawer 應用程式圖示" width="112" />
</p>

<h1 align="center">DropDrawer</h1>

<p align="center"><strong>把檔案拖進螢幕邊緣的抽屜，再從另一台裝置取出。</strong></p>

<p align="center">
  <a href="README.md">English</a> |
  <a href="README.zh-CN.md">简体中文</a> |
  繁體中文 |
  <a href="README.ja.md">日本語</a> |
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/v/release/StackTao/DropDrawer?include_prereleases&amp;display_name=tag&amp;sort=semver" alt="最新版本" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml/badge.svg?branch=main" alt="Windows 建置狀態" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml/badge.svg?branch=main" alt="Android 建置狀態" /></a>
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/downloads/StackTao/DropDrawer/total" alt="發行附件下載總量" /></a>
  <a href="https://github.com/StackTao/DropDrawer/stargazers"><img src="https://img.shields.io/github/stars/StackTao/DropDrawer?style=flat&amp;logo=github" alt="GitHub Stars 數量" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT 授權條款" /></a>
</p>

<p align="center">
  <a href="#操作示範">操作示範</a> ·
  <a href="https://github.com/StackTao/DropDrawer/releases">下載安裝套件</a> ·
  <a href="#安裝用戶端">安裝用戶端</a> ·
  <a href="#自行架設伺服器">自行架設伺服器</a> ·
  <a href="docs/ARCHITECTURE.md">架構文件（簡體中文）</a> ·
  <a href="https://github.com/StackTao/DropDrawer/issues">問題回報</a> ·
  <a href="LICENSE">MIT License</a>
</p>

DropDrawer 是一款可自行架設的跨平台檔案傳輸與暫存工具。桌面版在螢幕邊緣提供隨時可開啟的抽屜，行動版也能收發檔案、相片和文字。兩台裝置都在線時，DropDrawer 會優先嘗試 P2P 直連。來源裝置離線時，仍可透過已設定的儲存空間下載快取檔案。你也可以建立分享連結，讓其他人透過瀏覽器下載。

## 操作示範

**拖入並上傳.** 從 Finder 將檔案拖到螢幕邊緣附近。抽屜展開後，在醒目提示區放開。啟用雲端快取時，上傳完成的檔案可在其他裝置取用。

![從 Finder 拖曳檔案，展開貼邊抽屜並放開以上傳](docs/images/macos-drag-upload.gif)

**在另一台裝置取出.** 登入同一個帳號，點選同步檔案旁的下載按鈕。動圖顯示檔案出現在接收裝置的 Finder 資料夾裡。

![接收端從 DropDrawer 下載已同步的檔案，檔案出現在 Finder 中](docs/images/macos-receive-download.gif)

<details>
<summary>展開查看桌面操作截圖</summary>

1. 拖曳檔案時，螢幕邊緣會出現提示。

   ![拖曳檔案時，螢幕邊緣會出現提示。](docs/images/macos-drag-hint.png)

2. 抽屜展開，醒目提示區顯示放開的位置。

   ![抽屜展開，醒目提示區顯示放開的位置。](docs/images/macos-drop-target.png)

3. 上傳完成後，新檔案會出現在抽屜清單。

   ![上傳完成後，新檔案會出現在抽屜清單。](docs/images/macos-upload-complete.png)

4. 下載後，檔案會出現在接收端的資料夾。

   ![下載後，檔案會出現在接收端的資料夾。](docs/images/macos-download-complete.png)

**展開的桌面抽屜**

<p align="center">
  <img src="docs/images/macos-drawer.png" alt="DropDrawer 的 macOS 貼邊抽屜展開後顯示已同步的圖片、PDF 和文字" width="368" />
</p>

</details>

### iPhone 版

可快速選取檔案或相簿照片，也可以從剪貼簿貼上。同步項目顯示在下方，可直接下載或分享。

<p align="center">
  <img src="docs/images/ios-drawer.png" alt="DropDrawer 的 iPhone 抽屜，上方是選取檔案、相簿與貼上按鈕，下方是同步項目" width="280" />
</p>

## 主要功能

- **桌面貼邊抽屜**：在 macOS 和 Windows 上可拖入檔案、拖出至其他應用程式、跨螢幕停靠、使用全域快速鍵與剪貼簿，並預覽圖片。也可切換成一般視窗。
- **行動裝置收發**：Android 和 iOS 支援選取檔案或相片、貼上內容、透過系統分享功能傳送，以及將圖片儲存到相簿。Android 可從系統分享選單匯入，iOS 可透過「用 DropDrawer 開啟」匯入檔案。
- **P2P 優先**：採用 iroh QUIC，優先嘗試區域網路或網際網路直連，必要時使用加密中繼。支援斷點續傳、BLAKE3 完整性驗證、送達回執與雙向取消。
- **自行架設與離線存取**：Rust 伺服器負責帳號、裝置上線狀態和抽屜同步。可搭配 Google Drive、夸克網盤、百度網盤、S3 相容儲存空間（含 Cloudflare R2）、WebDAV 或伺服器本機磁碟。
- **連結分享**：可分享單一檔案，或將多個檔案打包。收件人可在瀏覽器下載。你可以設定提取碼、有效期限與下載次數上限，也能隨時撤銷連結。管理員可在管理主控台的「檔案預覽」選擇可預覽的格式與大小上限；預設可在瀏覽器中預覽 PDF、圖片（含 SVG、TIFF、HEIC）、Office 文件、文字與程式碼、Markdown、CSV、JSON、影音與 ZIP 壓縮檔。新安裝時預設關閉 HTML、EPUB、3D 模型與字型預覽，管理員可逐項開啟。 外部檢視器需經確認才能讀取原件。分段讀取取決於儲存服務。同頁所有檔案共用兩小時授權，預覽與下載只計一次。限次分享顯示文字時也會計次。重新整理後需再次授權。執行 HTML 前請[設定獨立預覽站點](docs/CONFIGURATION.md#交互网页预览)。

## 安裝用戶端

| 平台 | 安裝套件或建置方式 |
| --- | --- |
| macOS（Apple silicon） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-arm64.dmg) |
| macOS（Intel x64） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-x64.dmg) |
| Windows（x64） | [Setup.exe](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Windows-x64-Setup.exe) |
| Linux（x64，預覽） | [AppImage](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.AppImage) · [tar.gz](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.tar.gz) (`./install.sh`) |
| Android | [ARM64 APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-arm64.apk) · [Universal APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-universal.apk) |
| iOS 16.2+ | [IPA](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-iOS-native-arm64-unsigned.ipa) (請自行簽署後安裝) · [iOS 本機測試](docs/IOS_PRIVATE.md) |

Wayland 的全域快速鍵需在偏好設定中開啟並經系統授權，無法使用時僅在視窗內生效。貼邊抽屜仍需 X11 或 XWayland。

M 系列請選 Apple Silicon，Intel 處理器請選 x64。若要使用 AI 檔案投遞等完整功能，建議使用 macOS 14 或更新版本。

Windows 與 Linux 使用者從 v0.1.26 或更早版本升級時，請先從[官網下載頁](https://drop.stacktao.cn/#download)手動安裝內含更新公鑰的版本。之後即可在應用程式內安裝已簽署的更新。

### 一行安裝 CLI 和 Skill

已登入桌面版時，可在偏好設定啟用 AI 檔案傳送並使用目前帳號。獨立使用時，請將下方指令交給 AI 執行，或自行在終端機執行。支援 x64 與 ARM64，無需另外安裝 Python 或 Node.js。

**[Skill 安裝教學與各工具指令](https://drop.stacktao.cn/?lang=zh#ai-install)** · Codex / Claude Code / Cursor / Gemini CLI / OpenCode / GitHub Copilot

從 v0.1.23 起，桌面版與 CLI 會偵測現有工具的設定目錄，並安裝至 `~/.agents/skills`。若只需單一目錄，請在教學中選取工具。新增工具後請重啟桌面版或重新安裝。Linux 需要 `unzip` 或 `bsdtar`。

macOS / Linux

```sh
bash -o pipefail -c 'curl -fsSL https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.sh | sh'
```

Windows PowerShell

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.ps1)))
```

依安裝程式顯示的路徑執行登入指令，再開啟新的 AI 對話，例如「把 build/report.pdf 傳到我的抽屜」。手機與其他電腦可用同一帳號下載。

### 第一次傳輸

同一區域網路內可免登入使用「附近裝置」，由接收方開啟可見並確認接收。

1. 使用預設服務或自行架設兩部裝置都能連線的伺服器。
2. 在兩部裝置登入同一帳號。自架時請在登入頁輸入相同的伺服器位址。
3. 在桌面版將檔案拖進抽屜，或在行動版選取檔案。接著在另一台裝置開啟抽屜並下載。

若要在來源裝置離線時仍可下載檔案，請啟用雲端快取，並確認檔案已上傳至選定的儲存空間。

## 自行架設伺服器

在儲存庫根目錄執行 Docker Compose 或 Cargo。Docker Compose 預設將資料儲存在 `deploy/data/server`，直接執行伺服器則使用 `./data`。

```bash
cp -n .env.example .env
docker compose --env-file .env -f deploy/docker-compose.yml up -d --build

curl -fsS http://localhost:8080/health
```

如需在本機開發，可執行 `cargo run --bin dropdrawer-server`。在相同區域網路上的其他裝置輸入伺服器主機的位址，例如 `http://192.168.1.10:8080`。

未設定 `DROPDRAWER_JWT_SECRET` 時，伺服器會在首次啟動時產生隨機金鑰，並儲存在資料庫旁的 `jwt_secret` 檔案中；也可以自行設定足夠長的隨機值。所需帳號都建立完成後，請設定 `DROPDRAWER_ALLOW_REGISTRATION=false` 關閉註冊。正式部署時，請使用支援 WebSocket 升級的 HTTPS 反向代理。傳輸大型檔案時，需關閉代理緩衝，並依實際需求調整上傳大小上限。使用分享連結下載的收件人須能連線至伺服器。[正式環境 Compose 範本](deploy/compose.baota.yml) · [架構文件（簡體中文）](docs/ARCHITECTURE.md)

依照 [Google 登入設定指南](docs/GOOGLE_SIGN_IN.md) 啟用 Google 登入。在各裝置使用相同 Google 帳號即可存取同一個抽屜。

### 管理控制台

設定 `DROPDRAWER_ADMIN_ENABLED=true` 並建立管理員帳號後，開啟伺服器的 `/admin`，即可管理使用者、儲存空間、登入、檔案保留及分享政策。管理員帳號、Google 登入、Turnstile、SMTP、儲存配額和反向代理設定請見[伺服器環境變數（簡體中文）](docs/CONFIGURATION.md)。在「檔案預覽」中也能接入 kkFileView、OnlyOffice Docs、Collabora Online 等 WOPI 服務或網址範本，詳見[分享頁預覽（簡體中文）](docs/ARCHITECTURE.md#分享页预览)。

## 從原始碼建置

請準備穩定版 Rust 和 Flutter。建置 macOS 和 iOS 版本需要 Xcode。Windows 和 Android 可使用上表的 GitHub Actions 工作流程。

### macOS

```bash
./scripts/build_macos_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter run -d macos)
```

執行 `./scripts/build_macos_release.sh` 產生 DMG，或加上 `--install` 更新本機「應用程式」中的 DropDrawer。使用全域快速鍵時，可依系統提示授予輔助使用及輸入監控權限。

### iOS

```bash
./scripts/build_ios_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter build ios --simulator --no-codesign)
```

若要在實體裝置上測試，請在 Xcode 中開啟 `app/ios/Runner.xcworkspace`，設定簽署後執行。

## 專案結構與貢獻

| 路徑 | 用途 |
| --- | --- |
| [app](app) | Flutter 用戶端，以及 macOS、Windows、iOS 和 Android 原生整合 |
| [crates/server](crates/server) | Axum、SQLite、WebSocket、儲存介面和分享連結下載 |
| [crates/p2p-core](crates/p2p-core) | iroh QUIC 傳輸核心與原生 FFI |
| [crates/protocol](crates/protocol) · [crates/p2p-cli](crates/p2p-cli) | 共用通訊協定與 P2P 除錯工具 |
| [deploy](deploy) · [scripts](scripts) | 容器部署、安裝套件及各平台的建置指令碼 |

歡迎透過 [GitHub Issues](https://github.com/StackTao/DropDrawer/issues) 回報問題或提出功能建議。回報問題時，請附上平台、版本及重現步驟。提交程式碼前，請依照[工程指南（簡體中文）](AGENTS.md)執行相關檢查。

```bash
cargo test --workspace
(cd app && flutter analyze && flutter test)
```

若要獨立測試 P2P，請執行 `cargo run --bin dropdrawer-p2p-cli -- seed ./sample.zip` 產生傳輸票據，再於接收端執行 `cargo run --bin dropdrawer-p2p-cli -- pull '<TICKET_JSON>' <TOKEN> ./received.zip`。

歡迎到 [LINUX DO 社群](https://linux.do/) 交流。

## Star 趨勢

<a href="https://www.star-history.com/?repos=StackTao%2FDropDrawer&amp;type=date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date&amp;theme=dark" />
    <img src="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date" alt="Star 趨勢" />
  </picture>
</a>

## 授權

DropDrawer 採用 [MIT 授權條款](LICENSE)。
