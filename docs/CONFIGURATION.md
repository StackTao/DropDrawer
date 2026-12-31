# 服务端环境变量

直接运行服务端时，进程环境变量优先于工作目录下的 `.env`。设置 `DROPDRAWER_ENV_FILE` 可指定其他文件。[配置示例](../.env.example)可作为起点。生产 Compose 通过 `env_file` 读取共享配置文件，并为容器设置监听地址和数据目录。[生产 Compose 模板](../deploy/compose.baota.yml)

## 服务、存储与代理

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `DROPDRAWER_ENV_FILE` | `.env` | 服务端读取的配置文件路径。 |
| `DROPDRAWER_BIND` | `0.0.0.0:8080` | 服务端监听地址。 |
| `DROPDRAWER_DB_PATH` | `./data/dropdrawer.db` | SQLite 数据库文件。 |
| `DROPDRAWER_P2P_RELAY_URL` | 空 | 客户端自动模式首选的 Iroh 中继，例如 `https://relay.example.com`。填写独立 Iroh 中继的 HTTPS 地址，局域网仍优先直连。留空使用公共中继。 |
| `DROPDRAWER_LOG_FORMAT` | `text` | 服务端日志格式。设为 `json` 时每行一个 JSON 对象，方便日志采集系统解析。任何线程的 panic 都会记一条 `panic` 错误日志，带位置和线程名。 |
| `DROPDRAWER_METRICS_TOKEN` | 空 | 设置后在 `/metrics` 提供 Prometheus 指标（传输次数、成功率、字节数、在线连接），抓取时用 `Authorization: Bearer <令牌>`。至少 24 个字符；留空时 `/metrics` 返回 404。传输上报只含方向、路径、结果、字节数及大小区间、耗时、粗略错误码、平台和版本，不含文件名或地址。 |
| `DROPDRAWER_SENTRY_DSN` | 空 | 可公开的 HTTPS 项目 DSN，不得包含密码、查询串或片段。登录后由 `/api/client/config` 下发。Flutter 和 iOS 仅在用户打开「发送匿名崩溃报告」后启用，发送事件类别、平台和版本，舍弃原始异常、堆栈和上下文。 |
| `DROPDRAWER_RELAY_USAGE_DIR` | 空 | 只读挂载的自建中继月度节点计量目录。设置后停用客户端上报的账号中继流量累计。部署见 [BILLING.md](BILLING.md)。 |
| `DROPDRAWER_LOCAL_STORAGE` | `./data/blobs` | 服务端本地盘目录。 |
| `DROPDRAWER_LOCAL_MAX_FILE_BYTES` | 空 | 本地盘单文件上限，单位为字节。空表示未配置上限，`10485760` 表示 10 MiB。 |
| `DROPDRAWER_LOCAL_USER_QUOTA_BYTES` | 空 | 默认每用户本地盘配额，单位为字节。空表示未配置默认配额。可在控制台设置用户上限。 |
| `DROPDRAWER_MAX_SPOOL_BYTES` | 留空 | 夸克、百度上传的可选暂存上限，单位为字节。默认按可用临时磁盘空间暂存；显式设置正整数可限制单个暂存文件。 |
| `DROPDRAWER_TTL_CLEANUP_SECS` | `300` | 过期条目、云端缓存和临时 Drive 授权会话的清理间隔，单位为秒，最小为 10。 |
| `DROPDRAWER_CORS_ORIGINS` | 空 | 允许的 API 来源，以逗号分隔。空或 `*` 允许任意来源。管理端 API 仅供同源页面使用。 |
| `DROPDRAWER_TRUST_PROXY` | `false` | 设为 `true` 后，服务端才使用来自私有网络对端的 `X-Forwarded-For` 或 `X-Real-IP` 识别请求来源。管理端也只在此前提下读取代理覆写的 `X-Forwarded-Proto: https` 来设置会话 Cookie 的 `Secure` 属性。只在后端端口仅对可信反向代理开放时开启。`X-Forwarded-For` 只取最后一项（即代理自己追加的地址），前面的项可由客户端伪造，一律忽略；没有该请求头时才读 `X-Real-IP`。代理前面还有 CDN 时，要在代理上把 CDN 传来的真实 IP 还原出来（例如 nginx `real_ip_header`），否则限流会按 CDN 节点的 IP 计算。 |
| `RUST_LOG` | `info` | 日志级别和过滤条件。 |
| `DROPDRAWER_PREVIEW_ORIGIN` | 空 | 分享页交互网页预览使用的独立站点，例如 `https://preview.example.net`。只是初始值，管理端「文件预览」里保存后以管理端为准。必须和主站不同源。 |
| `DROPDRAWER_PREVIEW_BIND` | 空 | 可选的预览专用监听地址，例如 `0.0.0.0:8081`。只能用环境变量设置，修改后要重启。 |

