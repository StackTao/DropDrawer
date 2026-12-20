# 团队抽屉设计（路线图 #23）

状态：第 1–5 阶段都已实现。服务端：`crate::access`、`routes/teams.rs`、团队条目、团队存储与限额（测试在 `crates/server/tests/teams.rs`、`team_storage.rs`）。Flutter：`ui/teams_view.dart`、`ui/space_bar.dart`、`state/drawer_controller_teams.dart`。iOS：`DropDrawerStore+Teams.swift`、`Views/TeamsView.swift`，`dropdrawer://team` 链接先确认再加入。分档收费（#24）的「按团队计费」和外链品牌页（#25，见第 12 节）都建在它上面。

## 1. 目标

- 一个团队有一个共享抽屉：成员放进去的条目，所有成员的所有设备都能看到、下载、转发。
- 团队可以有自己的云盘后端，条目用团队的存储和限额，不占成员个人的。
- 个人抽屉不受影响：不加入团队的用户什么都不用改，接口和数据保持兼容。

**不做**：团队内的文件夹 / 权限树、文档协作编辑、跨团队共享。团队之间完全隔离。

## 2. 概念

| 名称 | 说明 |
| --- | --- |
| 空间（space） | 条目所属的范围：个人（`user_id`）或团队（`team_id`），二者只能有其一 |
| 角色 | `owner`（唯一，可转让）、`admin`（管成员、后端、审计）、`member`（读写条目、建分享） |
| 设备 | 仍属于个人账号。一台设备同时能看到个人空间和所在团队的空间 |

## 3. 数据模型

```sql
CREATE TABLE teams (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    owner_user_id TEXT NOT NULL REFERENCES users(id),
    created_at TEXT NOT NULL
);
CREATE TABLE team_members (
    team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role TEXT NOT NULL,              -- owner / admin / member，存字符串，未知值按 member
    joined_at TEXT NOT NULL,
    PRIMARY KEY (team_id, user_id)
);
CREATE INDEX idx_team_members_user ON team_members(user_id);
CREATE TABLE team_invites (
    digest TEXT PRIMARY KEY,         -- 邀请码的 SHA-256，明文只出现在链接里
    team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    max_uses INTEGER NOT NULL,
    used_count INTEGER NOT NULL DEFAULT 0,
    expires_at TEXT NOT NULL,
    created_by TEXT NOT NULL
);
CREATE TABLE team_audit_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
    at TEXT NOT NULL,
    actor_user_id TEXT NOT NULL,
    action TEXT NOT NULL,            -- item.add / item.remove / share.create / member.add ...
    target TEXT,
    detail TEXT                      -- 不含文件内容和文字条目正文（与 4b/4h 一致）
);
ALTER TABLE drawer_items ADD COLUMN team_id TEXT REFERENCES teams(id) ON DELETE CASCADE;
ALTER TABLE storage_backends ADD COLUMN team_id TEXT REFERENCES teams(id) ON DELETE CASCADE;
ALTER TABLE share_links ADD COLUMN team_id TEXT REFERENCES teams(id) ON DELETE CASCADE;
CREATE INDEX idx_drawer_items_team_created ON drawer_items(team_id, created_at DESC);
```

- 团队条目的 `user_id` 仍填**放入者**（审计和「谁放的」展示用），归属由 `team_id` 决定。
- 团队后端的 `user_id` 填创建它的管理员；`config_json` 照样经 `secret_box` 加密（4a），附加认证数据仍是表名 + 行 ID。
- 删除团队级联删除条目、后端和分享；云端对象由现有的条目删除流程清理（先列出再删行），不能只靠外键。

## 4. 权限：唯一的入口

现在 `db.rs` 里约 150 处按 `user_id` 过滤，路由里各自调用。全部改成「用户或其团队」最容易漏，所以先收口再扩展：

1. **新增 `crate::access`**，提供
   ```rust
   pub enum Space { Personal(String), Team(String) }
   pub struct Access { user_id: String, teams: HashMap<String, Role> }
   impl Access {
       fn can_read_item(&self, item: &DrawerItem) -> bool;
       fn can_write_space(&self, space: &Space) -> bool;
       fn can_manage_team(&self, team_id: &str) -> bool;
   }
   ```
   `Access` 在请求开始时按 `AuthUser` 查一次 `team_members`，放进请求扩展里。
2. **第一步只重构不加功能**：把 `get_drawer_item(item_id, user_id)` 这类调用改成「按 ID 取，再 `access.can_read_item`」，个人空间行为不变，全部现有测试必须照常通过。
3. **第二步才加团队**：列表接口加 `?space=personal|team:<id>`，默认个人，旧客户端不传就和现在一样。

