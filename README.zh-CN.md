<p align="center">
  <img src="app/assets/dropdrawer-icon.png" alt="DropDrawer 应用图标" width="112" />
</p>

<h1 align="center">DropDrawer</h1>

<p align="center"><strong>把文件拖进屏幕边缘的抽屉，在另一台设备上取走。</strong></p>

<p align="center">
  <a href="README.md">English</a> |
  简体中文 |
  <a href="README.zh-TW.md">繁體中文</a> |
  <a href="README.ja.md">日本語</a> |
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/v/release/StackTao/DropDrawer?include_prereleases&amp;display_name=tag&amp;sort=semver" alt="最新版本" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml/badge.svg?branch=main" alt="Windows 构建状态" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml/badge.svg?branch=main" alt="Android 构建状态" /></a>
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/downloads/StackTao/DropDrawer/total" alt="发布附件下载总量" /></a>
  <a href="https://github.com/StackTao/DropDrawer/stargazers"><img src="https://img.shields.io/github/stars/StackTao/DropDrawer?style=flat&amp;logo=github" alt="GitHub Stars 数量" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT 许可证" /></a>
</p>

<p align="center">
  <a href="#操作演示">操作演示</a> ·
  <a href="https://github.com/StackTao/DropDrawer/releases">下载安装包</a> ·
  <a href="#安装客户端">安装客户端</a> ·
  <a href="#自托管服务端">自托管服务端</a> ·
  <a href="docs/ARCHITECTURE.md">架构文档</a> ·
  <a href="https://github.com/StackTao/DropDrawer/issues">问题反馈</a> ·
  <a href="LICENSE">MIT License</a>
</p>

DropDrawer 是一款可自托管的跨平台文件传输与暂存工具。桌面端在屏幕边缘提供随时可打开的抽屉，手机端也能收取和发送文件、图片与文本。设备在线时优先尝试 P2P 直连，已缓存的文件可以通过云盘中转离线取用。需要发给其他人时，可生成浏览器下载链接。

## 操作演示

**拖入并上传.** 从 Finder 拖着文件靠近屏幕边缘，抽屉展开后，在高亮区域松手。开启云端缓存时，上传完成的文件可在其他设备取用。

![从 Finder 拖动文件，打开贴边抽屉，松手后上传](docs/images/macos-drag-upload.gif)

**在另一台设备取走.** 登录同一账号，点击同步文件旁的下载按钮。动图中可以看到文件出现在接收设备的 Finder 文件夹里。

![接收端从 DropDrawer 下载已同步的文件，文件出现在 Finder 中](docs/images/macos-receive-download.gif)

<details>
<summary>展开查看桌面操作截图</summary>

1. 拖动文件时，屏幕边缘出现引导条。

   ![拖动文件时，屏幕边缘出现引导条。](docs/images/macos-drag-hint.png)

2. 抽屉展开，高亮区域提示松手位置。

   ![抽屉展开，高亮区域提示松手位置。](docs/images/macos-drop-target.png)

3. 上传完成后，新文件出现在抽屉列表。

   ![上传完成后，新文件出现在抽屉列表。](docs/images/macos-upload-complete.png)

4. 下载后，文件出现在接收端文件夹。

   ![下载后，文件出现在接收端文件夹。](docs/images/macos-download-complete.png)

**展开的桌面抽屉**

<p align="center">
  <img src="docs/images/macos-drawer.png" alt="DropDrawer 的 macOS 贴边抽屉展开后显示同步的图片、PDF 和文本" width="368" />
</p>

</details>

### iPhone 端

可以快捷选取文件或相册图片，也可以从剪贴板粘贴。同步条目显示在下方，可直接下载或分享。

<p align="center">
  <img src="docs/images/ios-drawer.png" alt="DropDrawer 的 iPhone 抽屉，顶部是选文件、选相册和粘贴按钮，下方是同步条目" width="280" />
</p>

## 主要功能