客户端的「P2P 中继」设置留空时采用自动模式，优先使用登录服务器下发的中继。也可为本机填写一个 HTTPS 中继地址覆盖它，重新登录或重启后生效。本机连接首选中继持续失败时，临时改用公共中继。客户端空闲时会重新检查首选中继，首次等待 30 秒，连续失败时逐步延长至最多 5 分钟。确认可连接后自动切回，无需重启。浏览器外链沿用 WebRTC。

### 比较中继线路

在发送端所在网络运行以下命令。第一个参数是当前中继，后面可加其他已获准测试的中继。只传一个地址也能测速。

```bash
cargo run --locked -p p2p-core --example relay_check -- \
  https://relay-a.example.com https://relay-b.example.com
```

- 只接受不带凭据、路径或查询参数的 HTTPS 站点。离线测试可用 `http://127.0.0.1:端口` 或 `http://[::1]:端口`。
- 每条线路测三轮，轮换起始顺序。每轮在本机创建两个临时节点，禁用 IP 直连和公共回退，经指定中继传输并核对 160 KiB 合成数据。每条线路合计上传和下载各 480 KiB，另有协议开销。无需登录，不读取用户文件。
- 按参数顺序编号，分别报告中继上线、节点连接和收全数据耗时。速度包含本机到中继再回到本机的两段链路。请在实际发送端和接收端所在网络分别测量。
- 中继上线限时 8 秒，单轮测量限时 40 秒。限速通知、超时和校验失败都记为无效轮，按零参与三轮中位数计算。至少两轮有效才参与推荐。当前线路可用时，候选线路须在中位数及至少两轮双方均有效的对比中快 20% 以上。没有可用线路时返回非零退出码。
- 工具只输出推荐编号，不更改账号、已运行的客户端或服务器。推荐规则不影响客户端的自动回退策略。

### 交互网页预览

宝塔生产环境推荐使用[独立监听部署指南](PREVIEW_DEPLOYMENT.md)，包含域名规划、Compose 叠加文件、Nginx 配置和回退步骤。下面是复用主监听的简化方案。

**升级前先准备预览域名。** 旧版在分享页中运行 HTML，新版只在独立站点中运行。原分享地址不变。未开启时仍可查看静态 HTML、下载原件和使用其他内置格式。依赖脚本的网页需要完成以下配置。建议在升级前提醒正在使用限次链接的访客保存文件，已打开页面不会自动获得新版逻辑。SQLite 中的有效授权会在升级时保留，只有页面内存中的旧副本和授权无法在刷新后恢复。升级后若旧页面提示预览组件已更新，请先保存原件。

1. 为预览站点配置 DNS 和有效的 HTTPS 证书。推荐独立注册域名，例如主站 `drop.example.com`、预览站点 `preview.example.net`。不要复用登录、管理或其他业务站点。仅换端口不能隔离 Cookie。
2. 复用正在运行的 DropDrawer 服务。Docker 无需第二个容器，也不要另接一份数据库。以下示例适用于主服务映射到 `127.0.0.1:18088` 的部署。在预览域名的 HTTPS 虚拟主机中配置以下规则，保留证书续期路径。主站配置保持不变。

