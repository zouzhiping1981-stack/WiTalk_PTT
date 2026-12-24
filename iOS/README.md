# WiTalk 对讲 · iOS 版（v1.0.0）

按安卓版 `WiTalk_PTT_v2.0.0` 的功能与通信协议，用 **Swift + SwiftUI** 重写的 iOS 版本：支持「局域网直连」与「公网中继」双模式、8 个频道、按住讲话/松开收听、半双工防冲突、频道呼叫（响铃+震动）、设备名修改、相同 TLS + 自签证书首次信任机制。**与安卓版、`server/server.js` 完全同一套线上协议，可跨平台互通**（iOS ⇄ 安卓）。

> ⚠️ 先看这里：本工程是在 Windows 上编写的，**尚未在 Mac/Xcode 上编译，也未在实体 iPhone 上运行**。iOS App 必须用 macOS + Xcode 编译并签名，Windows 无法生成可安装的 `.ipa`。下面给出从源码到真机安装的完整步骤，首次编译如有报错把报错信息发我即可继续修。

## 一、需要什么

| 项目 | 要求 |
|---|---|
| 电脑 | 一台 Mac（macOS 13 或更新），安装 **Xcode 15 或 16**（App Store 免费下载） |
| 手机 | iPhone，系统 **iOS 16 及以上** |
| 签名 | 任意 Apple ID 即可（Xcode 里登录为 Personal Team）：免费签名有效期 7 天、每台设备需重新安装；想长期安装或 TestFlight 分发需 Apple Developer Program（$99/年） |
| 服务器 | 已部署好的公网中继：`106.54.188.229:47820`（已内置为默认地址，可在 App 内修改） |

## 二、用 Xcode 编译（方式 A，推荐）

1. 把整个 `iOS` 文件夹拷到 Mac 上。
2. Xcode → **File → New → Project… → iOS → App**：
   - Product Name：`WiTalk`
   - Interface：**SwiftUI**；Language：**Swift**；不勾选 Core Data / Tests
   - 保存到任意位置（例如与 `Sources` 同级的临时工程）。
3. 在工程导航器里删除模板自动生成的 `ContentView.swift` 和 `WiTalkApp.swift`（Move to Trash）。
4. 把 `iOS/WiTalk/Sources/` 里的 **7 个 `.swift` 文件**拖进工程（勾选 *Copy items if needed*、Add to target `WiTalk`）：
   - `WiTalkApp.swift`、`Protocol.swift`、`UDPSocket.swift`、`PublicLink.swift`、`PTTAudio.swift`、`WalkieEngine.swift`、`ContentView.swift`
5. 配置 Info.plist：选中工程 → target `WiTalk` → Build Settings：
   - `Generate Info.plist File` 设为 **No**
   - `Info.plist File` 填 `WiTalk/Info.plist`（把 `iOS/WiTalk/Info.plist` 加到工程里或拷到对应位置）
   - 若不喜欢改 build settings，也可直接在 target 的 **Info** 页添加键：`NSMicrophoneUsageDescription`、`NSLocalNetworkUsageDescription`、`UIBackgroundModes`（值 `audio`）
6. 配置签名：target `WiTalk` → **Signing & Capabilities** → Team 选你的 Apple ID（Add an Account… 登录）；
   - Bundle Identifier 若冲突就改成 `com.witalk.ptt.ios` 之类唯一串。
7. 数据线连 iPhone（首次需在 iPhone 上信任电脑；iOS 16+ 需到 **设置 → 隐私与安全性 → 开发者模式** 打开并重启手机，否则 Xcode 无法安装）。
8. Xcode 上方设备选你的 iPhone → 点 ▶ Run。首次运行手机弹「开发者不受信任」：设置 → 通用 → VPN与设备管理 → 信任该 Apple ID。
9. 手机弹出**麦克风**权限和**本地网络**权限，全部点允许（本地网络权限用于局域网模式发现设备；点拒绝可在 设置 → 隐私与安全性 → 本地网络 里重开）。

## 三、用 XcodeGen 生成工程（方式 B，可选）

Mac 上装有 xcodegen 时（`brew install xcodegen`）：

```bash
cd iOS
xcodegen generate
open WiTalk.xcodeproj
```

然后在 Xcode 里只做第 6–9 步（选 Team、选设备、Run）。

## 三·五、没有 Mac？用网上云 Mac / GitHub 云构建机（可选）

可以，编译本身完全能在云端 macOS 上完成；但**云 Mac 连不到你的 iPhone**，所以流程是「云端编译出 **未签名 ipa** → 下载到 Windows → 用 Sideloadly / 爱思助手 + 免费 Apple ID 签名安装到 iPhone（USB 线）」。

### 方案 1：GitHub Actions（免费，推荐先试）

