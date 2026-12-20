# DropDrawer 技术架构文档

本文档记录 DropDrawer 的系统架构、通信协议、P2P 传输细节、桌面原生桥接规范与移动端后续规划。

---

## 1. 总体架构

DropDrawer 将**控制面**与**数据面**解耦：

- **控制面（`crates/server`，Axum + SQLite）**：
  - 负责用户认证（JWT）、设备注册与在线心跳、抽屉条目元数据同步（WebSocket `/ws`）、下载计划调度（`DownloadPlan`）、多云盘凭据管理、TTL 定期清理与外链分享管理。
- **数据面 A — 端到端 P2P（`crates/p2p-core`，`iroh` QUIC）**：
  - 双方在线时优先直连传输，客户端通过 C-ABI FFI 加载本地 `libdropdrawer_p2p.dylib` / `dropdrawer_p2p.dll` / `libdropdrawer_p2p.so`。
  - 源文件按路径引用做种（零磁盘冗余拷贝），经控制面下发短时一次性 `transfer_token` 授权拉取：token 10 分钟有效、校验通过即作废，并绑定请求方设备的 iroh 节点 ID（`requester_node_id`）；源端收到早于 token 推送到达的请求时最多等待 5 秒；服务端仅在 token 成功推送到源设备后才在下载计划中提供 P2P。
- **数据面 B — 原生多云盘中转（零外部 Sidecar）**：
  - 按策略（`smart` 小于阈值自动上云 / `cloud_cached` 全部上云 / `p2p_only` 仅 P2P）或在 P2P 不可达/失败时自动回退云端。
  - 所有存储后端均在 `crates/server/src/storage/` 内原生实现：
    - `google_drive.rs`：Google Drive OAuth2（内置授权跳转与回调）+ Resumable Upload
    - `quark.rs`：夸克网盘原生接口
    - `baidu.rs`：百度网盘原生接口
    - `s3.rs`：S3 / Cloudflare R2 / OSS（Presigned URL 支持直传直下）
    - `webdav.rs`：标准 WebDAV
    - `local.rs`：服务端本地目录（`/data/blobs`）

---

## 2. P2P 传输核心 (`crates/p2p-core`)

### 2.1 协议与连接流程
- **ALPN**：`/dropdrawer/file/1`
- **连接与路径迁移**：
  - `P2pNode` 在收到远端 `EndpointId`、`relay_url` 与 `direct_addrs` 后通过 `iroh::Endpoint` 建立 QUIC 连接。
  - 启用中继的节点将 QUIC 路径保活间隔设为 2 秒，直连路径空闲超时设为 5 秒。QUIC 会根据往返时间和重传计时延长等待，实际切换可能超过 5 秒。中继路径使用 `iroh` 单独设置的超时。禁用中继的节点沿用默认配置。
  - 传输循环按约 200ms 的间隔采样路径。迁移期间若暂时没有选中路径，进度和载荷统计沿用最后一次已知路径，首次确认前保持未知。直连和中继字节数是采样估计值。打洞只依据当前实际选中的路径。
  - 下载端在传输期间持续使用中继约 6 秒后，通过 [RelayProbe](../crates/p2p-core/src/relay_probe.rs) 发起辅助 QUIC 握手，促使 `iroh` 重新打洞。若仍走中继，分别再等 12 秒和 24 秒重试，之后由 `iroh` 定期检查。恢复直连后重置计时，下次退回中继时重新计算。局域网副本下载不发起辅助握手。
  - 每个节点同时只允许一次辅助探测，两次启动至少间隔 10 秒。名额被占用时顺延。探测沿用建连时更新过的 `EndpointAddr`，不重发文件请求。握手成功后用 `PROBE_CODE (0x4450)` 关闭辅助连接，原传输流可以直接切换路径。
- **断点续传与防冲突**：
  - 下载在目标父目录内创建专用子目录，以条目 ID 和完整目标文件名区分；已有目录须有匹配的归属标记才能复用。成功落盘后清理此次使用的分片目录。
  - 本地通过 `PartialLease` (`DashSet<PathBuf>`) 防止并发写入同一目标路径。接收数据超过对端声明大小时立即中止。
  - 对旧的相邻分片，先检查归属标记；替换扩展名的旧格式还须排除同名异后缀歧义。经对端验证前缀 BLAKE3 后复制到专用目录续传，原文件与相邻标记始终保留。