`AuthUser` 本身不带团队（令牌按账号签发，4k）：成员被移除后，下一个请求就失去访问权，不用等令牌过期。

## 5. 接口

| 接口 | 权限 |
| --- | --- |
| `POST /api/teams` 创建 | 任何用户；开启计费时要求套餐包含团队功能，并受 `max_teams` 限制（`policy::ensure_team_creation`，见 docs/BILLING.md） |
| `GET /api/teams` 我所在的团队及角色 | 登录 |
| `PATCH /api/teams/{id}` 改名 | admin |
| `DELETE /api/teams/{id}` | owner |
| `POST /api/teams/{id}/invites` 生成邀请链接 `dropdrawer://team?server=…&code=…` | admin |
| `POST /api/teams/join` 凭邀请码加入 | 登录；按账号和 IP 限流，同 4j |
| `DELETE /api/teams/{id}/members/{user}` | admin（不能移除 owner）；本人可退出 |
| `PATCH /api/teams/{id}/members/{user}` 改角色 | owner |
| `GET /api/teams/{id}/audit` | admin |
| 现有条目、后端、分享接口 | 加 `space` 参数 |

客户端只接受与当前登录服务器一致的邀请链接，做法同 `PairTarget.matches`。

## 6. 广播与推送

- `state.rs` 现在按 `(user_id, device_id)` 保存连接。团队条目变更时，向每个成员的在线设备发 `ItemAdded` / `ItemRemoved`，事件里带 `team_id`。
- 加入或被移出团队时，给该用户的设备发 `TeamsChanged`，客户端重新拉团队列表；被移出时本地删除该团队条目的缓存（已下载到本机的文件保留）。
- `target_device_ids`（4k）对团队条目没有意义，团队条目一律投递给全体成员，创建时忽略该字段。
- 推送（4b）：发给团队其他成员处于后台的设备，正文仍只有设备名（加上成员名）和文件名。
- P2P：团队条目的源设备可能属于别人。下载计划要允许给**同团队**成员的设备签发 `transfer_token`；令牌仍绑定请求方节点 ID。副本匹配（同账号副本）不跨账号。

## 7. 限额与存储

- **归属键**：存储后端属于一个 owner：个人是用户 ID，团队是 `team:<id>`（`db::team_owner`）。`db/backends.rs` 里所有按 owner 的查询都只匹配其中一种，所以个人列表看不到自己恰好拥有的团队后端。团队后端行的 `user_id` 填团队所有者（满足外键），转让所有权时一起改；`team_id` 列外键级联删除。
- **接口**：现有 `/api/storage…` 加 `?space=team:<id>`：成员可列出，管理员才能新建、修改、删除、设默认、检测，变更写进团队审计（`storage.create` / `storage.delete`）。Google 登录授权只连接个人网盘，团队模式下客户端不提供。
- **上传**：`AppState::resolve_upload_backend` 决定去向：团队条目只用团队的后端（请求里给的个人后端被忽略），没有就自动建团队的服务器本地存储（目录 `team-<id>`，对象键也以它开头）。读取用 `db.get_item_backend`：团队条目接受团队后端，也接受放入者的个人后端（团队存储上线前的旧条目）。
- **限额**：`limits.max_items_per_team`（个人条目数不再计入团队条目）和 `limits.team_local_quota_bytes`（团队的服务器本地配额，留空沿用每用户默认配额），在管理端「配额与限制」里设置。
- **客户端**：「云盘与存储」跟随当前空间，在团队抽屉里显示团队的存储；非管理员只读提示。

## 8. 客户端

- **Flutter**（`drawer_controller.dart` 先拆分，见工程债）：抽屉顶部加空间切换「个人 / 团队名」；当前空间存在内存，重开回到个人（与 `sendTargets` 一致）。团队管理页：成员、邀请、角色、审计。
- **iOS**（`DropDrawerStore.swift` 同样先拆）：首页导航栏标题变成空间菜单。
- **分享扩展 / 「发送到」**：默认放进个人空间，菜单里可选团队。

## 9. 与端到端加密（#22）的关系

团队所有者先在本机开启并解锁个人端到端加密，妥善保管恢复码，再从团队详情开启团队加密。开启后不能回退，旧明文条目保持原状。新条目沿用 DDE1，文件名、正文和缩略图在本机加密。个人密钥轮换只处理个人抽屉。

