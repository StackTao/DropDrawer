# AGENTS.md — DropDrawer 协作与工程指南

本文件为所有参与本仓库开发的 AI 智能体与开发者提供项目上下文、架构不变量、已知避坑点与验证标准。更完整的架构与协议细节见 [README.md](README.md) 与 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 1. 项目现状

- **当前开发基线（版本以 `app/pubspec.yaml` 为准，公开版本见 GitHub Releases）**：
  - Rust 服务端（`crates/server`：Axum + SQLite + WebSocket + 零 sidecar 原生多云盘 + 公网外链分享）
  - Rust P2P 核心（`crates/p2p-core`：`iroh` QUIC、断点续传、BLAKE3、实时路径、中继打洞重试、送达回执、双向取消）
  - Flutter **macOS 桌面端**（原生贴边抽屉、展开态/折叠态可拖拽停靠、`NSMenu`、`CGEventTap` 全局热键、签名与 DMG 打包）
  - Flutter **Windows 桌面端**（Win32 贴边抽屉、展开态/折叠态可拖拽停靠、托盘单实例、Inno Setup 覆盖升级/卸载清理、GitHub Actions 端到端烟测）
  - Flutter **Linux 桌面端（预览）**：GTK 3（`app/linux`，单实例），X11（含 XWayland）下与 Windows 相同的贴边抽屉（XShape 隐藏 / 圆角、XFixes 监听 `XdndSelection` 弹出拖拽引导、`XGrabKey` 全局热键）、托盘（运行时 `dlopen` libayatana-appindicator）、关闭进托盘、`--background` 开机自启；文件管理器定位、剪贴板文件读写；`scripts/build_linux_release.sh` 打包 `DropDrawer-Linux-<arch>.AppImage` 与 `.tar.gz`（含 `install.sh`；AppImage 工具按 SHA-256 固定版本下载），`linux-desktop.yml` 编译并做启动烟测；AppImage 与家目录文件夹安装支持软件内更新
  - Flutter **桌面端（macOS / Windows）与 Android 移动端**：macOS/Windows 原生贴边抽屉、展开态/折叠态可拖拽停靠、托盘与安装包；Android 触控 UI（Material 3）、`ACTION_SEND` + `FileProvider` + `MediaStore` + `android-apk.yml` CI
  - **原生 Swift / SwiftUI iOS 客户端（`apple/`）**：`DropDrawerCore`（REST / WebSocket / `DropDrawerP2P.xcframework` / Keychain + App Group 存储）、`DropDrawerIOS`（iOS 16.2+/26 Liquid Glass 原生导航、QuickLook、相册流式导入、降采样缩略图缓存、本地缓存清理）与 `DropDrawerShareExtension`（`group.com.dropdrawer.shared`），由 `apple/project.yml` + `scripts/build_apple_p2p.sh` 构建
- **后续增强方向**：
  - Linux：在不同 Wayland 桌面上验证系统快捷键授权与应用激活。
  - iOS 真机 Apple Developer App Group 签名 / TestFlight 与 Android 正式 Release 签名密钥配置。

---

## 2. 必须遵守的架构与工程不变量

### 架构原则
1. **禁止引入外部云盘 Sidecar**：所有网盘存储后端必须在 `crates/server/src/storage/` 中原生实现（目前支持 `google_drive` / `quark` / `baidu` / `s3` / `webdav` / `local`），不要重新引入 OpenList / Alist 等外部容器。
2. **严禁泄露凭据与敏感配置**：不要在代码、文档、测试、日志或提交记录中写入真实域名密码、JWT Secret、OAuth Client Secret、网盘 Cookie、SSH 私钥或签名密码。
3. **保持锁文件与 CI 严格兼容**：Windows CI 使用 `flutter pub get --enforce-lockfile` 和 `cargo ... --locked`。如修改依赖，必须同步更新 `Cargo.lock` / `app/pubspec.lock`。

