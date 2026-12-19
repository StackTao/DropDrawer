# 云端端到端加密设计（路线图 #22）

状态：第一阶段（加密内核 `crates/p2p-core/src/e2ee.rs`）已实现。第二阶段的服务端已实现：`crate::e2ee`（格式校验）、`db/e2ee.rs`、`routes/e2ee.rs`、配对带密钥、条目的 `encryption` 字段（测试在 `crates/server/tests/e2ee.rs`）。Flutter 和 iOS 客户端已接入（见第 5 节）。第三阶段（分享页在浏览器里解密）已实现（见 4.4 节）。

## 1. 目标与范围

P2P 直连本来就是 iroh QUIC 端到端加密，服务端看不到内容。本设计解决的是**经云端中转的内容**：

| 数据 | 现在 | 加密后 |
| --- | --- | --- |
| 云端文件（`storage_path` 指向的对象） | 明文存在用户自己的网盘或服务端本地目录 | 分块密文 |
| 文字条目 `drawer_items.text_content` | 明文存在 SQLite | 密文（base64） |
| 缩略图 `drawer_items.thumbnail_base64` | 明文 JPEG | 密文（base64） |
| 剪贴板同步 `clipboard_set` | 明文经服务端转发（不落盘） | 密文经服务端转发（4.5） |
| 文件名 | 明文 | 密文（`encryption.sealed_name`），服务端只存占位名 `encrypted` |
| 大小、类型、时间 | 明文 | 大小、时间仍明文；加密文件名的条目不再上报 MIME 类型 |

**不保护**：
- 已被攻破的客户端设备（它本来就持有密钥）。
- 分享页的网页代码：浏览器解密依赖服务端下发的 JS，恶意服务端可以改 JS 偷走 `#k=` 里的密钥。这是网页端到端加密的固有限制，文档和界面都要如实说明；对此敏感的用户只用客户端互传。
- 元数据：大小、条目数量、时间、哪台设备发给哪台设备。

## 2. 算法

只用 WebCrypto 原生支持的原语，保证分享页能在浏览器里解密：

- **内容加密**：AES-256-GCM，分块 1 MiB（`chunk_size` 写在头部，解密方以头部为准）。
- **Nonce**：12 字节 = 7 字节随机前缀（每个文件一个）‖ 4 字节大端块序号 ‖ 1 字节「最后一块」标记（`0x01` 最后一块，否则 `0x00`）。这就是 age / Tink 的 STREAM 构造：截断、重排、删块都会解密失败。
- **附加数据（AAD）**：完整的 17 字节文件头（见下），把方案版本、块大小和前缀绑定进每一块。
- **每个条目一把随机文件密钥（CK，32 字节）**，只用一次，所以不存在 nonce 复用。
- **密钥封装**：用账号主密钥（AK）以 AES-256-GCM 封装 CK（随机 12 字节 nonce，AAD = `"dd-ck-v1\0" ‖ key_id`）。`key_id` 是客户端建条目时随机取的（条目 ID 由服务端分配，那时还不知道），和封装的 CK 一起存在 `encryption` 里。恢复码那份 AK 的 AAD 是 `"dd-ak-recovery-v1\0" ‖ user_id`。
- **设备间传递 AK**：X25519 + HKDF-SHA256 + AES-256-GCM（等同 HPKE base 模式的简化版）。浏览器端不需要这一步。
- **恢复码**：32 字节随机数，显示成 Crockford Base32 分 8 组。恢复码经 HKDF-SHA256 派生成 KEK 来封装 AK。恢复码本身是高熵随机数，不需要 Argon2。

### 2.1 密文格式（`DDE1`）

```
offset  size  内容
0       4     magic "DDE1"
4       1     版本 = 1
5       1     保留 = 0
6       4     chunk_size（大端，字节）
10      7     nonce 前缀
17      ...   密文块：每块 = min(chunk_size, 剩余明文) + 16 字节 GCM 标签
```