- **完整性与送达回执**：
  - 接收方写完分片后计算全文件 BLAKE3 校验和，通过后原子 `rename` 到目标路径。
  - 若协商支持回执（`wants_receipt` / `supports_receipt`，向后兼容旧版），接收方落盘后发送应用关闭码 `DELIVERED_CODE (0x4444)`；发送方先通过 `send.stopped().await` 确认对端读完流（`Ok(None)`），再等待 `DELIVERED_CODE` 确认送达，真实断线或 `STOP_SENDING` 会如实报错。
- **双向取消与事件队列 (`transfers.rs`)**：
  - 每条下载与发送任务拥有独立 `transfer_id` 与 `oneshot` 取消通道；任意一端取消时发送 `CANCEL_CODE (0x4443)` 立即终止连接，且不触发云端回退。
  - `Transfers` 将事件拆分为 `live: VecDeque`（按 `transfer_id` 去重、上限 256）与 `finished: Vec`（无上限），确保终态事件永不被进度刷新挤掉。

### 2.2 C-ABI FFI 接口 (`crates/p2p-core/src/ffi.rs`)
所有函数返回堆分配的 UTF-8 JSON 字符串（`{"ok": bool, "data": ..., "error": ...}`），调用方必须通过 `dropdrawer_p2p_free_string` 释放：
- `dropdrawer_p2p_start(config_json)`
- `dropdrawer_p2p_node_info()` — WebSocket 连接时上报，此后仅在中继或直连候选变化时重发。Android 在 Application 启动时通过 JNI 提供系统 DNS 上下文，并将默认网络变化通知现有 iroh 节点。
  - 安卓和 iOS 共用节点地址更新机制。iOS 通过 iroh 的 BSD 路由监听感知换网。原设备首次 QUIC 握手超时后，客户端重新发现同一节点并重试一次。
  - 原设备上报 BLAKE3 后，服务端可为同账号在线设备上报的匹配副本签发单次令牌。下载方最多用 3 秒确认候选局域网地址上的 QUIC 直连，接收时核对原文件摘要。副本失败时重新请求原设备的授权，已取消的任务不会自动重试。
- `dropdrawer_p2p_register_file(req_json)`：只做 `stat` 并按路径登记后立即返回（`blake3_hash` 为空字符串），BLAKE3 在后台计算（最多 2 个并发），首个拉取请求会等待其完成。
- `dropdrawer_p2p_unregister_file(item_id)`
- `dropdrawer_p2p_authorize_token(req_json)`：可选字段 `requester_node_id` 将 token 绑定到请求方节点；每次登记时顺带清理过期 token。
- `dropdrawer_p2p_download_file(req_json)` → 返回 `transfer_id`
- `dropdrawer_p2p_cancel_transfer(transfer_id)`
- `dropdrawer_p2p_poll_events()`
- `dropdrawer_p2p_shutdown()`
- `dropdrawer_p2p_free_string(ptr)`

---

## 3. 服务端 API 与外链分享 (`crates/server`)