1. 注册/登录 GitHub，新建一个仓库（Public 公共仓库的 macOS 构建免费；Private 私有仓库每月 2,000 分钟额度，macOS 按 10 倍计费≈200 分钟）。
2. 把整个 `WiTalk_PTT` 文件夹上传到仓库（网页 Add file → Upload files 即可，需保留其中的 `.github/workflows/ios-unsigned.yml` 文件夹结构；如果网页上传不便，用 GitHub Desktop）。
3. 打开仓库 **Actions** 页 → 选 `iOS unsigned IPA` → **Run workflow**（或上传后自动触发）。
4. 等 3–6 分钟：绿色成功 → 页面下方 **Artifacts** 下载 `WiTalk-iOS-unsigned`（里面是 `WiTalk-iOS-unsigned.ipa`）；红色失败 → 点开日志把报错发我，我改代码。
5. 按下面「四·五、在 Windows 上把 ipa 装进 iPhone」安装。

> 云端编译主要价值：替你把「代码能否编译通过」验证出来。如果日志报错，把 Xcode 版本+红色报错发我。

### 方案 2：租云 Mac（图形界面）

| 服务 | 价格（2026-12 官网查） | 说明 |
|---|---|---|
| MacinCloud | Pay-As-You-Go **US$1/小时 或 US$4/天**；Managed Server **US$25/月**起；Dedicated **US$49/月**；首次可试 **US$0.99/24小时**（以官网为准） | 浏览器/远程桌面进 macOS，自带 Xcode；选最低档即可，用完退出；Pay-As-You-Go 无管理员权限，可能装不了 Homebrew |
| TerminalMac | Mac mini M4 按日/周/月（见官网） | 中文页面，SSH/VNC，支持按天 |
| AWS EC2 Mac | 专用主机 24 小时起，较贵 | 不推荐个人试用 |
| 腾讯云/阿里云轻量 | — | 普通云服务器是 Linux/Windows，**跑不了 Xcode**，不要在这上面折腾 |

在云 Mac 上编译（二选一）：
- **有 xcodegen**：把 `iOS` 文件夹传上去，Terminal 执行 `cd iOS && bash build_unsigned_ipa.sh`，得到 `WiTalk-iOS-unsigned.ipa`。
- **没有 xcodegen**：按本 README「二、方式 A」用 Xcode 图形界面建工程（把 Info.plist 配好），连不到真机时选 **Any iOS Device (arm64)** → Product → Build（不要点 Run），或把 Signing Team 留空并用下面命令行生成未签名 ipa：
```bash
cd ~/Desktop/iOS
xcodebuild -project 你的工程.xcodeproj -scheme WiTalk -configuration Release -sdk iphoneos -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
mkdir -p out/Payload && cp -R build/Build/Products/Release-iphoneos/WiTalk.app out/Payload/
(cd out && zip -qr ../WiTalk-iOS-unsigned.ipa Payload)
```
用浏览器/网盘把 `.ipa` 下载回 Windows。

### 方案 3：借同事/朋友的 Mac（最快最稳）

只需要一台 Mac + 一条数据线 + Xcode，按 README 第二节 5 分钟出包，且可以直接真机安装/看报错。

## 四·五、在 Windows 上把 ipa 装进 iPhone（免费 Apple ID）

1. 先装 **iTunes 和 iCloud 的官网版**（Apple 官网下载，不要用微软商店版；Sideloadly 需要它们连接 iPhone）。
2. 下载 **Sideloadly**（sideloadly.io，Windows 版）：或使用**爱思助手**（工具箱 → IPA 签名 / 我的设备 → 导入安装）。
3. iPhone 数据线连电脑，手机点「信任此电脑」并输入锁屏密码。
4. 打开 Sideloadly：确认 iDevice 识别到手机 → 把 `WiTalk-iOS-unsigned.ipa` 拖进去 → Apple ID 填你自己的免费 Apple ID（建议另建一个空白 Apple ID 专门用来签名，不要用主号）→ Start → 按提示输入密码和 6 位双重认证码。
5. 装完后在 iPhone：**设置 → 通用 → VPN与设备管理** → 点你的 Apple ID → 信任；再到 **设置 → 隐私与安全性 → 开发者模式** 打开并重启（iOS 16+ 必须）。
6. 免费 Apple ID 限制（Apple 规则）：签名 **7 天过期**（到期前用同一工具覆盖重装即可，数据不丢，不要先卸载）；同一 Apple ID 最多同时 3 个自签 App；如需长期使用/多台手机/TestFlight，再考虑 US$99/年的 Apple Developer Program。
7. 装好后打开 App，允许 **麦克风** 与 **本地网络** 权限，即可按「四、验收清单」测试。

## 四、手机端验收清单