```nginx
location = / {
    proxy_set_header Host $http_host;
    proxy_pass http://127.0.0.1:18088;
}
location = /api/preview/three-0.160.0.js {
    proxy_set_header Host $http_host;
    proxy_pass http://127.0.0.1:18088;
}
location / { return 404; }
```

3. 通过超级管理员进入「文件预览」，启用总开关、HTML 和「允许运行网页脚本」，填写预览站点地址并保存。如设置了「DropDrawer 公网地址」，请填写访客实际使用的分享页来源。地址只填协议、主机和可选端口。反向代理应保留应用返回的 CSP、COOP 和模块的 CORS 响应头。
4. 点击「测试已保存的预览站点」，在打开的页面运行样例。看到模块加载成功和版本 160，说明浏览器已完成新窗口或页内嵌入的通信和隔离渲染。测试不使用真实分享或下载额度。若失败，请检查弹窗权限、证书、两个站点的来源、代理转发和浏览器控制台。直接访问预览域名根路径只会提示从分享页打开。
5. 用普通测试链接验证原有交互网页、重载、下载和返回。微信、QQ 和弹窗被拦截的浏览器可在当前页嵌入独立预览站。请将「DropDrawer 公网地址」设为实际分享来源，并确保代理没有额外禁止该来源嵌入。回退时先关闭脚本开关，保留域名配置及代理路径限制。更换或移除预览域名前先停用旧域名的代理。

若公网使用非默认端口，例如 `https://preview.example.net:8443`，请保留 Host 中的端口。可直接代理到现有服务，也可设置 `DROPDRAWER_PREVIEW_BIND=0.0.0.0:8081`，在 Compose 增加 `127.0.0.1:18089:8081` 映射并重建容器，将上述代理目标改为 `127.0.0.1:18089`。专用监听同样适用于公网标准 443 端口。额外监听使用 HTTP，TLS 在反向代理终止。不要直接暴露容器端口。

预览站点在浏览器内接收网页，保留原件供下载，脚本在受限框中运行。部分浏览器可能允许脚本通过 WebRTC 联网并暴露访客 IP。网络限制不能保证完全离线，也不能阻止网页模仿登录界面。仅运行可信文件，不要输入密码或提取码。

宝塔生产站点可用 [独立 Iroh Compose 配置](../deploy/relay/compose.baota.yml)。将 `deploy/relay/` 放在 `/srv/dropdrawer/relay/`，为 Compose 设置 `DROPDRAWER_RELAY_CERT_DIR` 指向现有 DropDrawer 站点证书目录，并把 `dropdrawer-relay.conf` 装到该站点的 Nginx 扩展目录中。HTTPS 入口使用原站点，中继转发到 `127.0.0.1:13340`。HTTP `/generate_204` 门户探测转发到 `127.0.0.1:13341`。UDP `7842` 提供 QUIC 地址发现。中继自动重载证书文件。先确认 `https://你的站点/healthz` 和实际中继连接可用，再在 API 的 `.env` 设置 `DROPDRAWER_P2P_RELAY_URL` 为站点的 HTTPS 地址。用户在客户端保存的中继地址可覆盖此默认值，并同步到同账号设备；清空地址会恢复部署默认值。重启客户端或重新登录后，P2P 节点使用新的中继。

客户端选择「跟随服务器」时，服务端采用控制台配置的默认保留期，并遵守最长保留期。未配置默认值时采用 7 天。

控制台「存储策略」里的「拦截内网存储地址」默认关闭，方便把 WebDAV、MinIO 等指向局域网 NAS。服务器对不受信任的用户开放注册时请打开它：开启后，用户配置的地址、网盘接口返回的下载和上传地址、以及重定向目标都不能指向本机、内网、链路本地（含云厂商元数据地址 `169.254.169.254`）或其他保留地址，存储地址解析失败时也会被拒绝。

