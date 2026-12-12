# 团队抽屉设计（路线图 #23）

状态：服务端第 1–3 阶段已实现（`crate::access`、`routes/teams.rs`、团队条目，测试在 `crates/server/tests/teams.rs`）；Flutter 客户端（`ui/teams_view.dart`、`ui/space_bar.dart`、`state/drawer_controller_teams.dart`）和 iOS 客户端（`DropDrawerStore+Teams.swift`、`Views/TeamsView.swift`，`dropdrawer://team` 链接先确认再加入）已实现；第 5 阶段（团队后端与限额）未做。第一版团队条目暂用放入者自己的存储和限额。外链品牌页（#25）和分档收费（#24）的「按团队计费」都建在它上面。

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
| `POST /api/teams` 创建 | 任何用户（受 `policy` 限额，见 #24） |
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

- 团队条目用团队默认后端；团队没有后端时用服务端默认存储，按团队计入限额（`policy.rs` 现在按用户合并限额，要加一个按团队的版本）。
- 条目数、单文件大小、总容量对团队单独设上限，`ClientConfig` 下发当前空间的限额。

## 8. 客户端

- **Flutter**（`drawer_controller.dart` 先拆分，见工程债）：抽屉顶部加空间切换「个人 / 团队名」；当前空间存在内存，重开回到个人（与 `sendTargets` 一致）。团队管理页：成员、邀请、角色、审计。
- **iOS**（`DropDrawerStore.swift` 同样先拆）：首页导航栏标题变成空间菜单。
- **分享扩展 / 「发送到」**：默认放进个人空间，菜单里可选团队。

## 9. 与端到端加密（#22）的关系

团队有自己的团队密钥 TK，用每个成员设备的公钥封装；成员加入时由管理员的设备封装下发，移除成员时轮换 TK。团队上线时先不支持加密，团队条目在第一版保持明文，界面注明。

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