4a. **凭据加密存储不能绕过**：`storage_backends.config_json`、`system_settings` 的值和管理员 `totp_secret` 只能经 `Database` 的方法读写（`crate::secret_box` 加密，附加认证数据绑定表名与行 ID），不要再写直接读这些列的 SQL（统计用明文 `kind` 列）。密钥来自 `DROPDRAWER_SECRET_KEY` 或数据库同目录的 `secret_key`；密钥缺失或不匹配时必须拒绝启动，不能悄悄生成新密钥。
4b. **推送通知不带正文**（外链下载提醒和送达提醒同样适用：`crate::alerts` 只给出分享标题或文件名，纯文字分享只说「一段文字」；每次计次后调用 `alerts::share_counted`，按已通知的次数去重，推送每个分享 30 分钟最多一次）：`crate::push` 只推给同账号下处于后台或没有 WebSocket 连接、且不是来源设备的其他设备；通知只含设备名和文件名，文字条目不能带内容。`disconnect_user_except`（改密码、强制下线、停用）会删除被下线设备的推送令牌，客户端退出登录时注销自己的令牌。Android 不打包 `google-services.json`，Firebase 选项由 `/api/client/config` 的 `push.fcm` 下发（`PushRegistrar.kt`）。
4c. **百度网盘的 refresh_token 只能用一次**：每次刷新返回的新令牌对都要经 `BaiduTokenSink` 写回存储配置，同一后端的刷新在 `TOKEN_SESSIONS` 里串行；不要恢复成每个请求各自刷新。WebDAV 上传前要逐级 `MKCOL` 父目录（`405` 表示已存在）。
4d. **分享页预览由管理端配置**：`RuntimeSettings.preview`（`crate::preview_settings`）决定总开关、各类别的扩展名和大小上限、是否允许运行网页脚本（默认关闭，见 4g）。html、epub、model、font 四类新安装默认关闭（`OFF_BY_DEFAULT`，管理端 `admin-preview.js` 同名列表），已保存的设置保持原样。类别存成字符串，保证新版本写入的设置在旧版本上仍能解析（解析失败会让全部运行时设置回到默认）。分享页只读 `public_config()` 注入的 `#preview-config` JSON（`<` 已转义），前端不要再写死格式列表；`routes/preview/share_viewer.js` 是普通脚本，和页面脚本共用全局变量，可延迟加载，加载失败仍须允许下载。本页缓存按 `item.id` 记录。新增类别时同步 `DEFAULT_FORMATS`、管理端 `admin-preview.js` 的类别说明，以及 `public_share_preview.test.mjs` 里的 `defaultConfig`。同一类别里按扩展名选查看器：图片在 `preview/images.mjs`（SVG 只能用 data: 地址当图片显示，不要改成 blob: 或内嵌；HEIC/TIFF 原生显示要先确认画出了像素），文本在 `preview/text.mjs`（共享文本不能直接进分享页 DOM 的 `innerHTML`，只有 highlight.js 的转义结果例外；Markdown 和 DOCX 过滤后放进 `sandbox=""` 的 frame），压缩包在 `preview/archive.mjs`（只分段读目录和单个条目，不要整包下载），EPUB 在 `preview/epub.mjs`（逐章过滤后放进 `sandbox=""` 的 frame，资源只内联成 data:），3D 在 `preview/model.mjs`（复用 `/api/preview/three-0.160.0.js`，不加载外部引用；分享页 `connect-src` 的 `blob: data:` 是给它用的），字体在 `preview/font.mjs`。第三方库由 `scripts/preview-assets/build.mjs` 打包，新增库要让它进 `LICENSES.txt` 的检查列表；libheif 是 LGPL，保持原样单独分发。
4g. **交互 HTML 只在独立预览源的沙箱里运行**（`routes/preview_origin.rs`）：预览源地址是 `PreviewSettings.interactive_html.preview_origin`（`DROPDRAWER_PREVIEW_ORIGIN` 只是初始值），不能和公网地址或管理端的 `Host` 相同；`runs_scripts()` 要求开关和预览源都有。服务端按 `Host` 分流，预览源上只提供外壳页 `/`（`preview/shell.html`，`connect-src 'none'`、不设 COOP、`Clear-Site-Data: "storage"`，不要加 `"cookies"`：它会清掉整个注册域名的 Cookie）和 Three.js 模块，其余一律 404；主站不提供外壳页。分享页只有在 `runs_scripts()` 时才把 COOP 放宽成 `same-origin-allow-popups`。桌面优先新标签页，微信、QQ 或弹窗失败时允许已配置的分享来源嵌入独立外壳。双方校验窗口、来源和随机数，收到内容后外壳清除随机数、断开弹窗 opener 并回执。用户脚本仅在独立外壳的无同源权限沙箱中运行。网络隔离受浏览器限制，只运行可信文件。`DROPDRAWER_PREVIEW_BIND` 启动第二个监听，跑的是同一个路由。
4e. **预览授权（`routes/preview_grants.rs`）一次只扣一次下载**：分享页用 `POST /api/s/{code}/visit` 取得两小时授权，只保存在本页内存。通过 `preview-grant` 的 JSON 请求体换取绑定分享、文件和用途的签名令牌。只有单文件令牌可进入取件 URL。不同页面独立。同一 IPv4 或 IPv6 /64 每分钟最多新建 64 份，同时有效最多 256 份，单分享 512 份，全站 8192 份。达到上限时拒绝新申请，保留已有授权及其获取其他文件的能力。首次云端读取或批准局域网领取时事务计次，限次混合分享展示文字时即计次并返回本页授权。分段、保存、跨文件和跨网络重试共用额度。每次取件重查分享和文件归属，预览还要检查开关。旧单文件授权继续按文件生效。存储后端的 `resolve_share_range` 必须经 `partial_content()` 校验对方确实返回 206 和完全一致的 `Content-Range`，不支持分段的后端（quark、baidu）`supports_ranges()` 保持 `false`。pdf.js 的 CMap 和标准字体按文件单独嵌入（`vendor/documents/assets.rs` 由 `build.mjs` 生成，资源名带 `cmap-` / `font-` 前缀），不要恢复成整包 JSON。
4f. **外部预览服务（`crate::preview_providers`、`routes/preview_external.rs`）只读、只取授权文件**：服务列表和 `public_origin` 是 `PreviewSettings` 的一部分，类型和打开方式存成字符串（不认识的类型保留但不使用）；修改它们需要超级管理员。OnlyOffice 密钥只在服务器上，`with_defaults_filled()` 只回 `has_secret`，保存时留空表示保留原值；不要把密钥放进 `public_config()`。OnlyOffice 配置必须在服务端生成并签名，保持 `mode: view`；WOPI 宿主只实现 CheckFileInfo 和 GetFile，`ReadOnly`，不实现锁和写入，访问令牌就是预览授权。服务取文件的地址只能由服务端或前端用配置的公网地址拼出，不要采用请求的 `Host`。网址模板的协议和域名不能含占位符，前端填入的值都要编码。分享页 CSP 由 `share_page_csp()` 按启用的服务生成。新增服务类型时同步 `KINDS`、`provider_origins()`、`external.mjs`、`admin-preview.js` 的预设与说明，以及冒烟测试。