### 安全约束
- **服务器本地存储沙箱**：用户创建的 `local` 存储一律落在 `DROPDRAWER_LOCAL_STORAGE/<user_id>`，忽略客户端提交的 `root_dir`；使用时还会校验根目录位于存储区内，且对象 key 必须以 `<user_id>/` 开头。
- **对象 key 由服务端生成**：`confirm-upload` 只接受与上传计划一致的 `remote_key`（`<user_id>/<item_id>_<name>`），且不适用于 `local` 存储。
- **注册开关**：`DROPDRAWER_ALLOW_REGISTRATION=false` 关闭新用户注册（默认开启）。
- **JWT 密钥**：未设置或使用旧占位值时自动生成随机密钥并以 `0600` 权限保存到数据库同目录的 `jwt_secret`。
- **推送通知**（`crate::push`）：设备通过 `PUT /api/devices/{id}/push-token` 注册 APNs / FCM 令牌（`device_push_tokens`，同一令牌只属于一台设备）。新条目广播后，服务端在后台给同账号下没有 WebSocket 连接、且不是来源设备的其他设备推送；通知只含设备名与文件名，文字条目不带内容，文案按设备注册时的语言生成。APNs 用 `.p8` 密钥签 ES256 令牌、走 HTTP/2；FCM 用服务账号换取访问令牌、走 HTTP v1。提供方报告失效的令牌自动删除，`disconnect_user_except`（改密码、强制下线、停用）同时删除被下线设备的令牌。Android 端不打包 `google-services.json`，由 `/api/client/config` 的 `push.fcm` 下发 Firebase 选项后在 `PushRegistrar` 里初始化。
- **凭据加密存储**：`storage_backends.config_json`（网盘 Cookie、刷新令牌、访问密钥）、`system_settings` 的值（SMTP 密码、OAuth 客户端密钥等）和管理员 `totp_secret` 用 XChaCha20-Poly1305 加密后写入（`crate::secret_box`，格式 `enc:v1:<base64>`），附加认证数据绑定表名与行 ID，密文挪到别的行无法解密。密钥来自 `DROPDRAWER_SECRET_KEY`，否则是数据库同目录以 `0600` 生成的 `secret_key`；数据库文件和控制台下载的备份单独泄露时读不出凭据。旧数据库首次启动时自动加密明文并 `VACUUM` 清掉残留页；密钥文件丢失或密钥不匹配时拒绝启动，不会悄悄换新密钥。统计用的网盘类型存在明文 `kind` 列。
- **暴力破解限流**：同一用户名 15 分钟内登录失败 10 次、同一分享码 15 分钟内提取码错误 10 次后返回 `429`，Argon2 校验在 `spawn_blocking` 中执行。
- **CORS 与优雅停机**：服务端默认允许跨域（可通过 `DROPDRAWER_CORS_ORIGINS` 逗号分隔收紧），收到 `SIGINT`/`SIGTERM` 时通过 `with_graceful_shutdown` 排空在途请求；SQLite 启用 WAL、`synchronous = NORMAL` 与 `busy_timeout = 5000`。
- **WebSocket 鉴权**：客户端通过 `Authorization: Bearer` 头传 JWT；`?token=` 查询参数仅为兼容旧客户端保留。

### 核心路由
- **健康检查**：`GET /health`
- **认证**：`POST /api/auth/register`、`POST /api/auth/login`
- **设备**：`POST /api/devices`、`GET /api/devices`
- **实时同步**：`GET /ws`（推送条目变更、设备上下线、P2P 授权 token）
- **抽屉条目**：`GET /api/drawer/items`、`POST /api/drawer/items`、`DELETE /api/drawer/items/{id}`、`PUT /api/drawer/items/{id}/file`、`GET /api/drawer/items/{id}/download-plan`、`GET /api/drawer/items/{id}/download`
- **存储后端**：`GET /api/storage/backends`、`POST /api/storage/backends`、`DELETE /api/storage/backends/{id}`、`POST /api/storage/backends/{id}/health`、`POST /api/storage/google/oauth/start`、`GET /api/storage/google/oauth/callback`
- **公网外链分享**：
  - 管理接口：`POST /api/drawer/items/{id}/share`（单文件）、`POST /api/shares`（多选打包）、`GET /api/shares`、`DELETE /api/shares/{code}`
  - 公开访问：`GET /s/{code}` 提供浏览器分享页。有提取码时，页面在 `GET /api/s/{code}/meta` 的 `X-Share-Passcode` 请求头中传入百分号编码的提取码。新版分享页用下述整页授权。旧版云端下载前通过 `POST /api/s/{code}/ticket` 在 JSON 请求体中提交提取码，随后访问 `GET /api/s/{code}/download?item_id=…&ticket=…`。票据仅对该外链有效，10 分钟后过期；下载仍受撤销、有效期和下载次数限制。
  - 局域网直传：浏览器先通过 `POST /api/s/{code}/peer` 协商 WebRTC DataChannel。服务端经鉴权 WebSocket 通知在线的文件来源，发送端只公布私网地址，文件数据通过加密 DataChannel 直传。
  - 下载授权：新版分享页使用下述整页授权。旧版无授权请求在连接后调用 `POST /api/s/{code}/peer/{session}/claim` 消耗一次下载额度并领取文件专用令牌。直连失败时，有云端副本可回退到 HTTP 下载。同一次直连中断后的云端回退可复用一次额度。纯 P2P 文件可以直接建链接，无需先上传。