服务端向网盘发出的请求连接超时 15 秒，连续 120 秒没有收到数据会中断；夸克和百度上传时先在系统临时目录暂存整份文件（上限见 `DROPDRAWER_MAX_SPOOL_BYTES`），请为该目录留出足够空间。

## 登录与管理控制台

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `DROPDRAWER_JWT_SECRET` | 自动生成并持久化 | 签发会话的随机密钥。自定义值至少 32 字符，空值使用数据库同目录的 `jwt_secret`。 |
| `DROPDRAWER_SECRET_KEY` | 自动生成并持久化 | 加密数据库里的网盘凭据、控制台保存的 SMTP / OAuth / Turnstile 密钥和管理员两步验证密钥。值为 32 字节（64 位十六进制或 base64，可用 `openssl rand -hex 32` 生成）。空值使用数据库同目录的 `secret_key` 文件。**密钥丢失后这些凭据无法恢复**：备份数据库时要一起备份这个文件（或环境变量），设置后不要更改。 |
| `DROPDRAWER_ADMIN_ENABLED` | `false` | 设为 `true` 启用 `/admin`。旧配置中的 `DROPDRAWER_ADMIN_TOKEN` 仅在未显式配置此开关时作为启用兼容标志，密钥登录已移除。 |
| `DROPDRAWER_ALLOW_REGISTRATION` | `true` | 新部署默认允许注册。设为 `false` 可关闭。 |
| `DROPDRAWER_GOOGLE_CLIENT_ID` | 空 | 用于 Google 账号登录的 OAuth Web 客户端 ID。 |
| `DROPDRAWER_GOOGLE_CLIENT_SECRET` | 空 | 上述 OAuth Web 客户端的密钥。 |
| `DROPDRAWER_GOOGLE_REDIRECT_URI` | 空 | 上述客户端注册的完整回调地址，路径为 `/api/auth/google/callback`。 |

### 管理员账号与恢复

忘记密码或从未亲自设置密码时，在管理端登录页点「忘记密码？」，或在「我的账号」点「验证身份」。若已启用管理员 Google 登录，选择与管理员账号匹配的 Google 账号，并完成已启用的人机验证和两步验证。

验证通过后会打开「我的账号」。请核对账号，在 5 分钟内选择一项操作：

- 设置新密码（至少 10 位）。其他管理会话退出，已有通行密钥保留。
- 直接添加或移除一个通行密钥，无需先设置密码。开始注册就会消耗本次验证，取消后请重新验证。

无法使用 Google 时，可请另一位超级管理员重置密码，或由服务器维护者执行下方命令。两种重置都会撤销已有通行密钥，均不能跳过两步验证。管理端与抽屉客户端账号独立。

使用服务器本机命令创建第一个超级管理员。密码通过标准输入读取：

```bash
IFS= read -r -s admin_password
printf '%s\n' "$admin_password" | dropdrawer-server admin-account 'admin@example.com'
unset admin_password
```

使用相同的服务端环境与数据库路径。Docker 部署可将命令替换为
`docker compose -f deploy/docker-compose.yml run --rm --no-deps -T dropdrawer-server dropdrawer-server admin-account 'admin@example.com'`。
如果账号已存在，命令会更新密码、吊销旧会话并移除该账号的全部通行密钥。原角色与两步验证设置继续有效。

### 管理端通行密钥（Passkey）

1. 用常用的 HTTPS 域名登录管理端，打开「我的账号 → 通行密钥 → 添加」。本机开发可用 `http://localhost`。反向代理须保留原始 Host（含非默认端口）和 Origin，无需单独配置 RP ID。
2. 填写便于识别的名称和当前管理员密码。已开启两步验证时，还需输入一组未使用的动态码。按系统提示保存到设备、密码管理器或支持用户验证和可发现凭据的安全密钥。
3. 下次点「使用通行密钥登录」，选择账号并完成指纹、面容或 PIN 验证。无需再输入账号、密码或动态码。已启用的 Turnstile 仍生效。密码和 Google 登录的两步验证要求不变。

