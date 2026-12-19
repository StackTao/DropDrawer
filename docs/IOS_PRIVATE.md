# iOS 本地私测

仅在 Mac 本机使用已有的 Apple Development 证书、私钥和开发描述文件。工具不会申请证书、注册设备或上传构建。生成的 IPA 仅供描述文件内的测试设备使用，包含描述文件和设备标识，请勿提交仓库或附到公开议题。

## 准备

使用仓库支持的 Xcode、XcodeGen、Python 3 和 Rust 工具链。在项目根目录运行 `./scripts/build_apple_p2p.sh` 生成真机静态库。已有对应版本的 `apple/Frameworks/DropDrawerP2P.xcframework` 时可复用。先按 `apple/Package.resolved` 准备 Swift 依赖。签名工具只在本机查找描述文件，要求证书匹配、文件未过期且有共同的测试设备。

| 模式 | 描述文件 | 可验收 |
| --- | --- | --- |
| 完整包 | `com.dropdrawer.ios`、其 `.ShareExtension` 和 `.Widgets` 三个目标均允许 `group.com.dropdrawer.shared`，主应用允许开发推送 | 主应用、系统分享、小组件、配置好服务端后的开发推送 |
| 主应用 | 单独的 `com.dropdrawer.ios.<10 位大写字母或数字>` 开发描述文件 | 登录、附近设备、团队授权和传输。无分享扩展、小组件、共享容器或推送，数据与正式包分开 |

## 构建和安装

```sh
python3 scripts/build_ios_private.py --check
python3 scripts/build_ios_private.py
```

只有个人开发描述文件时，两条命令都加 `--app-only`。输出到 `dist/DropDrawer-Private.ipa` 或 `dist/DropDrawer-Private-AppOnly.ipa`。脚本校验嵌套签名，签名失败时不会替换已有包。若发现多组可用身份，请在独立构建账号下保留一组匹配的描述文件。

连接已登记的 iPhone，解锁并信任这台 Mac，在系统设置中开启开发者模式。通过 Xcode 的 Devices and Simulators 查看设备标识。运行以下命令会在构建和验证后安装到指定设备，完整包去掉 `--app-only`。

```sh
python3 scripts/build_ios_private.py --app-only --install "$DEVICE_UDID"
```

首次启动检查自建服务器连接和同账号同步，使用两台设备验证授权、发送图片和文字、移除成员后的密钥轮换及历史文件读取。完整包另测系统分享、小组件与推送。描述文件或证书到期后需重新签名安装。