4h. **传输上报和诊断日志不带内容**：客户端（`transfer_reporter.dart`、`TransferReporter.swift`）只上报方向、方式、结果、字节数、耗时和粗略错误码，服务端 `telemetry::validate` 拒绝不在白名单里的值，`/metrics` 没有 `DROPDRAWER_METRICS_TOKEN` 时返回 404。本地日志（`app_log.dart`、`AppLog.swift`）写入时遮掉家目录、令牌和密码参数，只在用户导出时离开设备。P2P 内核的日志目录经 `P2pConfig.log_dir` 传入（不新增 C 导出符号），写 `p2p.log`。
4i. **软件内更新的渠道与灰度**：`DROPDRAWER_CHANNEL` 不是 `direct` 的商店版、Flatpak 安装都不检查更新。发布说明里的 `DropDrawer-Rollout: N%` 只限制自动检查（按安装 ID 和版本号分桶），手动检查始终能看到最新版；`sync_update_mirror.py` 把它写成镜像清单的 `rollout` 字段。
4j. **扫码登录（`crate::pairing`、`routes/pairing.rs`）只在内存里**：新设备 `POST /api/auth/pair/start` 得到 `poll_key`（只存哈希）、`approve_key`（放进二维码 `dropdrawer://pair?server=…&id=…&s=…`）和 6 位码，两分钟有效；已登录设备凭链接或 6 位码 `inspect` 后 `approve`，新设备 `poll` 只能取一次会话。批准后不能再被别的账号接管。6 位码按账号和 IP 各限 10 次失败 / 10 分钟。客户端只批准与当前登录服务器一致的链接（`PairTarget.matches` / `receivePairLink`），支持系统相机打开链接和应用内扫码（iOS AVFoundation、Android Google Code Scanner，无 Play 服务时可输入六位配对码）。
4k. **发给指定设备只是投递范围，不是权限**：`drawer_items.target_device_ids`（JSON，空表示全部设备）。服务端只把条目推给目标设备和发送设备（`broadcast_item`、WebSocket 快照、`push.rs`、`list_drawer_items?device_id=`、下载计划的 `requester_device_id`）；登录令牌按账号签发、不区分设备，所以不要把它当成同账号设备之间的访问控制。目标只在本次运行里有效（Flutter `sendTargets`、Swift `sendTargets`），重开应用回到全部设备。
4l. **取件码（`db/pickup.rs`、`routes/pickup.rs`）**：分享主人为一个分享生成 6 位码（表 `pickup_codes`，10 分钟，一个分享只有一个，随分享级联删除），兑换时在同一条 `DELETE … RETURNING` 里用掉。只有百万种组合，所以每次失败同时计入本 IP（10 次 / 10 分钟）和全站（2000 次 / 10 分钟）两个限流器，锁定期内正确的码也拒绝。`/p` 是不带脚本的表单页（CSP `script-src 'none'`），提交后 303 跳到 `/s/{code}`，后续权限仍由分享页和预览授权负责。
4m. **剪贴板同步只转发、不保存**（`crate::clipboard`）：开关默认关闭。桌面端轮询原生 `readClipboardText`（`state/clipboard_sync.dart`），只发开启后新复制的文字，选定设备时使用独立的 clipboard_set_targeted 消息，旧服务端忽略该消息，收到的文字不再发回；原生读取跳过密码管理器标记的内容（macOS `org.nspasteboard.ConcealedType` / `TransientType` / `AutoGeneratedType`，Windows `ExcludeClipboardContentFromMonitorProcessing` 和值为 0 的 `CanIncludeInClipboardHistory` / `CanUploadToCloudClipboard`，Linux `x-kde-passwordManagerHint`），不要改回 Flutter 的 `Clipboard.getData`；手机端（Android Flutter、iOS `ClipboardSync.swift`）只在打开时接收，不读剪贴板。账号开启端到端加密后只发送和转发 `sealed` 的密文（E2EE.md 4.5，没有 AK 的设备不发送），未开启时只转发明文。服务端经 WebSocket `clipboard_set` 收到后，只用 `ClipboardChanged` 转发给同账号其他在线设备：不写数据库、不记日志、不推送，单条最多 64 KiB，每台设备 300ms 一条。桌面系统通知（`showNotification`：macOS `UNUserNotificationCenter`、Windows Toast（`toast.cpp`，应用 ID `DropDrawer.Desktop` 由安装包的开始菜单快捷方式和 `HKCU\Software\Classes\AppUserModelId` 注册，两处同步；不能显示时退回托盘气泡）、Linux `GNotification`）只在应用不在前台时显示，内容与推送一样只含设备名和文件名；点击通知打开抽屉并经 onNotificationClicked 定位仍可见的条目（Windows 经 `kActivateDrawerMessage`，macOS `showFromNotification`，Linux 走 `activate`）。
4n. **免账号局域网传输（`p2p-core/src/lan.rs`、`lan_discovery.rs`，Flutter `state/lan_controller.dart`）必须对方确认**：用独立 ALPN `/dropdrawer/lan/1`，发送方先发清单，接收方在 120 秒内接收（写进下载目录，文件名经 `lan_safe_file_name`、不覆盖已有文件）或拒绝，不确认不传任何字节；未设为可见（`LanVisibility::Off`）或已有 8 个待确认请求时直接拒绝。mDNS（`_dropdrawer._udp.local.`，TXT 只有 `id`、`n`、`v`）一直浏览、只在可见时广播；「所有人（10 分钟）」到时由内核自动关闭，重启后不恢复。条目 ID 以 `lan-` 开头，抽屉的事件轮询把它们交给 `LanController`，不要当成抽屉条目。没有登录时节点仍可为局域网单独启动，登录后换成正式节点并重新应用设置。Android 浏览时持有 Wi-Fi `MulticastLock`；iOS 内核不编译 mdns-sd，由 Swift 的 Network.framework 发现，Info.plist 需要 `NSBonjourServices`（`_dropdrawer._udp`）和 `NSLocalNetworkUsageDescription`。新增 `dropdrawer_p2p_lan_*` 符号要同步 `p2p_ffi.dart`、两个头文件脚本和 CI 符号检查。
4o. **系统把文件交给 DropDrawer 都走 `onOpenFiles`**：Windows 的「发送到」和右键菜单（`DropDrawer.iss` 写在 `HKCU\Software\Classes\*`、`Directory` 下，卸载时删除）以 `--add <路径>…` 启动；已有实例时 `main.cpp` 把路径（UTF-16，以 NUL 分隔）用 `WM_COPYDATA`（`kOpenFilesCopyData`）交给它，窗口还没建好时最多等 5 秒。Linux 的 `.desktop` 是 `Exec=dropdrawer --add %F`（`MimeType=application/octet-stream`，提供「用 DropDrawer 打开」；`install.sh` 只替换开头的程序路径），已有实例时 `my_application.cc` 用 `g_application_open`（`G_APPLICATION_HANDLES_OPEN`）经 D-Bus 交给它，由 `DrawerWindow::OpenFiles` 发 `onOpenFiles`。macOS 由 `NSServices` 的「Add to DropDrawer」调用 `AppDelegate.addToDrawer`，Dart 第一次调用原生前收到的文件先排队。macOS 的快捷指令动作（`DrawerIntents.swift`，App Intents，macOS 13+，`-weak_framework AppIntents` 保证 macOS 12 仍能启动）「添加文件 / 发送文字 / 打开抽屉」同样经 `openFiles` 和 `openText`（`onOpenText`，未就绪时同样排队）；快捷指令临时目录里的文件先复制到应用支持目录的 `Shortcuts/` 下，因为动作结束后快捷指令会删掉它们。动作标题在 `Runner/Localizable.xcstrings`，Siri / 聚焦短语在 `Runner/{en,zh-Hans}.lproj/AppShortcuts.strings`（macOS 14 之前不支持 xcstrings），这里的源语言是英文，与 macOS 工程一致。Dart 端（`launch_args.dart`、`DrawerWindowService` 的 `onOpenFiles`）一律交给 `handleIncomingSharePayload`，未登录时排队，登录后（桌面在 `_postLoginInit` 末尾）再加入抽屉。改动参数或消息格式时同步这几处。