### 分享页预览
管理端「文件预览」页面决定分享页怎么预览文件，设置存在 `RuntimeSettings.preview`，保存后立即生效。

- **选择顺序**　内置预览优先。对有云端副本的文件，另列第一个匹配格式及大小的外部服务。访客确认后，该服务可以读取原件。外部查看器加载期间也可切换到可用的内置查看器。分享页异步加载预览组件，等待期间仍可解锁和下载。组件就绪后只补充预览按钮，不重复请求分享信息。升级导致旧版模块不可用时，请先在原页面保存，再刷新。
- **内置预览**：都在访客浏览器里解析，资源经 `/api/preview/docs/{version}/{name}` 按需加载（第三方库在 `scripts/preview-assets` 里固定版本打包，许可证汇总在 `LICENSES.txt`）。
  - **图片**（`preview/images.mjs`）：可以缩放和拖动（Panzoom）。SVG 用 data: 地址当图片显示，不运行脚本也不加载外部资源；TIFF 用 UTIF 解出第一页；HEIC/HEIF 先试浏览器原生显示（Safari），画不出像素时在 Worker 里用 libheif（LGPL，`libheif.js` / `libheif.wasm` 原样单独分发）解码。只有 `heic_worker.js` 的响应 CSP 允许 `'wasm-unsafe-eval'`。
  - **文本**（`preview/text.mjs`）：先按 BOM → UTF-8 → GB18030 解码。Markdown 用 markdown-it（不接受原始 HTML）渲染后再经 DOMPurify 过滤，放进 `sandbox=""` 的 frame，网络图片不加载；CSV/TSV 用 Papa Parse 显示成表格（表头固定、按需追加行）；JSON 显示成可折叠的树；常见源代码用 highlight.js 高亮（超过 512 KB 不高亮）。都可以切换到源码。`txt`、`log` 直接显示。
  - **PDF**：pdf.js 完整查看器，可搜索。
  - **Office**：DOCX 先用 docx-preview 按页面版式显示（过滤后放进沙箱 frame），读不了时和其他格式一样由 reamkit 转成阅读视图；有多个工作表的表格切换显示。
  - **压缩包**（`preview/archive.mjs`）：ZIP（含 ZIP64）只分段读取末尾和中央目录列出文件夹，点开 20 MB 以内的图片或文本时只读取并解压这一项（fflate）。没有云端副本的压缩包只在 200 MB 以内预览。
  - **EPUB**（`preview/epub.mjs`）：按 spine 逐章显示，带目录；每章过滤后图片、样式、字体内联成 data: 地址，放进 `sandbox=""` 的 frame。
  - **3D 模型**（`preview/model.mjs`）：glTF/GLB/STL/OBJ，复用 Three.js 0.160.0 模块，可旋转缩放；glTF 只用文件内嵌的资源，外部引用一律替换为空。分享页 CSP 的 `connect-src` 因此放行 `blob:` 和 `data:`。
  - **字体**（`preview/font.mjs`）：用 `FontFace` 加载后显示可编辑的样张，关闭时卸载。
  - **HTML、视频和音频**：见下文。