- **桌面贴边抽屉**：macOS 和 Windows 支持拖入文件、拖出到其他应用、跨屏停靠、全局快捷键、剪贴板粘贴和图片预览，也可切换为普通窗口。
- **移动端收发**：Android 和 iOS 支持选取文件或照片、粘贴内容、使用系统分享发送内容，以及将图片保存到相册。Android 支持从系统分享菜单导入，iOS 支持通过「用 DropDrawer 打开」导入文件。
- **P2P 优先**：基于 iroh QUIC，优先尝试局域网或公网直连，必要时可走加密中继。支持断点续传、BLAKE3 完整性校验、送达回执和双向取消。
- **自托管和离线取用**：Rust 服务端负责账号、设备在线状态和抽屉同步，可配置 Google Drive、夸克网盘、百度网盘、S3 兼容存储（含 Cloudflare R2）、WebDAV 或服务器本地磁盘。
- **外链分享**：支持分享单个文件或把多个文件打包。收件人可在浏览器下载，可以设置提取码、有效期、下载次数上限，也可随时撤销链接。管理员可在管理端「文件预览」里选择哪些格式可以预览以及大小上限。默认支持：PDF 连续滚动、缩放和文字搜索（最大 50 MiB）；图片可缩放，含 SVG、TIFF、HEIC（最大 20 MiB）；Office 文档（最大 20 MiB），Word 按页面版式显示，多工作表的表格可切换；文本（最大 2 MiB，UTF-8 或 GB18030），Markdown 渲染、CSV 表格、JSON 树和代码高亮；浏览器自带播放器播放视频和音频；ZIP 压缩包浏览。新安装默认关闭 HTML、EPUB、3D 模型和字体预览，管理员可逐项开启。内置预览在访客浏览器中处理。部分 Office 文件使用阅读视图，排版可能不同。分段读取取决于存储支持，百度和夸克需要整份读取。限次分享可在当前页面重复查看和保存已缓存文件。同页全部文件的预览、重试和下载共用两小时授权。首次读到云端数据、批准局域网发送或展示限次分享中的文字时计一次。刷新后授权丢失。请在到期或刷新前保存。未启用交互时，HTML 仅显示静态内容。[配置独立预览站点](docs/CONFIGURATION.md#交互网页预览)和分享页公网地址后，点击「预览」即可运行可信网页。普通浏览器优先新开标签页，微信和 QQ 在当前页预览。请勿输入敏感信息。

## 安装客户端

| 平台 | 安装包或构建入口 |
| --- | --- |
| macOS（Apple silicon） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-arm64.dmg) |
| macOS（Intel x64） | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-x64.dmg) |
| Windows（x64） | [Setup.exe](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Windows-x64-Setup.exe) |
| Linux（x64，预览） | [AppImage](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.AppImage) · [tar.gz](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.tar.gz) (`./install.sh`) |
| Android | [ARM64 APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-arm64.apk) · [Universal APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-universal.apk) |
| iOS 16.2+ | [IPA](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-iOS-native-arm64-unsigned.ipa) (请自行签名后安装) · [iOS 本地私测](docs/IOS_PRIVATE.md) |

Wayland 用户可在偏好设置中开启全局快捷键并按系统提示授权。桌面环境不支持门户或未授权时，快捷键仅在窗口内生效。贴边抽屉仍需 X11 或 XWayland。