4p. **端到端加密格式由测试向量锁定**（`crates/p2p-core/src/e2ee.rs`，设计见 `docs/E2EE.md`）：`DDE1` 是 AES-256-GCM 分块流，nonce = 7 字节随机前缀 ‖ 块序号 ‖ 最后一块标记，每块以 17 字节头部为附加数据；只用 WebCrypto 支持的算法，分享页要能在浏览器里解密。`tests/e2ee_vectors.json` 由 `node:crypto` 独立生成，Rust 和 WebCrypto 测试都要逐字节对上，改格式只能升版本号、不能改向量。恢复码是 32 字节随机数加 3 字节校验，不用登录密码派生密钥。服务端（`crate::e2ee`、`routes/e2ee.rs`）只存公钥和封装过的密钥，只检查格式和归属；加密条目的 `size` 是密文大小，明文大小在 `encryption.plain_size`。加密条目的外链在浏览器里解密：链接密钥由 AK 和分享密钥 ID 派生，只放在链接的 `#k=` 片段里（分享页读到后立刻从地址栏去掉），服务端只存每个条目用它封装的 CK（`share_link_items.wrapped_key`，公开接口不能给出用 AK 封装的那份）；加密条目不走设备直传给浏览器、外部预览服务和取件码。团队抽屉由所有者开启独立 TK，按已核对公钥的设备授权。成员移除后暂停新写入，由已授权的管理员设备轮换 TK 并在同一事务更新全部团队条目的 CK 封装，详见 TEAMS.md 第 9 节。加密条目的上传大小必须等于条目的密文大小（`encrypted_size_matches`）。文件名用条目的 CK 加密在 `encryption.sealed_name`，服务端只存占位名 `encrypted`（`SEALED_FILE_NAME`），推送只说「一个文件」。轮换（`POST /api/e2ee/rotate`）一个事务替换所有封装，客户端只在 `rotation_proof`（旧 AK 对新 AK 的 HKDF 证明）校验通过时接受新 AK，否则换新设备密钥对等待批准；本地 AK 带 `account_epoch`，外链按 `e2ee_key_epoch` 判断能否重算 `#k=`。Flutter 的密钥和加解密集中在 `state/e2ee_session.dart`（iOS 是 `E2ee.swift` 的 `E2eeCrypto` / `E2eeSession`），不要在别处直接调原生入口；没有 AK 的设备上加密条目保持锁定，不能当明文下载。