- **预览授权**　分享页用 `POST /api/s/{code}/visit` 取得两小时授权，只保存在本页内存。通过 `preview-grant` 的 JSON 请求体换取绑定分享、文件和用途的签名令牌。只有单文件令牌可进入取件 URL。不同页面独立。同一 IPv4 或 IPv6 /64 每分钟最多新建 64 份，同时有效最多 256 份，单分享 512 份，全站 8192 份。达到上限时拒绝新申请，保留已有授权及其获取其他文件的能力。SQLite 保存授权摘要、有效期和扣次状态，重启后仍可使用。签发时清理过期记录。授权地址在有效期内可读取原件，应避免记录查询参数或转发地址。
- **计数**　限次分享在展示文字时计次，混合分享的元数据同时返回已计次的本页授权。纯文件分享按需申请。授权申请、HEAD 和未取得数据的失败读取不扣次。云端首次取得数据（空文件为成功打开）或局域网批准发送时，在同一事务内检查额度、扣次并标记，之后中断仍计一次。同页重试、取消后重开、跨通道保存、并发分段和 WOPI 读取共享该状态。局域网预览不再同时发放旧式单次回退资格。未使用预览授权的普通下载仍沿用原流程。撤销和到期会阻止新的读取。关闭预览后仍可申请仅供下载的附件令牌。已交付的本地副本无法撤回。授权到期后再次读取需确认，可能已无额度。
- **分段与缓存**　`GET /api/s/{code}/preview/{item}?grant=…` 支持单段 Range，追加 `&download=1` 保存原件。本地、Google Drive 和 S3 支持分段，WebDAV 对需分段的对象试读首字节，按授权缓存结果，探测不扣次，百度和夸克按整份读取。无法分段时 ZIP 上限为 200 MiB，音视频上限为 300 MiB，按整份读取可能无法拖动。限次分享的本页文件缓存最多 16 项、合计 64 MiB，满后经用户确认才移除较早的缓存，再次取件仍需有效授权和可用来源。流式授权不占这个缓存。整文件预览关闭后继续接收，可在文件列表停止。连续 60 秒没有可观察到的传输进展时解锁操作，同页重试复用仍有效的授权。
- **外部服务**：都通过授权地址 `{公网地址}/api/s/{code}/preview/{item}?grant=…&download=1` 取文件，所以必须填写「DropDrawer 公网地址」，并且服务所在的机器要能访问到它。只有超级管理员能修改服务列表和公网地址，OnlyOffice 密钥只在服务器上加密保存。分享页的 CSP 按启用的服务动态放行 `frame-src`、`script-src`（OnlyOffice）和 `form-action`（WOPI）。
  - **kkFileView**：填服务地址（如 `http://kkfileview:8012`）。分享页内嵌 `{地址}/onlinePreview?url=<Base64(文件地址&fullfilename=文件名)>`。
  - **OnlyOffice Docs**：填服务地址和 JWT 密钥（未开启 JWT 时留空）。服务端经 `POST /api/s/{code}/preview-session/onlyoffice` 签发只读配置（`mode: view`、`edit: false`），访客改不了；分享页加载 `{地址}/web-apps/apps/api/documents/api.js`。
  - **WOPI（Collabora Online、Office Online Server）**：填 discovery 地址（如 `https://collabora.example.com/hosting/discovery`）。服务端缓存 discovery 1 小时，`POST /api/s/{code}/preview-session/wopi` 返回 `view` 动作地址，分享页用表单 POST `access_token` 打开。DropDrawer 只实现只读宿主：`GET /wopi/files/{code}_{item}`（CheckFileInfo，`ReadOnly`、不支持锁）和 `GET /wopi/files/{id}/contents`，不校验 proof key，靠授权码限制访问。动作地址必须与 discovery 地址同源。Collabora 需要在 `coolwsd.xml` 的 `storage.wopi.host` 里允许 DropDrawer 的域名。
  - **网址模板**：占位符 `{url}`、`{url_base64}`、`{name}`、`{ext}`、`{size}` 都会编码后填入，模板里的协议和域名必须是固定文字。例如微软在线查看器 `https://view.officeapps.live.com/op/embed.aspx?src={url}`（文件会发给微软，DropDrawer 必须能从公网访问）。kkFileView 和网址模板也可以设成在新标签页打开。