1. 成员先解锁自己的个人加密。管理员在团队详情刷新设备，与成员通过其他可信渠道核对用户名、设备名和指纹，再批准该设备。获批设备可以解密历史加密条目。每台设备单独批准。尽快批准第二台管理员设备。转让所有权之前，新所有者必须至少有一台已获授权的设备。
2. `GET /api/teams/{id}/keys` 返回版本、待轮换标记和本账号的设备密钥封装。管理员还可查看其他成员的设备公钥。客户端随机生成 TK，使用各设备公钥分别封装。签发者另存一份以当时个人 AK 封装的恢复副本。该副本仅对签发账号可见，个人 AK 更换后不保证可用。设备私钥和明文 TK 不上传。客户端退出登录时清空内存中的 TK。
3. `POST /api/teams/{id}/keys` 按 `expected_epoch`、当前角色、设备及公钥核对变更。未开启时只接受明文。开启后新增条目必须由获批设备提交当前版本的密文。直传挑战带团队 ID，双方用 TK 计算响应。外链继续使用独立链接密钥。
4. 成员退出、被移除或账号删除时，数据库级联删除授权并标记 `rotation_pending`。此时拒绝新写入。在线且持有旧 TK 的管理员设备收到团队变动或刷新时，生成新 TK 和轮换证明，为仍获批的设备重新封装，并重新封装所有加密条目的 CK。服务端在一个事务里核对设备和完整条目集合，提交后才恢复写入。保有上一版 TK 的客户端校验轮换证明。遇到并发修改时刷新重试。
5. 轮换不会收回成员之前保存的数据、密钥或已发出的外链。若失去所有有权轮换的设备和可用备份，服务端无法恢复密钥。加密团队需要配套新版客户端与服务端，建议先在测试团队演练授权、退出和恢复。

## 10. 分阶段

1. **权限收口**：`crate::access`，重构现有调用，不改行为。
2. **团队与成员**：数据表、团队接口、邀请、审计；服务端集成测试。
3. **团队条目**：`space` 参数、广播、推送、下载计划跨成员。
4. **客户端**：Flutter 和 iOS 的空间切换与团队管理。
5. **团队后端与限额**，之后接 #24 计费和 #25 品牌页。

## 11. 测试重点

- 非成员读、删、分享团队条目全部 404（不暴露存在与否）。
- 被移除的成员下一个请求即失去访问；WebSocket 收到 `TeamsChanged`。
- member 不能邀请、不能改角色；admin 不能移除 owner；owner 不能退出（必须先转让）。
- 删除团队清理云端对象。
- 个人空间的所有现有测试不改即通过。

## 12. 外链品牌页（#25）

团队管理员可以给团队条目生成的外链分享页设置显示名称、主色、背景色、Logo 和自定义域名。只有团队所有者的套餐含 `brand_page`（计费关闭时所有团队都可以）才生效；套餐到期或降级后已保存的设置保留，分享页回到默认样式，Logo 地址返回 404。

- **数据**：表 `team_branding`（`db/branding.rs`），随团队级联删除。修改记入团队审计（`branding.update`、`branding.logo`）。
- **校验**（`crate::branding`）：颜色只接受 `#rrggbb`；名称最多 40 个字符，插入页面前 HTML 转义；Logo 只接受 PNG、JPEG、WebP（按文件头判断，不接受 SVG），不超过 256 KB，以 `nosniff` 和 `sandbox` CSP 返回；域名必须是带字母顶级域的主机名，不能是本服务器的公网地址、预览源或请求所用的地址，同一域名只能属于一个团队（`409`）。
- **接口**：`GET /api/teams/{id}/branding`（成员）、`PUT`（管理员）、`PUT|DELETE /api/teams/{id}/branding/logo`（管理员，请求体是图片原始字节）、公开的 `GET /api/branding/{team}/logo`。
- **分享页**：`public_share_page` 按分享找到团队，替换 `__BRAND__`、`__BRAND_LOGO__`、`__BRAND_CSS__`。个人分享不受影响。
- **自定义域名**：`branding::domain_guard` 按 `Host` 分流。命中某个团队的域名时，只放行这个团队的 `/s/{code}`、`/api/s/{code}/…`，以及分享页要用的 `/api/preview/…`、`/api/branding/…`、`/api/share-peer…` 和默认 Logo，其余一律 404。域名到团队的映射缓存在内存，修改品牌或删除团队时清空。HTTPS 证书和 DNS 由部署方负责（反向代理按域名签发证书）。
- **客户端**：Flutter `ui/team_branding_view.dart`、iOS `Views/TeamBrandingView.swift`，从团队详情页进入；iOS 从相册选图，转成 PNG 并缩小到 256 KB 以内再上传。
- **测试**：`crates/server/tests/team_branding.rs`。