4q. **团队抽屉的权限只经 `crate::access` 判断**（设计见 `docs/TEAMS.md`）：条目的空间由 `drawer_items.team_id` 决定（空表示 `user_id` 的个人抽屉；团队条目的 `user_id` 是放入者，存储、源设备和限额都按放入者算）。路由取条目一律用 `access::accessible_item` / `routes/items.rs` 的 `readable_item`，不要再用 `get_drawer_item(id, auth.user_id)` 当权限检查：成员退出后他放进团队的条目仍是 `user_id = 他`。取到后，后续读存储后端、源设备都用条目的 `user_id`；上传内容只允许放入者（`own_item`）。非成员一律 404，角色不够 403；成员关系每次请求都查数据库。列表、新建、批量删除用 `?space=personal|team:<id>`，不传就是个人抽屉。团队条目广播和推送给全体成员（`broadcast_space`），忽略 `target_device_ids`；成员变动发 `TeamsChanged`。审计日志不记文字条目的名称和内容。删除团队和团队所有者注销账号都要先经正常删除流程清掉团队条目的存储对象。存储后端的 owner 是用户 ID 或 `team:<id>`（`db::team_owner`），按 owner 的查询只匹配一种；团队上传经 `resolve_upload_backend` 只进团队后端，按条目取后端用 `get_item_backend`，不要再用 `get_storage_backend(id, &item.user_id)`；对象引用计数不按用户过滤。邀请码只存 SHA-256，错误兑换按账号和 IP 各限 10 次 / 10 分钟。
4r. **套餐只经 `crate::billing` 生效**（设计见 `docs/BILLING.md`）：限额检查用 `billing::for_user` / `for_team`（团队按所有者的套餐），不要在 `policy.rs` 之外直接读 `settings.limits` 判断用户限额；计费关闭时一切照全站设置、所有功能可用。支付密钥只能经 `/api/admin/billing`（超级管理员）修改，`sanitized()` 只回「已设置」，保存时留空保留原值。支付回调必须先验签（Stripe HMAC、支付宝 RSA2、微信支付公钥 + APIv3 解密），再经 `complete_billing_order` / `update_provider_subscription` 在一个事务里按 `(provider, event_id)` 去重并核对金额；回调和跳转地址只用配置的公网地址拼。iOS 不提供应用内购买入口。
4s. **团队品牌页只经 `crate::branding` 生效**（设计见 `docs/TEAMS.md` 第 12 节）：是否生效每次按 `billing::for_team(...).brand_page` 判断，不要缓存。写进分享页的值必须先经校验：颜色只允许 `#rrggbb`，名称 HTML 转义，Logo 只收 PNG / JPEG / WebP（按文件头，不收 SVG）且以 `nosniff` + `sandbox` CSP 返回。自定义域名由 `branding::domain_guard` 只放行该团队自己的分享和分享页所需资源，不能放开其它 API 或管理端；新增分享页用到的路径时同步 `shared_asset()`。改品牌或删团队后调用 `forget_domains`。

### P2P & 传输安全不变量
4. **C-ABI 符号变更需同步双端与文档**：修改 `crates/p2p-core/src/ffi.rs` 导出函数时，必须同步更新 `app/lib/services/p2p_ffi.dart`、重新编译本机动态库，并确认 CI 中的符号检查同步。
5. **`TransferCancelToken` 必须支持多监听器**：`app/lib/services/api_client.dart` 中的 `TransferCancelToken.attach()` 维护回调列表（严禁改回单回调覆盖）。
6. **取消原生 P2P 传输时不得提前丢弃任务 ID**：点击取消后应保持「正在取消」态并保留 `_p2pDownloadIds[itemId]` / `_cancellingSends` 直到原生返回终态事件，避免原生刚好落盘成功却被轮询过滤丢弃。
7. **禁止在覆盖下载失败时先删除已有目标文件**：云端下载写入同卷临时目录后再原子 `rename` 到目标路径；禁止在 `catch` 中先 `delete` 目标文件再重试，以免临时文件被占用时删丢用户原文件。
8. **发送端必须确认送达回执**：`crates/p2p-core/src/serve.rs` 中 `send.stopped().await` 仅 `Ok(None)` 代表流确认完毕，配合 `wants_receipt` / `DELIVERED_CODE (0x4444)` 确认接收方落盘；不要吞掉 `Ok(Some(_))` 或非取消断线错误。
9. **终态事件不可被进度刷新挤掉**：`crates/p2p-core/src/transfers.rs` 将 `live` 进度与 `finished` 终态分队列存储，并避免在 FFI 内对 `Mutex::lock()` 使用 `.unwrap()`。
10. **分片不能覆盖用户文件**：在目标同卷、按条目 ID 和完整文件名区分的专用目录内写入 `<文件名>.dropdrawer.part`。旧分片只在归属无歧义且对端验证前缀 BLAKE3 后复制续传，保留原文件和旁边的 `.owner`。