每个管理员最多绑定 16 个密钥。私钥由认证器或密码管理器保管。更换域名、协议或端口后需在新地址重新绑定，请保留备用登录方式。

设备遗失时，在「我的账号」中移除对应密钥，其他管理会话会退出。仅从设备删除密钥不会撤销服务端授权。本人正常修改密码会保留密钥。超级管理员重置该账号密码或本机执行上述账号恢复命令会移除全部密钥。

### 回滚到凭据加密之前的版本

停止应用写入并备份当前数据库、原密钥和环境配置。使用支持加密的服务端生成旧版数据库。

```bash
dropdrawer-server db-export-for-downgrade /private-data/dropdrawer-legacy.db
```

命令沿用 `DROPDRAWER_DB_PATH` 和原密钥，把当前数据导出到一个旧版可读的新 SQLite 文件。目标目录应只对部署管理员和服务账号开放。导出文件以 `0600` 权限创建，包含明文凭据。将旧版服务指向这份新文件后，验证管理端登录及网盘访问，并保留当前加密库及密钥用于恢复。如需保留已登录会话，旧版服务也要继续使用原 JWT 密钥。使用 Docker 时，在停止写入后用原镜像和原数据卷执行导出命令。

### Google 登录与 Turnstile

超级管理员在 `/admin` 的登录设置中维护同一组 Google OAuth Web Client ID、密钥和回调地址。客户端和管理端可分别开启 Google 登录。两者复用 `/api/auth/google/callback`，Google Cloud Console 中的原回调地址继续有效。

管理端只允许已有管理员使用与用户名相同的已验证 Gmail 或 Google Workspace 邮箱登录，首次成功匹配后绑定 Google 账号的唯一标识。账号密码可继续使用，开启了两步验证的管理员仍要输入验证码。

超级管理员可在管理端设置 Turnstile 站点密钥、服务端密钥和允许的主机名。验证覆盖管理端的密码和 Google 登录入口。Cloudflare 不可用或配置有误时，可以在服务器本机运行 `dropdrawer-server admin-disable-turnstile` 后重启服务恢复登录。Docker 部署使用与上文相同的 `docker compose run` 方式执行该命令。