- **交互网页**　启用交互预览后，点击「预览」直接打开独立站点。关闭脚本、逐项翻页或连接失败时保留静态展示。交互模式下，分享页校验窗口、来源和随机标识，再传递内容并等待外壳回执。收到内容前刷新弹窗仍可重新握手。新窗口同时接收原始 Blob 并断开 opener。微信、QQ 或弹窗被拦截时，已配置的分享来源可嵌入独立站点，原件留在分享页。两种方式均在仅允许脚本的沙箱内渲染。重载和保存复用原件。启动超时、脚本报错和 WebGL 初始化失败会提示，无法自动判断任意网页是否正确绘制。详见[配置与迁移](CONFIGURATION.md#交互网页预览)。

### 管理控制台 (`/admin`)
- **启用与登录**：设置 `DROPDRAWER_ADMIN_ENABLED=true` 并通过本机命令创建管理员。账号可使用密码或已启用的 Google 登录，可配置 RFC 6238 TOTP；验证码一次性使用。会话为 12 小时 JWT，浏览器使用 `HttpOnly` 和 `SameSite=Strict` cookie。账号会话在退出、改密、停用或改角色后失效。同一 IP 的失败阈值为 15 分钟内 8 次，全站阈值为 60 次。开启 Turnstile 后，密码、Google 和通行密钥登录都需要服务端验证挑战。配置与恢复方式见[服务端环境变量](CONFIGURATION.md#登录与管理控制台)。
- **通行密钥**：`admin/passkeys.rs` 使用 WebAuthn 可发现凭据并强制用户验证。每个凭据固定到注册时的完整来源，RP ID 为该主机名。挑战保存在进程内，三分钟有效且只消费一次。登录时校验签名、账号状态和凭据归属，更新计数后签发同样的管理会话。注册和移除需要重新验证密码及已启用的 TOTP，或通过管理员 Google 恢复流程完成同等登录验证。恢复授权绑定浏览器随机凭据和管理会话，5 分钟内可用于一次改密或密钥管理操作。恢复和换域名见[通行密钥配置](CONFIGURATION.md#管理端通行密钥passkey)。
- **角色**：`super`（全部权限，含管理员账号与数据库备份）、`admin`（设置与用户治理）、`viewer`（只读：所有非 GET 请求被拒，`/api/admin/me/*` 与退出除外）。
- **代码结构**：`src/admin/`（`auth` 认证/角色/限流、`accounts` 管理员账号/个人设置/备份、`totp`、`assets` 页面与 CSP、`dashboard` 概览/系统/版本分布/审计/维护、`settings` 运行时设置、`users` 用户及其设备/存储/条目、`invites`、`shares`），页面在 `src/admin/ui/`（`index.html` + `admin.css` + `admin.js`，编译进二进制）。页面使用 DOM API 和禁止内联脚本的 CSP。启用 Turnstile 时，CSP 额外允许 Cloudflare 的脚本和验证 iframe。
- **运行时设置**：保存在 SQLite `system_settings`，首次保存后覆盖对应环境变量的默认值，热生效并通过 WebSocket `config_changed` 通知在线客户端。除注册/登录/SMTP 外还包括 `features`（Google 自动建号、邮箱找回密码、云端中转上传、创建外链、外链访问）、`share_policy`（强制提取码、最长有效期、最大下载次数）、`storage_policy`（停用的存储类型、拦截内网地址）、`limits`（设备数、条目数、条目默认/最长保留时长）、`announcement`（全站公告）与 `client_policy.min_version`（最低客户端版本）。所有开关默认开启、限额默认不限，与引入前的行为一致。
- **客户端配置**：`GET /api/client/config`（需登录）返回该用户生效的开关（全局开关与个人限制合并）、公告与最低版本，Flutter 与 iOS 客户端据此隐藏外链/云端上传入口与已停用的存储类型、把外链有效期与下载次数选项限制在上限内、在要求时把提取码标为必填，并显示公告横幅；旧服务器没有该接口时客户端按全部开启处理。设备登记时上报 `app_version`，低于最低版本（或未上报）返回 `426`。
- **策略执行**：统一在 `src/policy.rs`，用户侧路由只调用其中的检查函数。每个用户还可单独设置本地配额、禁止上传、禁止外链（`users` 表的 `local_quota_bytes` / `upload_blocked` / `share_blocked`）；本地配额以管理员上限为准，用户自己在存储上设置的值只能更小。「拦截内网地址」除了在创建与使用存储时检查 URL，还由 `src/net_guard.rs` 在共享 HTTP 客户端的 DNS 解析和重定向环节过滤内网地址，防止 DNS rebinding 与重定向绕过。
- **会话吊销与设备移除**：用户 JWT 带 `ver`（需与 `users.token_version` 一致）与 `iat`；强制下线、管理员重置密码、邮箱找回密码都会递增版本并断开 WebSocket。管理员移除设备会记入 `removed_devices`，移除之前签发的会话不能再以相同设备 ID 或 iroh 节点重新登记，用户重新登录后即可。客户端在 WebSocket 断开时会带 `device_id` 请求 `/api/client/config`，收到 `401`（会话被吊销或设备被移除）即回到登录页，无需重启。旧版本签发的 token 没有 `ver`/`iat`（分别视为 0 和 `exp - 30 天`）。
- **审计与备份**：`admin_audit_log` 记录管理员登录（含失败）、设置变更（只记录变更的分区名，不记录密钥）与所有治理操作及操作者，保留最近 5000 条。超级管理员可下载 `VACUUM INTO` 生成的数据库快照（含账号与存储凭据，不含文件本体）。

---

### 多语言

界面支持简体中文和英文，中文是源语言。客户端默认跟随系统语言：系统语言为中文时显示中文，其他语言显示英文。

- **Flutter**：使用 `gen_l10n`（`app/lib/l10n/`），偏好设置里可选「跟随系统 / 简体中文 / English」。Android 13+ 的应用语言设置和 iOS 的应用语言设置都会反映到「跟随系统」。
- **iOS 原生客户端**：使用 String Catalog，语言在「设置 › DropDrawer › 语言」中切换。
- **服务端**：客户端每个请求都带 `Accept-Language`。`crate::i18n` 中间件把语言存进 task-local，处理函数用 `t!` / `tf!` 选择消息，验证码邮件、Google 授权结果页和公网外链页也按这个语言输出。没有该请求头的旧客户端得到中文。
- **管理端**：语言跟随浏览器，右上角或侧边栏可以切换，选择保存在浏览器本地。
- **官网**：同样跟随浏览器，导航栏有切换按钮，也可以用 `?lang=en` / `?lang=zh` 直接指定。

## 4. 桌面原生层 (`com.dropdrawer/drawer_window`)

Dart 侧通过 [drawer_window_service.dart](../app/lib/services/drawer_window_service.dart) 统一与 macOS / Windows 原生窗口通信。

### 4.1 macOS (`app/macos/Runner/`)
- **窗口管理 (`MainFlutterWindow.swift`)**：无标题栏毛玻璃贴边悬浮窗，支持 `collapsed` / `drag_pill` / `expanded` 三态（切换时先隐藏，等 Dart 回传 `drawerFrameReady` 再以等比缩放 + 临界阻尼弹簧显示，Windows 同理），折叠手柄与展开态顶部拖条均可拖拽调整垂直位置及跨屏左右停靠（持久化到 `UserDefaults`）。
- **菜单与状态栏 (`AppDelegate.swift`)**：原生 `NSMenu`（含 SF Symbols），状态栏左键菜单常驻，支持 `⌘Q` 退出。登录和常规窗口始终显示 Dock 图标，关闭窗口后可从 Dock 重新打开。切回边缘抽屉时按用户偏好显示或隐藏图标。Windows 登录和常规窗口保留任务栏入口，有托盘时关闭会最小化。边缘抽屉按任务栏偏好显示，托盘不可用时保留任务栏入口。
- **全局快捷键**：基于 `CGEvent.tapCreate`（辅助功能）+ `NSEvent.addGlobalMonitorForEvents`（输入监控）+ 本地监听，支持实时录制与权限状态检测。
- **文件与媒体**：原生 `ImageIO` 缩略图生成、剪贴板读写（文件/截图/文本）、`/usr/bin/ditto` 文件夹无损 ZIP 打包。
- **签名与打包**：`scripts/build_macos_release.sh` 分别构建 Apple Silicon 和 Intel Release，检查包内原生组件架构，预编译 `super_native_extensions`（`LTO=false`、`panic=unwind`），嵌入 `libdropdrawer_p2p.dylib` 并使用 Apple Development 证书签名（保证重新打包后 macOS 辅助功能 TCC 权限不失效）。

### 4.2 Windows (`app/windows/runner/` + `deploy/windows/`)
- **窗口与托盘 (`drawer_window.cpp`)**：单实例互斥锁 `Local\DropDrawer`、系统托盘图标与右键菜单、`WS_POPUP` 贴边抽屉、Windows 11 用 `DWMWA_WINDOW_CORNER_PREFERENCE` 系统圆角（Windows 10 回退 `CreateRoundRectRgn` 按 DPI 缩放裁剪，响应 `WM_DPICHANGED` 与 `WM_DISPLAYCHANGE`）、折叠手柄与展开态顶部拖条支持上下滑动与跨屏左右停靠。
- **毛玻璃背景**：Windows 11 22H2+ 上常规窗口用 Mica、边缘抽屉用 Acrylic（`DWMWA_SYSTEMBACKDROP_TYPE` + `DwmExtendFrameIntoClientArea`），原生回报 `backdrop` 后 Flutter 才改用半透明底色；偏好设置可关闭。
- **拖拽唤出与防误触**：通过 `IsExternalOleDragActive()`（检测其他进程的 `CLIPBRDWNDCLASS` OLE 拖放捕获，纯框选文字不会触发）在拖动文件或选中文字时**立即**弹出边缘引导条，靠近引导条后自动展开抽屉，松手即收起（与 macOS 体验一致）；`OnTimer`、`WM_ACTIVATE`、`kOutsideClickMessage` 均带 `!IsOleDragActive()` 守卫，防止从抽屉拖出文件时中途收起。
- **剪贴板与文件 (`drawer_files.cpp`)**：`CF_HDROP` + `Preferred DropEffect` 多文件复制（跳过失效路径）、WIC 截图保存（由启动阶段 `pruneClipboardFiles` 排除抽屉保留路径后清理超 24h 旧缓存）、`SHOpenFolderAndSelectItems` 定位文件、PowerShell `.NET ZipFile`（UTF-8 编码，回退绝对路径 `%SystemRoot%\System32\tar.exe`）打包文件夹。
- **安装、升级与卸载 (`DropDrawer.iss`)**：
  - 处理 `WM_QUERYENDSESSION` / `WM_ENDSESSION` 及自定义退出消息 `kQuitMessage (WM_APP + 2 = 0x8002)`。
  - 安装器在 `PrepareToInstall` 与卸载 `usUninstall` 中主动向 `FLUTTER_RUNNER_WIN32_WINDOW` / `DropDrawer` 发送 `$8002` 并等待互斥体释放，彻底解决托盘驻留态覆盖升级/卸载文件占用问题；卸载后清理 `HKCU\...\Run\DropDrawer` 与 `HKCU\Software\DropDrawer`。

---

## 5. 移动端原生层 (`com.dropdrawer/mobile`)

界面层面：手机端跟随系统浅色/深色模式（`MacPalette.use`），按钮、标题栏、分段控件等使用触控尺寸（`UiDensity`）；Android 上开关、确认对话框、加载指示和点击水波纹使用 Material 风格，系统返回键会先退出二级页面、多选和搜索。

Dart 侧通过 [drawer_window_service.dart](../app/lib/services/drawer_window_service.dart) 在 iOS / Android 上接入 `com.dropdrawer/mobile` MethodChannel：

- **Android (`app/android/`)**：
  - `AndroidManifest.xml` 注册 `ACTION_SEND` / `ACTION_SEND_MULTIPLE` Intent 接收其他 App 分享的文件、图片、视频与文本，并配置 `FileProvider`（`res/xml/file_paths.xml`）和网络/局域网组播权限。
  - `MainActivity.kt` 实现 `consumePendingShares` / `onSharedPayload`、`shareFiles` / `shareText`、`saveToGallery`（Android 10+ `MediaStore` 零存储权限写入 `Pictures/DropDrawer` 或 `Movies/DropDrawer`）、`openExternalUrl`（支持 Google Drive OAuth）与 `readClipboard`（支持图片 URI 与文本）。
  - `.github/workflows/android-apk.yml` 使用 `cargo-ndk` 编译 `arm64-v8a` & `armeabi-v7a` 的 `libdropdrawer_p2p.so` 打包进 APK。
- **原生 Swift iOS (`apple/`)**：
  - `apple/DropDrawerCore`：Swift Package，封装 REST 流式上传/分块下载（带真实底层取消与原子替换）、WebSocket 指数退避重连、Keychain + App Group (`group.com.dropdrawer.shared`) 持久化与同步会话恢复（冷启动无登录页闪烁），以及 `DropDrawerP2P.xcframework`（`scripts/build_apple_p2p.sh`）C-ABI 桥接。
  - `apple/DropDrawerIOS` & `apple/DropDrawerShareExtension`：由 `apple/project.yml`（XcodeGen）生成，支持系统 QuickLook、相册 `FileRepresentation` 零全量内存导入、`CGImageSource` 异步降采样缩略图缓存、发送进度/取消与本地缓存清理。
- **旧版 Flutter iOS 兼容层 (`app/ios/`)**：保留 `DropDrawerMobileBridge` 与 `scripts/build_ios_p2p.sh` 作为兼容参考。