### 桌面端平台避坑点
11. **Flutter `instantiateImageCodecWithSize` 所有权规则**：传入 `ui.instantiateImageCodecWithSize(buffer, ...)` 的 `ImmutableBuffer` 会由该方法自动释放，**严禁在外层 `finally` 中重复调用 `buffer.dispose()`**（会触发重复释放断言导致缩略图返回 `null`）。
12. **剪贴板缓存清理不得误删抽屉源文件**：`pruneClipboardFiles` 必须排除 `localFilePaths.values`（规范化路径比对），且仅清理过期截图文件。
13. **Windows 文件夹打包禁止裸调 PATH 中的 `tar.exe`**：优先调用 `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe` 的 `.NET ZipFile`（强制 UTF-8 编码），回退到绝对路径 `%SystemRoot%\System32\tar.exe`，防止被 Git Bash 的 GNU tar 劫持。
14. **Windows 安装/升级不要加 `AppMutex`**：Inno Setup 的 `AppMutex` 会阻断自动静默升级/卸载流程。当前 [deploy/windows/DropDrawer.iss](deploy/windows/DropDrawer.iss) 通过 `[Code]` 向窗口发送 `$8002`（`WM_APP + 2 = kQuitMessage`）优雅关闭托盘进程，并配合 `WM_QUERYENDSESSION`/`WM_ENDSESSION` 与卸载注册表清理；改动退出消息值时必须同步 `DropDrawer.iss` 与 `drawer_window.cpp`。
15. **Windows 边缘模式与拖拽守卫**：
    - 圆角优先用 Windows 11 的 `DWMWA_WINDOW_CORNER_PREFERENCE`（抗锯齿）；失败时（Windows 10）回退 `CreateRoundRectRgn`，其第 5/6 参数是椭圆**直径**（`2 * radius`），且 `WM_DPICHANGED` 需重排 `PlaceDrawer()`。
    - 外部应用的 OLE 拖放（`IsExternalOleDragActive()`：检测其他进程的 `CLIPBRDWNDCLASS` 捕获，覆盖资源管理器/第三方软件拖文件以及浏览器/编辑器/聊天软件拖文字；纯框选文字不会触发 OLE 拖放）会**立即**弹出边缘引导条，松手后自动收起，与 macOS 保持一致。`OnTimer`、`WM_ACTIVATE`、`kOutsideClickMessage` 仍需检查 `!IsOleDragActive()` 防止从抽屉拖出文件时误收起。
    - 常规窗口顶部左侧 `78px` 留白仅用于 macOS 红绿灯（`windowService.needsMacTrafficLightPadding`），不要加在 Windows/移动端上。
16. **抽屉模式切换必须等 Flutter 画好再显示**：原生层切换 `collapsed` / `drag_pill` / `expanded` 时先隐藏窗口（macOS `alphaValue = 0`，Windows 空 `SetWindowRgn`），改尺寸后再发 `onDrawerStateChanged`，收到 Dart 回传的 `drawerFrameReady {mode}` 才显示（超时 160ms 兜底）。否则旧模式的布局会被拉伸进新尺寸的窗口里（"变形"）。改动该协议时必须同步 `drawer_window_service.dart`、`MainFlutterWindow+Transition.swift`（方法通道在 `MainFlutterWindow+Channel.swift`）与 `drawer_window.cpp`；动画只用等比缩放与临界阻尼弹簧，不要再用 `sx ≠ sy` 的变换。
16a. **`drawer_screen.dart` 按 part 拆分**：手机端和桌面端的构建方法分别在 `drawer_screen_phone.dart` / `drawer_screen_desktop.dart` 的 `extension` 里，小组件在 `drawer_screen_widgets.dart`。extension 里不能调用 `setState`（protected），需要 `setState` 的方法留在 `_DrawerScreenState` 本体；extension 里引用类的静态成员要写 `_DrawerScreenState.xxx`。`drawer_controller.dart` 同样按 part 拆分：字段、构造函数、`dispose` 和测试里会被子类覆写的方法留在类本体，其余按领域放在 `drawer_controller_{session,account,p2p,socket,transfers,files,settings}.dart` 的 extension 里（extension 方法不能被覆写；通知界面用 `_changed()`，因为 `notifyListeners` 是 protected）。服务端路由同理按领域拆在 `crates/server/src/routes/{account,devices,storage_backends,items,downloads,shares,teams,ws}.rs`（`AppState` 的条目、团队和广播方法在 `state/items.rs`），子模块 `use super::*`，供路由表使用的函数标 `pub(super)`。
16b. **Linux 桌面通道由 `app/linux/runner/drawer_window.cc` 实现，按 Windows 的行为对齐**：
    - 贴边抽屉只在 X11（含 XWayland）上可用：原生在状态里回报 `edgeDrawerSupported`，Dart 的 `supportsEdgeDrawer` 在 Linux 上取决于它。`main.cc` 默认 `gdk_set_allowed_backends("x11,wayland")`，`DROPDRAWER_PREFER_WAYLAND=1` 时原生 Wayland 运行，只有普通窗口。
    - 模式切换协议与第 16 条相同：先用空 XShape 隐藏并改尺寸，等窗口管理器的 `configure-event` 确认新尺寸后才发 `onDrawerStateChanged`（120ms 兜底），收到 `drawerFrameReady` 再显示（160ms 兜底）。隐藏期间必须拦住窗口的 `draw`（`OnDraw`）：Flutter GTK 嵌入层画新尺寸时只等 100ms，超时后在非共享 OpenGL 路径上会把旧的小帧缓冲当成新尺寸上传，越界读崩溃（软件渲染必现）。
    - 窗口管理器可能在缩小完成前就摆放窗口，`configure-event` 里按目标位置再 `gtk_window_move` 一次。
    - 外部拖拽检测：XFixes 监听 `XdndSelection` 换主人且鼠标按下，等同 Windows 的 OLE 拖拽检测；主人是本进程窗口时算自己拖出，不弹引导也不收起。
    - 全局热键存的是 Windows 虚拟键码 + MOD_* 位（与 Dart 预设一致），X11 用 `XGrabKey`（含 CapsLock/NumLock 组合）；Wayland 会话（含 XWayland）由用户开启后请求 XDG GlobalShortcuts，绑定成功回报 `portal` 并显示系统实际按键。未授权或不可用时回报 `wayland`，启用的快捷键仅在窗口有焦点时生效。
    - 托盘用 `dlopen` 加载 libayatana-appindicator（没有则不显示托盘），且只有会话里存在 `org.kde.StatusNotifierWatcher` 时才算有托盘；有托盘时屏蔽 FlView 的 `delete-event`（它会把关闭变成退出请求），关闭改为隐藏。原生偏好存在 `~/.config/dropdrawer/native.ini`。
    - 文件、剪贴板、URL、开机自启在 `desktop_files.cc`；新增桌面方法要在 Linux 上用就同时实现，否则回「未实现」。Dart 里 Windows 与 Linux 共用的 Flutter 自绘逻辑（拖拽引导、拖动手柄、胶囊样式、Ctrl 快捷键预设）用 `isWindowsLike` 判断，不要再写「不是 Windows 就当 macOS」。
    - Flutter CI 跑在 Linux 上，`Platform.isLinux` 为真：测试里继承 `DrawerWindowService` 的假对象要覆写 `isLinux => false`（除非就是在测 Linux）。
    - 文件夹打包在 Linux 上先用 `zip`，没有时退回 `python3 -I -m zipfile`；默认下载目录在没有 `xdg-user-dir` 时退回 `~/Downloads/DropDrawer`。