兼容旧部署的 Google 环境变量仅作为首次配置的默认值。确认配置已保存到管理台后，可以移除这些环境变量。Google Drive 存储授权由用户在客户端单独配置。管理台保存的运行时设置存放在 SQLite。[管理端架构](ARCHITECTURE.md#管理控制台-admin)

### Google Drive 存储授权

在 Google Cloud 中启用 Drive API，创建「Web 应用」类型的 OAuth 客户端。把客户端设置页显示的回调地址（例如 `https://drop.example.com/api/oauth/google/callback`）加入已授权的重定向 URI。注意与 Google 登录的 `/api/auth/google/callback` 区分。

在「存储」中填写同一 OAuth 客户端的 Client ID 和 Client Secret，优先选择浏览器授权。手动添加还需填写该客户端签发的 Refresh Token。新增或修改凭据时，服务端先尝试换取访问令牌，失败会保留原配置和默认存储。

- `invalid_client` 表示 Google 未接受客户端凭据。请在 Google Cloud 核对客户端是否仍然存在，检查 Client ID 和密钥是否配套。密钥轮换后可在编辑页更新。若 Client ID 有误或客户端已删除，使用有效凭据新增存储，先保留旧绑定。新客户端可能无法访问旧文件。
- `invalid_grant` 表示授权无效或已过期。请使用原 Google 账号重新授权。浏览器重新授权会核对原文件归属，手动填写令牌时请自行确认账号。

请勿在 Issue、截图或日志中公开密钥、授权码或令牌。参见 [Google OAuth 授权说明](https://developers.google.com/identity/protocols/oauth2/web-server)。

## SMTP

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `DROPDRAWER_SMTP_HOST` | 空 | SMTP 服务器。空值停用环境变量配置的邮件发送。 |
| `DROPDRAWER_SMTP_PORT` | `587` | SMTP 服务端口。 |
| `DROPDRAWER_SMTP_SECURITY` | `start_tls` | 传输方式。支持 `start_tls`、`tls` 和 `none`。 |
| `DROPDRAWER_SMTP_USERNAME` | 空 | SMTP 用户名。 |
| `DROPDRAWER_SMTP_PASSWORD` | 空 | SMTP 密码或应用专用密码。 |
| `DROPDRAWER_SMTP_FROM` | SMTP 用户名 | 发件人邮箱。用户名并非邮箱时需要显式填写。 |
| `DROPDRAWER_SMTP_FROM_NAME` | `DropDrawer` | 发件人显示名称。 |

## 推送通知

配置推送后，有设备往抽屉里放入内容时，服务端会给同一账号下**处于后台或离线**的其他设备发通知（放入内容的那台不发）。退到后台时，进行中的传输可以继续使用实时连接。通知只包含来源设备名和文件名；文字内容只显示「一段文字」，不经过苹果或谷歌的服务器。两种推送都是可选的，没有配置时客户端不会申请通知权限。

改密码、管理员强制下线或停用账号时，被下线设备的推送令牌会一并删除；客户端退出登录时也会注销自己的令牌。

### iOS（APNs）

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `DROPDRAWER_APNS_KEY_PATH` | 空 | Apple Developer →「Certificates, Identifiers & Profiles」→ Keys 里创建的 APNs 密钥文件（`AuthKey_XXXXXXXXXX.p8`）。也可以用 `DROPDRAWER_APNS_KEY` 直接填文件内容（换行写成 `\n`）。 |
| `DROPDRAWER_APNS_KEY_ID` | 空 | 该密钥的 Key ID（10 位）。 |
| `DROPDRAWER_APNS_TEAM_ID` | 空 | 开发者账号的 Team ID。 |
| `DROPDRAWER_APNS_TOPIC` | `com.dropdrawer.ios` | iOS App 的 Bundle ID，用自己的 Bundle ID 重新打包时要改。 |

App 需要在 Apple Developer 里给该 App ID 开启 Push Notifications 能力。App 根据签名描述文件里的 `aps-environment` 选择环境。开发签名的 Release 包也使用沙盒，TestFlight 和 App Store 使用正式环境。App 注册令牌时会把环境告诉服务端。

### Android（FCM）

Android App 不内置 Firebase 项目，而是使用服务端下发的 Firebase 配置，所以每个部署可以用自己的 Firebase 项目：

1. 在 [Firebase 控制台](https://console.firebase.google.com/) 新建项目，添加 Android 应用，包名填 `com.dropdrawer.dropdrawer_app`（不需要下载 `google-services.json`）。
2. 在「项目设置 → 常规」里找到该 Android 应用的 **App ID**（`1:...:android:...`）和 **Web API Key**，在「Cloud Messaging」里找到 **发送者 ID**。
3. 在「项目设置 → 服务账号」里生成新的私钥，得到服务账号 JSON 文件。

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `DROPDRAWER_FCM_SERVICE_ACCOUNT_PATH` | 空 | 服务账号 JSON 文件路径。也可以用 `DROPDRAWER_FCM_SERVICE_ACCOUNT` 直接填 JSON 内容。 |
| `DROPDRAWER_FCM_APP_ID` | 空 | Android 应用的 Firebase App ID。 |
| `DROPDRAWER_FCM_API_KEY` | 空 | Web API Key。 |
| `DROPDRAWER_FCM_SENDER_ID` | 空 | 发送者 ID（项目编号）。 |

只配置了一部分变量时服务端拒绝启动，避免拼写错误导致推送悄悄失效。Docker 部署把密钥文件放进数据目录，路径写成 `/data/<文件名>`。没有 Google Play 服务的手机收不到推送，仍可在打开 App 后正常同步。
