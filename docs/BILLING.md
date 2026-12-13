# 托管服务分档收费

自托管时不需要任何配置：计费默认关闭，所有账号使用「功能与限额」里的全站设置，所有功能都可用。托管服务在管理端「套餐与收费」里开启。

## 套餐与权益

- 套餐存在运行时设置 `RuntimeSettings.billing` 里（和其他设置一样加密保存），只能经 `/api/admin/billing` 由超级管理员修改。
- 每个套餐有 ID、名称、每期价格（`price_cents`，最小货币单位）、每期天数、可选的 Stripe 价格 ID、限额和功能开关。最多一个默认套餐，它不能购买。
- 生效顺序（`crate::billing::for_user`）：
  1. 计费关闭，或既没有有效订阅也没有默认套餐：使用全站设置，团队和品牌页都可用。
  2. 有未到期的订阅，且套餐还在设置里：使用这个套餐。
  3. 否则使用默认套餐。
- 套餐里留空的限额沿用全站设置。外链最长有效期取套餐与全站上限中较小的一个，因为全站上限属于防滥用策略。管理员给单个用户设置的配额仍然优先。
- 团队的条目上限和存储空间按团队所有者的套餐计算（`for_team`）。创建团队要求套餐包含团队功能，并受 `max_teams` 限制；加入团队不受限制。
- 限额检查都在 `policy.rs`：`ensure_device_slot`、`ensure_item_slot`、`ensure_team_item_slot`、`effective_local_quota`、`share_terms`、`ensure_team_creation`。

## 支付方式

| 方式 | 接口 | 续费 | 回调验证 |
| --- | --- | --- | --- |
| Stripe | Checkout（订阅模式）、Customer Portal | 自动续费，由验签后的 invoice.paid 续期，订阅事件只更新取消状态 | `Stripe-Signature` 的 HMAC-SHA256，5 分钟时间窗 |
| 支付宝 | 电脑网站支付 `alipay.trade.page.pay` | 每次付款开通一期 | RSA2 签名，核对 `app_id` 和金额 |
| 微信支付 | APIv3 Native 扫码 | 每次付款开通一期 | 微信支付公钥验签（可核对公钥 ID），APIv3 密钥 AES-256-GCM 解密，核对商户号、AppID 和金额 |

- 回调地址都由管理端填写的公网地址拼出，不采用请求的 `Host`：`/api/billing/webhooks/{stripe,alipay,wechat}`。
- 签名和解密用 `ring`（`billing/crypto.rs`）。测试密钥在 `billing/testdata/`，只用于测试。
- 支付密钥只在服务器上，管理端只看到「已设置」；保存时留空表示保留原值。

## 订单与幂等

- 下单（`POST /api/billing/checkout`）先写 `billing_orders`，订单号是 32 位十六进制，满足微信支付 `out_trade_no` 的长度限制。每个账号每小时最多 10 单。已有自动续费的 Stripe 订阅时所有渠道均暂停下单。Stripe 套餐必须配置与 Stripe 价格一致的正数金额和币种。Stripe Webhook 需订阅 checkout.session.completed、checkout.session.async_payment_succeeded、invoice.paid 和 customer.subscription.*。
- 回调在一个事务里先记录 `(provider, event_id)` 到 `payment_events`，已记录的事件、已支付的订单都不再生效。金额与订单不符、订单不存在时回滚并返回 409，让对方稍后重试。
- 同一套餐再次付款时，时长从原到期时间往后叠加；换套餐从付款时起重新计算。
- 付款生效后向该账号的设备发 `config_changed`，客户端重新读取 `/api/client/config`。
- 微信支付的二维码页 `/billing/pay/{id}?k=…` 凭下单时生成的随机密钥访问，不需要登录，没有脚本（每 5 秒刷新一次），付款后显示成功。`/billing/return` 只提示回到应用，不显示订单信息。

## 用量

`GET /api/billing` 返回当前权益和用量：设备数、条目数、云端占用、创建的团队数、本月中继流量。默认按客户端成功发送的中继字节累计到 `relay_usage_monthly`。新版按传输时采样的实际路径拆分直连和中继字节，跳过断点续传前缀。旧版按最终路径估计。管理端直连率以成功的 P2P 报告为分母，中继流量统计收发两端的报告，和按账号统计的用量口径不同。

### 自建中继按节点计量

在仓库根目录执行 `sh deploy/relay/test-metered.sh` 可在本机验证。脚本和镜像共用同一个补丁脚本，在回环地址的临时端口启动中继，两个客户端互发数据，再通过临时账号验证用量和去重，全程不依赖 Docker。

在 `deploy/relay` 中使用 `compose.baota.yml` 和 `compose.metered.yml`。覆盖文件从校验过 SHA-256 的 iroh-relay 1.5.0 源码构建镜像，在认证后的入站数据报计数点按来源节点累计字节，包括协议开销和重传。每个实例使用独立的持久目录，只有中继进程能写入。将该目录以只读方式挂载给 DropDrawer 服务端，设置其 `DROPDRAWER_RELAY_USAGE_DIR` 为挂载点，并将 `DROPDRAWER_P2P_RELAY_URL` 指向该中继。

```sh
# 保留原部署的 DROPDRAWER_RELAY_CERT_DIR
export DROPDRAWER_RELAY_USAGE_DIR=/srv/dropdrawer/relay-usage
install -d -o 10002 -g 10002 -m 0750 "$DROPDRAWER_RELAY_USAGE_DIR"
docker compose -f compose.baota.yml -f compose.metered.yml up -d --build
```

服务端需要该目录的读取权限，例如把服务端进程加入 GID 10002。中继每 10 秒原子写入 UTC 月份文件 `YYYY-MM.json`，只含节点公钥与累计字节。服务端每 30 秒导入本月增量，事务同时更新水位和账号累计，不再叠加客户端估算。未登记或跨账号重复登记的节点跳过归属。切换计量方式宜从月初开始。中继进程异常退出可能损失最后一个写入周期，设备登记信息来自客户端，统计仅用于展示，不用于扣款或强制限额。

## 客户端

- `/api/client/config` 的 `billing` 只在计费开启时出现：套餐 ID、名称、到期时间、是否有可购买的套餐。
- Flutter 桌面端和 Android 在偏好设置的账号区显示「套餐与用量」，可选择付款方式后在浏览器里完成付款，Stripe 订阅可打开「管理订阅」。
- iOS（原生 SwiftUI 和 Flutter iOS）只显示套餐和用量，不提供购买入口，按 App Store 规则在网页端购买。

## 管理端

「套餐与收费」页：开关、公网地址、币种、套餐编辑、三种支付方式的密钥、回调地址、订阅列表、最近订单，以及按用户 ID 手动开通或取消订阅（`PUT /api/admin/users/{id}/subscription`）。修改和开通都需要超级管理员，并写审计日志（`billing.update`、`billing.grant`）。