17. **界面配色只用 `MacPalette`，且它不是常量**：手机端跟随系统浅色/深色（`MacPalette.use` + `main.dart` 全量重建），桌面端固定深色（macOS 窗口强制 `darkAqua`）。`MacPalette.*` 是运行时 getter，不能放进 `const` 表达式或参数默认值；不要新增 `Colors.white/black.withValues(...)` 或深色十六进制字面量，改用 `MacPalette.fill()`（中性叠加）、`shade()`（凹陷区域）、`group()`（分组面板）、`background`、`onTextPrimary` 等语义色。Material 3 的分隔线和描边颜色取自 `colorScheme.outlineVariant` / `outline`，不是 `dividerColor`。
18. **Windows 毛玻璃需要 DWM 确认后才半透明**：`ApplyBackdrop()` 用 `DWMWA_SYSTEMBACKDROP_TYPE`（常规窗口 Mica、边缘抽屉 Acrylic，Windows 11 22H2+）并 `DwmExtendFrameIntoClientArea`；只有原生回报 `backdrop: true` 时 Flutter 才画半透明底色，否则保持不透明 `#202020`。偏好设置里可关闭（注册表 `Backdrop`）。
19. **应用内更新只给打了发布标签的构建**：`DROPDRAWER_RELEASE_TAG` 必须与 `app/pubspec.yaml` 版本一致（`scripts/check_release_tag.sh`，macOS 打包脚本和两个 CI 工作流都会调用）；未打标签的构建是开发版，不检查更新。原生安装入口 `installUpdate` 需同步 `drawer_window_service.dart`、`UpdateInstaller.swift`（挂载 DMG、校验新包满足当前应用的指定签名要求后退出替换并重启）、`drawer_files.cpp`（`/SILENT /UPDATE=1` 运行安装器，`DropDrawer.iss` 据此重启应用）、`linux_update.cc`（AppImage 原子替换自身；`install.sh` 装在家目录下的文件夹解压新 tarball 后整体换入，只清理当次更新的临时目录；都在本进程退出后再启动新版，因为是单实例）与 `MainActivity.kt`（比对签名证书）。Linux 的安装方式由 `LinuxInstall` 在 Dart 里判断，决定下载 `.AppImage` 还是 `.tar.gz`，其它安装方式不提供软件内更新。macOS 发布版必须始终用同一张证书签名，不要给 Windows 更新包加 Mark-of-the-Web。
19a. **Windows / Linux 发版签名**：正式构建从 `scripts/update_public_key.txt` 内置公钥。发布前按 `docs/APP_UPDATES.md` 在本机执行 `python3 scripts/sign_updates.py "$tag" "dist/DropDrawer-$tag" --upload-draft`，确认三份 `.sig`、校验清单和草稿摘要一致后再公开。私钥只留在签名环境，缺少签名时停止发布。
20. **macOS Release 构建要点**：
    - 使用 `./scripts/build_macos_release.sh`（按主机架构打包，或通过 `DROPDRAWER_MACOS_ARCH=x64` 和匹配的 Intel Dart SDK 交叉构建，详见 `docs/APP_UPDATES.md`。已处理 `super_native_extensions` 预编译 `CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_PANIC=unwind` 与 Apple Development 证书签名，避免 TCC 辅助功能权限重建后失效）。
    - 若更改过项目目录路径，需先清理 `app/build/macos` 避免 Xcode stale file 报错。