在「关于本机」查看芯片。M 系列选 Apple Silicon，Intel 处理器选 x64。使用 AI 文件投递等完整功能建议运行 macOS 14 或更高版本。详见 [Mac 双架构打包说明](docs/APP_UPDATES.md#building-and-distributing-both-mac-installers)。

Windows 和 Linux 用户从 v0.1.26 或更早版本升级时，请先从[官网下载页](https://drop.stacktao.cn/#download)手动安装带更新公钥的版本。之后可在软件内安装签名更新。

### 第一次传输

同一局域网内临时传文件，双方无需登录。打开「附近设备」，由接收方开启可见并确认接收。

1. 使用默认服务，或[自托管服务端](#自托管服务端)并确保两台设备都能访问。
2. 两台设备登录同一账号。自托管时，分别选择「使用自己的服务器」，填写相同的地址。
3. 在桌面端将文件拖入抽屉，或在移动端选择文件。在另一台设备打开抽屉并下载。

如果接收设备需要在发送设备离线时取用文件，请先开启云端缓存，并确保文件已上传到所选存储。

### 用 AI 发送文件到抽屉

已安装桌面端时，在**偏好设置 → AI 文件投递**启用即可为当前用户装好 Skill。保持 DropDrawer 运行（可收进托盘），新开一个 AI 会话即可发送文件。投递跟随桌面当前账号，切换账号后也随之切换。投递工具随桌面安装包提供，无需另装运行环境。

### 一行安装独立 CLI 和 Skill

macOS、Linux 和 Windows 均支持 x64 与 ARM64。把对应系统的一行命令发给 AI 让它执行，或自行在终端运行，就能一次装好 CLI 和 Skill，无需另装 Python 或 Node.js。

**[Skill 安装教程与各工具专用命令](https://drop.stacktao.cn/?lang=zh#ai-install)** · Codex / Claude Code / Cursor / Gemini CLI / OpenCode / GitHub Copilot

从 v0.1.23 起，桌面端和 CLI 自动识别已有的工具配置目录，并安装到共享目录 `~/.agents/skills`。如需只安装到一个目录，在教程中选择对应工具即可。新增工具后，重启桌面端或重新执行默认安装命令。Linux 需有 `unzip` 或 `bsdtar`。

macOS / Linux

```sh
bash -o pipefail -c 'curl -fsSL https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.sh | sh'
```

Windows PowerShell

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.ps1)))
```

安装器会显示 CLI 路径，并把它写入 Skill。安装后新开一个 AI 会话即可使用。

Linux 独立 CLI 安装在 `~/.local/share/dropdrawer-cli/bin/dropdrawer`。如果终端里的 `dropdrawer` 会启动桌面应用，请在下面的示例中使用 CLI 的完整路径。

```sh
dropdrawer login
dropdrawer push --json -- "./build/My App.apk"
```

登录由用户在终端完成。Google 账号可用 `login --google`；自托管可用 `login --server https://drop.example.com`。登录后告诉 AI「把 build/My App.apk 发到我的抽屉」即可。CLI 会临时复制指定文件，通过服务端上传到账号默认存储，在确认云端下载计划与 SHA-256 后返回文件名、大小和条目 ID。手机和其他电脑用同一账号即可在条目有效期内下载，发送端可以退出。重复推送同名同内容时会复用本 CLI 设备的现有条目。网络中断后可重试原命令；放弃重试时可在抽屉里移出未完成的条目。

裸运行 `dropdrawer` 可查看快速用法。登录时会先显示目标服务器，并按服务器实际启用的方式提供密码或 Google 登录。远程终端可用 `login --google --no-browser`。重新登录会沿用上次服务器；换服务器时请显式指定 `--server`。

`dropdrawer status` 会向服务器核实当前账号、设备会话和上传权限。交互终端上的 `push` 会显示准备文件、上传进度和云端确认。若上传响应丢失，CLI 会先查询同一条目，再决定是否重传，最多自动重试一次。

脚本可使用 `status --json` 和 `push --json`。成功时 stdout 输出 JSON；执行失败时 stderr 输出包含 `error.code`、`message` 和 `retryable` 的 JSON，stdout 留空。退出码 4 表示需要登录，130 表示已取消。回执包含 `already_available` 和服务端提供的有效期 `expires_at`。

重复执行安装命令即可更新。卸载时，运行下载的同版本可执行文件并传入 `install --uninstall`。自定义技能目录可用 `install --skill-dir <目录>`，卸载时传入相同目录。卸载保留登录状态。

`dropdrawer logout` 清除本地登录令牌。macOS/Linux 的会话文件仅当前用户可读写，Windows 使用当前用户的 DPAPI 保护令牌。

## 自托管服务端

在仓库根目录执行以下任一方式。Docker Compose 会使用 `deploy/data/server` 保存数据，直接运行则默认使用 `./data`。

```bash
cp -n .env.example .env
# 容器以 UID 10001 运行；Linux 上请先把数据目录交给它，否则无法写入数据库。
mkdir -p deploy/data/server && sudo chown 10001:10001 deploy/data/server
# 方式 A：拉取预构建的多架构 GHCR 镜像（最快，无需编译 Rust）
docker compose --env-file .env -f deploy/docker-compose.prebuilt.yml up -d
# 方式 B：从本地源码构建
docker compose --env-file .env -f deploy/docker-compose.yml up -d --build

curl -fsS http://localhost:8080/health
```

也可运行 `cargo run --bin dropdrawer-server` 启动本地开发实例。局域网中的其他设备填写运行服务端的主机地址，例如 `http://192.168.1.10:8080`。

未设置 `DROPDRAWER_JWT_SECRET` 时，服务端会在首次启动时生成随机密钥并保存在数据库旁的 `jwt_secret` 文件中。网盘凭据等存储的密钥用 `DROPDRAWER_SECRET_KEY` 加密，未设置时使用数据库旁自动生成的 `secret_key` 文件；请把它和数据库一起备份，丢失后凭据无法恢复。两者也可以自行设置足够长的随机值。所需账号都创建好后，请设置 `DROPDRAWER_ALLOW_REGISTRATION=false` 关闭注册。生产部署请使用支持 WebSocket 升级的 HTTPS 反向代理。大文件传输需关闭代理缓冲，并按实际需求调整上传大小上限。外链下载要求收件人能够访问服务端。[生产 Compose 模板](deploy/compose.baota.yml) · [架构文档](docs/ARCHITECTURE.md)

按 [Google 登录配置指南](docs/GOOGLE_SIGN_IN.md) 启用 Google 登录。在各设备使用同一 Google 账号即可访问同一个抽屉。

### 管理控制台

在「我的账号 → 通行密钥」中绑定 Passkey，之后可直接用指纹、面容或设备 PIN 登录。密码和 Google 登录仍按原设置验证动态码。详见[绑定与恢复](docs/CONFIGURATION.md#管理端通行密钥passkey)。

设置 `DROPDRAWER_ADMIN_ENABLED=true` 并创建管理员账号后访问服务器的 `/admin`，即可管理用户、存储、登录、文件保留和分享策略。管理员账号、Google 登录、Turnstile、SMTP、存储配额和反向代理配置见[服务端环境变量](docs/CONFIGURATION.md)。在「文件预览」里还可以选择预览格式，并接入 kkFileView、OnlyOffice Docs、Collabora Online 等 WOPI 服务，或微软在线查看器等网址模板，访客确认后可将原件交给外部服务查看，见[分享页预览](docs/ARCHITECTURE.md#分享页预览)。

## 从源码构建

准备 Rust stable 和 Flutter stable。macOS 与 iOS 需要 Xcode，Windows 和 Android 可以使用上表中的 GitHub Actions 工作流。

### macOS

```bash
./scripts/build_macos_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter run -d macos)
```

运行 `./scripts/build_macos_release.sh` 打包 DMG，或加上 `--install` 更新本机「应用程序」中的 DropDrawer。使用全局快捷键时，可按系统提示授予辅助功能和输入监控权限。

### Linux

先安装 GTK 构建依赖（Ubuntu / Debian：`sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev libx11-dev libxfixes-dev`），然后运行：

```bash
cargo build --release -p p2p-core
(cd app && flutter pub get --enforce-lockfile && flutter run -d linux)
```

运行 `./scripts/build_linux_release.sh` 生成 `dist/DropDrawer-Linux-<arch>.AppImage` 和 `.tar.gz`。

### iOS（原生 SwiftUI）

```bash
./scripts/build_apple_p2p.sh
(cd apple && xcodegen generate)
```

在 Xcode 中打开生成的 `apple/DropDrawer.xcodeproj`，选择 `DropDrawerIOS` Scheme 即可在模拟器（arm64 或 x86_64）或配置签名后的真机运行。主应用、分享扩展与小组件扩展均需配置 App Group `group.com.dropdrawer.shared`。

> 如需旧版 Flutter iOS 兼容构建，仍可使用 `./scripts/build_ios_p2p.sh` 与 `app/ios/`。

## 项目结构与贡献

| 路径 | 用途 |
| --- | --- |
| [app](app) | Flutter 桌面端（macOS / Windows / Linux）与 Android 客户端及平台原生集成 |
| [apple](apple) | 原生 Swift / SwiftUI iOS 客户端（`DropDrawerIOS`、`DropDrawerShareExtension`、`DropDrawerCore`） |
| [crates/server](crates/server) | Axum、SQLite、WebSocket、存储适配器和外链下载 |
| [crates/p2p-core](crates/p2p-core) | iroh QUIC 传输核心及原生 FFI |
| [crates/protocol](crates/protocol) · [crates/p2p-cli](crates/p2p-cli) | 共享协议和 P2P 调试工具 |
| [deploy](deploy) · [scripts](scripts) | 容器部署、安装包和平台构建脚本 |

欢迎在 [GitHub Issues](https://github.com/StackTao/DropDrawer/issues) 反馈问题或提交功能建议。报告问题时，请附上平台、版本和复现步骤。提交代码前，请按 [工程指南](AGENTS.md) 运行相关检查。

```bash
cargo test --workspace
(cd app && flutter analyze && flutter test)
(cd apple/DropDrawerCore && swift test)
```

验证 Flutter 行覆盖率时，先准备好 Flutter 依赖，运行 `cargo build --locked -p p2p-core`，再运行 `(cd app && python3 tool/test_coverage.py)`。该命令还会将编译后的中英文文案与两份 ARB 文件逐条核对，报告写入 `app/coverage/lcov.info`。

如需独立验证 P2P，可用 `cargo run --bin dropdrawer-p2p-cli -- seed ./sample.zip` 生成传输票据和本次运行的令牌，再在另一端运行 `cargo run --bin dropdrawer-p2p-cli -- pull '<TICKET_JSON>' <TOKEN> ./received.zip`。

欢迎到 [LINUX DO 社区](https://linux.do/) 交流。

## Star 趋势

<a href="https://www.star-history.com/?repos=StackTao%2FDropDrawer&amp;type=date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date&amp;theme=dark" />
    <img src="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date" alt="Star 趋势" />
  </picture>
</a>

## 许可证

DropDrawer 采用 [MIT License](LICENSE)。
