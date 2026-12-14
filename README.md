# 网序

macOS 的 Wi-Fi IPv4 配置工具，支持 macOS 13 及以上版本、Apple 芯片和 Intel Mac。

## 安装与更新

1. 从 [GitHub Releases](https://github.com/KingJinNan/MyWiFI/releases/latest) 下载最新的 `WangXu-版本号-macOS-universal.dmg`。
2. 打开磁盘映像，将「网序」拖入「应用程序」，然后从「应用程序」打开。未经 Apple 公证的版本（如 v0.2.0）首次启动时可能被 macOS 拦截，请核对下载来源，再到「系统设置 → 隐私与安全性」选择「仍要打开」。[Apple 安装说明](https://support.apple.com/zh-cn/102445)
3. 网序默认自动检查更新，发现新版时会提示安装。应用菜单提供「检查更新…」「自动检查更新」和「自动下载并安装更新」，后者默认关闭，开启后可在退出时自动安装已下载的新版。

## 使用

1. 打开后核对顶部显示的 Wi-Fi 服务、模式、地址、网关和 DNS。
2. 首次使用时，固定配置会用当前 Wi-Fi 可读取的值预填。已有草稿时优先显示上次保存的四项。可以只编辑一个字段，也可以点「填入当前网络值」重新取值。缺失的当前值不会清空正在编辑的字段。
3. 「只保存」把配置保存在当前用户的本机偏好设置中。「保存并应用固定配置」校验地址、掩码、网关和 DNS，通过系统授权后应用。
4. 「自动获取」打开时，IPv4 和网关切换至 DHCP，并清除 Wi-Fi 的手动 DNS 服务器。关闭时，直接校验并应用下方显示的固定配置，成功后自动保存。首次可以使用预填值。配置无效时，开关保持原状态并显示原因。首次从已有的手动网络配置切至自动时，会尝试记下当前有效的完整配置。
5. 点「开始检测」从 ipx.al 查询当前公网出口、健康分和网络类型。「完整报告」在默认浏览器打开。检测走系统当前的网络路径，VPN 或代理可能影响出口。检测请求仅访问公开接口，不附带本地固定配置。[接口文档](https://ipx.al/api)

在「Surge 出站模式」中可配置直接连接、全局代理和规则判定。系统代理或增强模式开启时，网序高亮已配置的策略。两项均关闭时，选项以灰色显示，已配置的策略会写在说明里。点击「系统代理」或「增强模式」标签可以开启或关闭对应功能，网序会随后读回 Surge 的实际状态。Surge 未启动时，选项和标签都不可操作。Surge 启动、切换模式或点击「刷新」后，网序会重新读取状态。

「合盖静音」和「电池供电时静音」各自默认关闭。任一已开启的条件满足时，内置扬声器静音。所有条件解除后，扬声器恢复到自动静音之前的状态，原本就由你手动静音的扬声器会保持静音。用 ⌘Q 退出时也会恢复；如果网序被强制退出，下次启动时会补做恢复。蓝牙、有线耳机、USB 和显示器音频由各设备自身控制。网序需要能独立识别和控制内置扬声器。启用任一选项后，关闭窗口会继续监听，可从 Dock 重新打开窗口。退出网序后停止监听。

固定配置按 **macOS 网络服务** 保存。同一个 Wi-Fi 服务连接不同 SSID 时会沿用其设置。请选用路由器预留或确认空闲的固定地址。首次填入的 DHCP 租约地址需要自行核对。需要恢复自动配置时，打开「自动获取」即可，也可以在系统设置的 Wi-Fi 详情中切回 DHCP 并移除手动 DNS。

## 构建与验证

需要 macOS、支持 Rust 2024 edition 和 let-chains 的 Rust 工具链（1.88+），以及含 Swift 编译器和 macOS SDK 的 Xcode 命令行工具。

```sh
make app
make test
```

双击 `build/网序.app` 打开本机开发构建。Rust 核心负责模式判断、预填、校验和网络配置生成。原生 AppKit 窗口使用 SystemConfiguration 对当前网络位置的 Wi-Fi 服务写入 IPv4 与 DNS，只在应用设置时按系统要求授权。两项配置在同一次事务内提交；提交后若应用失败，会尝试恢复原值。

默认测试使用模拟网络和独立的测试偏好设置。另可运行 `./build/NetworkTests --live-read` 只读检查本机 Wi-Fi，并请求一次在线报告。

## 发布新版

1. 提升 `macos/Info.plist` 中的发布版本 `CFBundleShortVersionString` 和构建编号 `CFBundleVersion`。后者必须比上一个正式版高。
2. 用已安装两个 macOS 编译目标的 Rust 工具链运行 `make release`，它会先跑完测试。使用 Rustup 时，可以运行 `rustup target add aarch64-apple-darwin x86_64-apple-darwin`。发布目标会核对 Sparkle 下载包的 SHA-256，并使用本机钥匙串中账户名为 `KingJinNan.MyWiFI` 的原有更新密钥签署磁盘映像和更新清单。发布机需要保管这把密钥。
3. 在此版本对应的 GitHub Release 草稿中上传 `build/releases/v<版本>` 内的 DMG、`appcast.xml` 和 `SHA256SUMS.txt`，然后发布为最新正式版。网序始终通过最新正式版读取签名清单，再下载清单指向的具体版本。

### Apple 公证

在发布机的钥匙串中安装 `Developer ID Application` 签名身份，并在本机终端交互保存公证凭据。公证凭据也可使用 App Store Connect API 密钥配置。[创建分发证书](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) · [Apple 公证流程](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

```sh
xcrun notarytool store-credentials WangXu
DEVELOPER_ID_APPLICATION='Developer ID Application: Name (TEAMID)' NOTARY_PROFILE=WangXu make release
```

脚本会先公证应用并把票据附加到应用本身，这样从磁盘映像拖出的副本离线也能通过 Gatekeeper；随后打包、签名并公证 DMG，再附加票据并用 Gatekeeper 校验。之后才生成 Sparkle 更新签名和 SHA-256。两次提交的详情分别保存在 `build/release-work/notarization-app-v<版本>.plist` 和 `notarization-dmg-v<版本>.plist`，其中的提交 ID 可用于查询 Apple 公证日志。