| 步骤 | 操作 | 预期 |
|---|---|---|
| 1 | 打开 App，查看顶部状态 | 显示「手台对讲」、`CH 1`、右上角复选「局域网」/「公网」，下方在线设备有「xxx（我）· 本机」 |
| 2 | 改设备名 | 点「本机：xxx」→ 修改保存（≤16 字） |
| 3 | 局域网：两台手机连同一 Wi-Fi（iOS/安卓可混用），同频道 | 互相出现在「在线设备」，显示 CH 和对方 IP |
| 4 | 按住橙色按钮讲话、松开 | 本方显示「正在发射…松开结束」，对方显示「xxx 正在讲话」并出声；松开后两声提示音 |
| 5 | 点顶部「局域网」切到「公网」 | 弹「公网设置」；默认地址已填 `106.54.188.229:47820`；填与另一台相同频道口令 → 保存并连接 |
| 6 | 公网连接 | 信息卡出现绿点「已连接 106.54.188.229:47820」，在线设备出现同房间成员 |
| 7 | 验收：一台连 Wi-Fi、另一台用 4G/5G 跨网对讲 | 按住讲话对方能听到，无回声、无串音 |
| 8 | 点「呼叫频道」 | 同频道其他手机响三声「嘀」、震动，顶部横幅「xxx 呼叫频道」 |
| 9 | 锁屏 / 切到后台 | App 有 `audio` 后台模式，一般可继续接收；若被系统挂起，回到前台会自动重连（见下节限制） |

## 五、与安卓版功能对照 / 已知差异（如实说明）

**已实现（与安卓一致）**
- 局域网：UDP 47811 广播发现（`WTK1|type|id|channel|name`）+ UDP 47812 单播语音/结束/呼叫（`WTA1` 14 字节头 + 16 kHz 16-bit mono PCM，20 ms = 640 字节/帧）
- 公网：TLS 连接、4 字节大端长度 + 类型帧（`0x01 JOIN / 0x10 PACKET / 0x11 PING / 0x20 JOINED / 0x21 PEERS / 0x22 RELAY / 0x23 PONG / 0x24 ERROR`）、每 15 秒 PING、自签证书 TOFU 指纹固定（UserDefaults `fp_<host>:<port>`）、口令错误不自动重试、断线退避重连 0.8s→6s
- 半双工：说话方锁定、800 ms 超时释放、600 ms「忙」窗口、150 ms 连按冷却、松开发送 END 包
- 频道 1–8、设备名 ≤16 字、随机 ID 持久化、频道「呼叫」、震动、提示音、来电横幅
- 公网默认服务器：`106.54.188.229`（可在设置里改）

**与安卓不同 / 未验证的部分**
- iOS 没有「前台服务通知栏」，靠 `UIBackgroundModes: audio` 保持后台在线；锁屏很久或被系统回收后需重新打开 App 重连；不接入 CallKit / PushKit（没有系统来电界面）。
- 没有「公网直接呼叫某个成员」：服务器只做房间广播，点成员/呼叫频道在公网下都是频道呼叫（与安卓公网逻辑一致）。
- 未在真机测过：麦克风采集/播放、蓝牙耳机路由、来电中断恢复、iOS 本地网络权限提示、不同 iOS 版本的网络行为。代码里已处理中断/路由变化（会重建音频引擎），但需真机验证。
- 未接入 App Store 上架配置（图标、启动页仅用系统默认）——自用/内部分发不需要；上架需补 AppIcon、隐私清单并走审核。

## 六、首次编译如果报错

把 Xcode 的红色报错（含文件名/行号/描述）截图或复制发给我，我按报错逐条修。最可能需要微调的点：
- `Network.framework` 的 `sec_protocol_options_set_verify_block` / `SecTrustCopyCertificateChain` 在不同 Xcode SDK 下的签名；
- `AVAudioSession.CategoryOptions.allowBluetooth` 在新 SDK 的弃用警告（仅警告不影响编译）；
- `project.yml` 仅用于 XcodeGen，如果 Section 的 Info.plist 路径与你手动建工程不一致，按方式 A 第 5 步改。

## 七、文件清单

```
iOS/
  project.yml                      # XcodeGen 工程描述（可选）
  WiTalk/
    Info.plist                     # 权限：麦克风、本地网络；后台 audio
    Sources/
      WiTalkApp.swift              # @main 入口
      Protocol.swift               # WTK1 / WTA1 协议编解码（与安卓逐字节一致）
      UDPSocket.swift              # BSD UDP 收/发/广播地址辅助
      PublicLink.swift             # 公网 TLS 中继客户端（TOFU 指纹固定）
      PTTAudio.swift               # AVAudioEngine 16k PCM 采集/播放/提示音
      WalkieEngine.swift           # 状态机：发现/语音/半双工/重连/设置持久化
      ContentView.swift            # SwiftUI 界面（频道、设备列表、PTT、公网设置）
```

版本：v1.0.0 · 2026-12-23