每块的 AAD 是完整的 17 字节头部。空文件也有一块（0 字节明文 + 16 字节标签，最后一块标记置 1），这样「被截成空」能被发现。

- 明文大小 `n`、块大小 `c`：块数 `max(1, ceil(n / c))`；密文大小 = 17 + n + 16 × 块数。服务端的大小限额按密文大小算。
- **分段读取**：第 `i` 块的密文在 `17 + i × (c + 16)`。预览要第 `[a, b)` 字节时，客户端取覆盖它的整块密文区间再解密，所以现有 Range 机制（4e）不用改，只是区间要按块对齐。

## 3. 密钥管理

```
账号主密钥 AK（32 字节，只在设备上）
 ├─ 每台设备：X25519 密钥对，私钥在 Keychain / flutter_secure_storage
 │    服务端存「用这台设备公钥封装的 AK」
 ├─ 恢复码封装的 AK（服务端存，可选但强烈建议）
 └─ 每个条目：CK，用 AK 封装后存在 drawer_items.encryption
```

- **开启**：账号第一台开启加密的设备生成 AK 和恢复码，上传「设备公钥封装的 AK」和「恢复码封装的 AK」。界面要求用户确认已保存恢复码。
- **新设备**：扫码登录（4j）批准时，批准方用新设备在 `pair/start` 里附带的 X25519 公钥封装 AK，随 `approve` 上传；新设备 `poll` 取会话时一并取走。配对记录只在内存里，和现在一致。换不了码的设备用恢复码。
- **不用登录密码派生密钥**：服务端在登录时能看到密码，用它派生等于服务端也能派生。
- **移除设备并轮换**：被移除的设备可能已缓存 AK，所以轮换生成新 AK′，用 AK′ 重新封装所有 CK（FFI `rewrap_content_key`，只重写封装，不重加密内容），给留下的设备各发一份，并生成新恢复码（旧恢复码作废）。旧设备仍能解开它已经缓存了 CK 的条目，界面上要说清。
- **轮换证明**：发起轮换的设备附上 `rotation_proof` = HKDF-SHA256(ikm = 旧 AK, salt = `"dd-rotate-v1"`, info = 新 epoch（8 字节大端）‖ 新 AK)（测试向量见 `e2ee_vectors.json` 的 `rotation`）。其他持有旧 AK 的设备在 `state` 里看到 epoch 加一时，先解开自己那份新 AK，用旧 AK 校验证明，通过才换上；不通过（服务端塞进自己的 AK）、或一次跳过多个 epoch 时，扔掉这份密钥、换一对新的设备密钥（服务端随之清掉那份封装），回到等待批准（核对安全码）或输入恢复码。被移除的设备在服务端已没有记录，用原密钥对登记为等待批准。证明不泄露新 AK，被移除的设备拿到它也算不出新 AK。
- **epoch**：本地保存的 AK 带 `account_epoch`（旧数据视为 1）。扫码批准和轮询返回的封装携带 `e2ee_key_epoch`（缺失按 1 处理），过期封装丢弃。新条目、批准别的设备（`PUT …/devices/{id}` 的 `key_epoch`）都用它；与服务端当前 epoch 不一致时服务端返回 409。外链记录创建时的 epoch（`share_links.e2ee_key_epoch`），只有 epoch 等于当前值时客户端才能重算 `#k=`；旧链接仍能被持有完整地址的人打开。
- **服务端从不校验解密**：服务端只存取不透明的字节，不知道密钥对不对。

## 4. 协议与服务端改动

### 4.1 数据表