21. **手机端二级页面是路由，不是原地切换**：手机上偏好设置、设备、外链、预览、云盘由 `DrawerScreen._pushPhonePage` 推入（iOS `CupertinoPageRoute` 支持边缘右滑返回，Android `MaterialPageRoute`），页面用 `AdaptivePage`（`app/lib/ui/phone_page.dart`）：桌面保留原紧凑标题行，手机换成 iOS 导航栏 / Material 3 顶栏，正文套 `PhoneTypeScaler` 把桌面字号映射到系统字号阶梯。桌面端仍是 `_page` 原地切换。iOS/Android 外观按 `Theme.of(context).platform` 区分（`usesMaterialChrome`）。
    - 手机首页：iOS 是大标题导航栏 +「+」/「…」下拉菜单、内嵌分组列表、左滑「移出」先弹确认（不能整行滑到底直接移出）、长按 `CupertinoContextMenu`、顶部胶囊提示；Android 参照 Files by Google：浮动搜索栏充当顶栏（「更多」菜单在栏内，搜索时出现筛选 chip）、下方设备在线 `ActionChip` + 项目数、悬浮「添加」按钮 + 底部面板、全宽列表项（色调底图标）、滑动移出先弹确认、长按进入多选（顶栏换成「已选 N 项」）。两个平台的单项和批量移出都要先确认，确认后立即执行，没有撤销；按钮文字是「移出」（`removeCount`），不是「删除」：本机原文件会保留。
    - iOS 下拉菜单用 `showPullDownMenu`（弹出路由），**不要换回 `CupertinoMenuAnchor`**：它的 `OverlayPortal` 在大标题导航栏收起/转场重排按钮时会触发布局断言。
    - 已按手机尺寸写的组件（`PhoneSection` / `PhoneRow` / `PhoneButton`）用 `NativeTypeScale` 退出 `PhoneTypeScaler`，避免字号被映射两次。
    - iOS 深色用 `MacPalette.use(..., trueBlack: true)`：纯黑底 + `#1C1C1E` 分组行；桌面深色不变。
    - Android 用 `MacPalette.use(..., material: true)`：浅色/深色都取自 `materialScheme()`（蓝色种子生成的 Material 3 色调角色），`buildAppTheme` 的 `colorScheme` 也用它；Android 上不要写死 iOS 系统色，图标底板用 `MacPalette.tonal` / `onTonal`。
    - 手机文件预览走原生 `openFile`（iOS QuickLook / Android `ACTION_VIEW`），打不开时退回系统分享；改动需同步 `drawer_window_service.dart`、`AppDelegate.swift`、`MainActivity.kt`。

### 多语言（中文 / English）
22. **界面文字一律走翻译表，中文是源语言**：新增或修改用户可见文字时，五处都要同时给出中文和英文。
    - **Flutter**：文案写在 `app/lib/l10n/app_zh.arb`（模板）和 `app_en.arb`，改完运行 `flutter gen-l10n`（生成的 `app_localizations*.dart` 已提交）。代码里用 `l10n.xxx`，它和 `MacPalette` 一样是运行时 getter，不能放进 `const` 或参数默认值。日期用 `AppLocale.shortDate` / `dateTime` / `time`，不要手写「M月d日」。语言选择存在 `app_language`，切换后由 `main.dart` 全量重建；macOS / Windows 原生菜单、托盘和对话框的文字由 `AppLocale.nativeStrings()` 经 `setNativeStrings` 下发（`NativeStrings` / `DrawerWindow::Text`），新增原生文字要同步这三处。Android 原生文字放 `res/values`（英文）和 `res/values-zh`。
    - **服务端**：返回给用户的消息用 `t!("中文", "English")`，带格式用 `tf!`。语言来自请求的 `Accept-Language`（`crate::i18n` 中间件）；没有该请求头时返回中文，兼容旧客户端。浏览器页面要设置 `<html lang>`。
    - **管理端**：`admin.js` 里的中文文案包在 `t("…")` 里，英文写进 `admin-i18n.js` 的 `EN` 字典；`index.html` 的静态文字按同一字典自动翻译。
    - **官网**（`website/index.html`）：同样以中文为键，英文写进页面里第一个 `<script>` 的 `EN` 字典；静态文字自动翻译，脚本里的文字用 `t("…")`。同一个中文词在不同位置英文不同时，给元素加 `data-en="…"`。`?lang=en` / `?lang=zh` 可直接指定语言。
    - **iOS**：Swift 里的中文一律写成 `String(localized: "…")`（`DropDrawerCore` 里加 `bundle: Bundle.module`），英文写进对应的 `Localizable.xcstrings`。键里的占位符由插值类型决定：`Int` 是 `%lld`，`String` 是 `%@`，写错会退回中文。
    - **测试**：Flutter 测试默认用中文运行（`test/flutter_test_config.dart`），英文布局在 `drawer_ui_polish_test.dart` 的 `English layout` 组里验证。`DROPDRAWER_TEST_LANGUAGE=en flutter test` 可以用英文跑全部测试，专门找溢出（文字断言失败属于预期）。

---

## 3. 验证与测试要求

提交前务必按影响范围运行对应验证：

```bash
# Rust 全量编译与测试（含 server 集成测试 & p2p-core 单元测试）
cargo test --workspace

# Flutter 静态分析与全部测试
cd app && flutter analyze && flutter test

# 原生 Swift DropDrawerCore 单元测试（macOS）
cd apple/DropDrawerCore && swift test
```

- 改动 Windows 原生代码、打包脚本或 CI 时，推送后应触发 `.github/workflows/windows-installer.yml` 验证编译、Rust/Flutter Windows 专属测试、以及托盘态覆盖升级与静默卸载烟测。
- 改动 macOS 原生代码、P2P FFI 或共享 Dart 代码并需更新本机客户端时，运行 `./scripts/build_macos_release.sh --install`。