```sql
-- 账号级：每台设备一份封装的 AK
CREATE TABLE e2ee_device_keys (
    device_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    public_key TEXT NOT NULL,        -- base64 X25519 公钥
    wrapped_account_key TEXT,        -- base64，空表示待批准
    key_epoch INTEGER NOT NULL,      -- 轮换后加一
    updated_at TEXT NOT NULL
);
CREATE TABLE e2ee_accounts (
    user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    key_epoch INTEGER NOT NULL,
    recovery_wrapped_key TEXT,       -- base64，恢复码封装的 AK
    created_at TEXT NOT NULL
);
ALTER TABLE drawer_items ADD COLUMN encryption TEXT;  -- JSON，空表示明文
ALTER TABLE share_links ADD COLUMN encrypted INTEGER NOT NULL DEFAULT 0;
```

`drawer_items.encryption` 的 JSON（`protocol::ItemEncryption`）：

```json
{ "scheme": "dde1", "chunk_size": 1048576, "key_epoch": 3,
  "wrapped_key": "<base64: nonce ‖ 密文 ‖ 标签>", "key_id": "<随机 ID>", "plain_size": 12345 }
```

外链（第三阶段）：`share_links.e2ee_key_id` 是链接密钥的 ID，`share_link_items.wrapped_key` 是每个加密条目用链接密钥封装的 CK（迁移在 `db/e2ee.rs`）。

封装后的 AK 和 CK 本身就是密文，不需要再经 `secret_box`（4a 只针对服务端自己的凭据）。

### 4.2 接口

- `GET /api/e2ee/state`：`enabled`、`key_epoch`、`recovery_wrapped_key`，以及 `devices`（每台登记过公钥的设备：`device_id`、`device_name`、`public_key`、`wrapped_account_key`，后者为空表示等待批准）。
- `POST /api/e2ee/enable`：首次开启，提交 `device_id`、本设备公钥、封装给本设备的 AK（`wrapped_account_key`，80 字节）、恢复码封装的 AK（`recovery_wrapped_key`，60 字节）。已开启时返回 409，设备不是本账号的返回 404。
- `PUT /api/e2ee/devices/{id}`：`{public_key, wrapped_account_key?}`。只带公钥是这台设备登记自己、等待批准（换了公钥会清掉旧的那份 AK）；带 `wrapped_account_key` 是另一台设备批准它，或它自己用恢复码解开后写回。批准时公钥必须和登记的一致，否则 409（设备期间换了密钥）。账号未开启时带 AK 返回 409。
- 每次变化给本账号所有设备发 `e2ee_changed`，客户端重新取 `state`。
- `GET /api/e2ee/items`：本账号个人抽屉里每个加密条目的 `{id, key_id, wrapped_key}`，供轮换。
- `POST /api/e2ee/rotate`：`{expected_epoch, recovery_wrapped_key, rotation_proof, devices: {device_id: 封装给它的新 AK}, items: {item_id: 新封装的 CK}}`，一个事务（请求体上限 32 MiB、最多 10 万个条目）。`expected_epoch` 不是当前值、`items` 与当前加密条目集合不完全一致时 409（客户端重取后重试）；`devices` 里有未登记的设备 404、为空 400。不在 `devices` 里的已有密钥设备记录被删除，等待批准的保留。成功后 epoch 加一，替换恢复码封装和轮换证明，广播 `e2ee_changed`。`state` 返回最近一次的 `rotation_proof`。
- 配对：`pair/start` 加可选 `e2ee_public_key`，`inspect` 原样返回给批准方；`approve` 加可选 `e2ee_sealed_key`（只在请求带了公钥时保存）；`poll` 的会话里带回 `e2ee_sealed_key`。字段都可选，旧客户端不受影响。批准方应在界面上显示公钥的短指纹，让用户和新设备上显示的核对，防止服务端换掉公钥。

### 4.3 条目与上传

- `CreateDrawerItemRequest` 加可选 `encryption`。有它时 `size` 是**密文大小**（服务端的上传校验、限额和 Range 都按它算，不用改），明文大小放在 `encryption.plain_size`，界面显示它。服务端检查 `size` 恰好等于 `plain_size` 按 `chunk_size` 加密后的大小、`key_epoch` 是账号当前的、`wrapped_key` 是 60 字节，文字和缩略图是 `DDE1` 开头的 base64。加密团队以独立的 TK 和团队版本代替 AK 和账号版本，见 [团队密钥](TEAMS.md#9-与端到端加密22的关系)。
- 去重：`UploadPlan::AlreadyCached` 现在按 `content_sha256` 判断。加密后每次 CK 不同，密文不同，自然不会和明文或其他加密条目命中，不用特殊处理；`content_sha256` 一律是密文的摘要。
- `blake3_hash`（P2P 副本匹配用）对加密条目改成「用 AK 派生的键做 keyed BLAKE3」，同账号设备仍能匹配副本，服务端看不出两个条目内容相同。P2P 本身传明文（链路已加密），接收方按明文 BLAKE3 校验，这个值由发送方在令牌里给。
- `text_content`、`thumbnail_base64` 对加密条目存 `DDE1` 密文的 base64。服务端的文字长度限额按密文算。
- 加密条目的上传大小必须等于条目的 `size`（`routes/items.rs::encrypted_size_matches`，流式上传、直传计划和直传确认都查）：客户端出错把明文传上来时被拒绝，不会存进别的设备要解密的条目。
- 文件名：客户端用条目自己的 CK 加密文件名（`encrypt_bytes`），放在 `encryption.sealed_name`（≤ 2048 字符，`DDE1` base64），条目的 `name` 填占位名 `encrypted`（`protocol::SEALED_FILE_NAME`），不带 `mime_type`；服务端收到 `sealed_name` 时也强制改成占位名、去掉类型。客户端解开后显示真名，没有 AK 时显示「加密文件」。
- 推送（4b）和下载提醒：加密文件名的条目只说「一个文件」；外链下载提醒在第一个文件名加密时不带名称。
- 外链：分享页从 `encryption.sealed_name` 解开文件名；分享主人没起标题时（`meta.titled` / 列表的 `titled` 为假），服务端给的名称以占位名开头，分享页和客户端外链列表用解开的名字重新拼。

### 4.4 外链分享

- 链接密钥 SK = HKDF-SHA256(ikm = AK, salt = `"dd-share-key-v1"`, info = 分享密钥 ID)，ID 由客户端随机生成（FFI `new_share_key`）。有 AK 的设备都能凭 ID 重新算出 SK（`share_key`），所以外链列表里的旧链接仍能复制出完整地址，SK 本身不存任何地方。
- 创建分享时客户端一步提交 `e2ee: { key_id, items: { item_id: 封装后的 CK } }`（`wrap_for_share`，AAD = `"dd-share-v1\0" ‖ key_id ‖ "\0" ‖ item_id`，测试向量见 `e2ee_vectors.json` 的 `share`）。服务端（`crate::e2ee::check_share_keys`）要求每个加密条目恰好一个 60 字节的封装密钥、普通条目没有；缺了就 `400`。没有 AK 的设备不能为加密条目生成外链。
- SK 只放在客户端拼出的链接 `#k=<base64url>` 里（Flutter `shareLinkUrl`、iOS `E2eeSession.shareAddress`），浏览器不会把片段发给服务端。`/api/s/{code}/meta` 对加密条目给出明文大小和 `encryption: { chunk_size, stored_size, key_id, wrapped_key }`，`wrapped_key` 是用 SK 封装的那份，用 AK 封装的那份不出现在公开接口里；加密文字的 `text_content` 是密文。
- `public_share.html` 读到 `#k=` 后立刻 `history.replaceState` 去掉它，只留在本页内存里（刷新页面会丢失，页面会提示重新打开完整链接）。没有 `#k=` 或解不开时提示原因，加密条目不能复制、预览或下载。
- 下载：`routes/preview/e2ee.mjs` 的 `readSealed` 边下载边解密；浏览器支持 `showSaveFilePicker` 时直接写到用户选的文件，否则攒成 Blob 再保存。截断、多余字节或任一块被改都会失败。
- 内置预览：整份读取、解密成 Blob 后交给现有查看器；不做分段读取，所以媒体和压缩包只在整份大小限制内预览。
- **禁用**：设备直传给浏览器（`browser_share.rs`：中转时服务端会看到明文）、外部预览服务和 WOPI（`preview_external.rs`）、取件码（4l：`/p` 跳转会丢掉 `#k=`，6 位码熵太低，不能当密钥），服务端缩略图。交互 HTML 仍按管理端设置在独立预览源里运行：内容在浏览器里解密后才交给外壳，不经过服务端。
- 举报（`share_reports`）照常可以停用链接；按内容哈希屏蔽（`blocked_content`）对加密条目无效，管理端要标明。

### 4.5 剪贴板

- 账号开启加密后，剪贴板文字以 `ClipboardSet { text, sealed: true }` 发送：`text` = base64(salt(16) ‖ `DDE1`)，密钥 = HKDF-SHA256(ikm = AK, salt = `"dd-clip-v1"`, info = salt)，块大小 64 KiB（FFI `clipboard_seal` / `clipboard_open`，测试向量见 `clipboard`）。
- 服务端（`crate::clipboard::relay`）只检查格式和长度：开启加密的账号只转发 `sealed` 的文字，未开启的只转发明文，不符合的丢弃。转发事件带同样的 `sealed`。
- 没有 AK 的设备不发送；收到解不开的文字直接丢弃。

## 5. 客户端

- **Rust 内核**：`e2ee.rs` 提供分块加解密、CK/AK 封装、X25519 封装、恢复码编解码，经一个 FFI 入口 `dropdrawer_p2p_e2ee(req_json)` 导出（`ffi/e2ee.rs`，按 `op` 分派：`new_account`、`device_keypair`、`seal`、`open`、`recover`、`new_content_key`、`unwrap_content_key`、`encrypt_file`、`decrypt_file`、`encrypt_bytes`、`decrypt_bytes`、`encrypted_len`、`fingerprint`、`new_share_key`、`share_key`、`wrap_for_share`、`rewrap_content_key`、`rotation_proof`、`verify_rotation`、`clipboard_seal`、`clipboard_open`；密钥和小段数据用 base64）。新增操作不用新增符号。Flutter 和 iOS 都调它，不各写一份。
- **大文件**：FFI 按文件路径加密到临时文件（同卷），不经 Dart/Swift 内存；上传完删临时文件。解密也是写同卷临时文件再原子改名（沿用第 7 条）。
- **Flutter**（已完成）：
  - `state/e2ee_session.dart` 持有本设备的密钥和账号状态，所有密码学操作都经 `P2pFfiBridge.e2ee`（大文件在后台 isolate 里跑）；`drawer_controller_e2ee.dart` 负责和服务端交互：`refreshE2ee`（登录后和收到 `e2ee_changed` 时运行，登记本设备公钥、取回别的设备交来的 AK）、`enableE2ee`（先存 AK 再通知服务端，返回只显示一次的恢复码）、`recoverE2ee`、`approveE2eeDevice`。
  - AK 和设备私钥存 `flutter_secure_storage`（`services/e2ee_key_store.dart`，按服务器和账号分开，写入后读回核对）；退出登录时删除。
  - 状态就绪且在个人抽屉时，新文字、文件和缩略图都加密；加密文字的条目名统一叫「文字」，不带内容。上传时先把文件加密到应用支持目录再传，传完删除；云端下载先落到目标目录里的隐藏文件，解密到另一个隐藏文件再 `rename` 到目标路径（第 7 条）。P2P 仍传明文。加密条目的下载计划只给有 AK 封装的设备发 P2P 挑战（`ak1:<UUID>`）。两端使用 `base64(HMAC-SHA256(AK, UTF8("dd-pull-v1:<item_id>:<挑战>")))` 作为原生传输令牌。
  - 条目到达时（列表、WebSocket、新建）用 AK 解开文字和缩略图；没有 AK 时显示「已加密，这台设备还没有密钥」，大小显示 `plain_size`。
  - 扫码配对时新设备在 `start` 里带公钥，等待页显示它的安全码；批准的设备显示同一个安全码，确认后把 AK 封装给它。
  - 设置页「端到端加密」（`ui/e2ee_view.dart`）：开启、输入恢复码、批准等待中的设备（显示安全码）。
- **iOS**（已完成，与 Flutter 行为一致）：
  - `E2ee.swift`：模型、`E2eeCrypto`（直接调 `dropdrawer_p2p_e2ee`，无状态，大文件在后台任务里跑）、`E2eeSession`、`KeychainE2eeKeyStore`；`APIClient+E2ee.swift`；`DropDrawerStore+E2ee.swift`；设置页 `E2eeView.swift`。
  - 密钥存本机 Keychain（`AfterFirstUnlockThisDeviceOnly`，写入后读回核对），不放进 App Group，也不像登录令牌那样在模拟器上退回 UserDefaults。分享扩展只把内容排进 App Group 队列，由主应用加密后上传，所以它不需要密钥。
  - `DrawerItem` 拆到 `DrawerItem.swift`，`size` 是明文大小，`storedSize` 是服务端大小。
- **轮换**（Flutter `rotateE2ee` / iOS `DropDrawerStore+E2eeRotation.swift`）：设置页「更换加密密钥」勾选保留的设备 → 取状态和条目密钥 → 生成新 AK 和恢复码 → 封装给保留的设备、重新封装所有 CK、算证明 → `POST /rotate`（409 时最多重试两次）→ 服务端接受后才保存新 AK → 显示新恢复码、重新取条目。其他设备在 `refreshE2ee` 里按 3 节校验证明后跟上，epoch 变化时重新取条目。
- **设置**：「端到端加密」开关、恢复码、批准设备、更换加密密钥。开启后新条目默认加密；已有条目不自动重加密。

## 6. 分阶段

1. **内核**（已完成）：`e2ee.rs` + 单元测试 + 固定测试向量（`crates/p2p-core/tests/e2ee_vectors.json`，用 `node:crypto` 独立生成；`e2ee_vectors.test.mjs` 用 WebCrypto 解密同一组向量）。FFI 导出留到第二阶段和客户端一起做。
2. **账号与条目**：数据表、接口、配对带密钥（服务端已完成）；Flutter 和 iOS 上传下载加密、文字和缩略图加密（已完成）。
3. **分享页**（已完成）：`e2ee.mjs`、分享密钥、下载与内置预览；测试在 `crates/server/tests/e2ee_shares.rs`、`share_e2ee.test.mjs`（对照测试向量）和 `public_share_preview.test.mjs`（页面行为）。
4. **元数据与剪贴板**（已完成）：文件名加密、剪贴板同步加密、轮换密钥（带轮换证明）；测试在 `crates/server/tests/e2ee_rotation.rs`、Flutter `test/e2ee_rotation_test.dart`、iOS `E2eeRotationTests.swift`。

每个阶段都要能单独发布：旧客户端看到带 `encryption` 的条目时显示「需要新版本才能打开」，不能当明文下载。

## 7. 测试

- Rust：往返（空文件、恰好一块、多块、最后一块不满）、篡改任一字节 / 截断 / 交换块 / 改块大小都失败、错误密钥失败、封装 AAD 不匹配失败、恢复码往返和校验位。
- 固定测试向量：固定密钥、前缀和明文，断言密文字节，供浏览器 `e2ee.mjs` 和将来别的实现对照。
- 服务端：加密条目的分享禁止取件码、外部预览返回 404、限额按密文大小。
- 客户端：上传后服务端拿到的字节不含明文；旧客户端遇到加密条目不崩溃。
