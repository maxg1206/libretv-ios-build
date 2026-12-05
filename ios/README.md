# LibreTV iOS 版（WKWebView 壳）

与安卓 APK 同源：**界面与播放逻辑全部复用同一份前端产物**，iOS 侧只重写了原生部分
（本地 HTTP 服务、上行代理 + 磁盘缓存、同步 JS 桥、下载落盘、生命周期）。

> 部署目标 iOS 16.0，向上兼容到 iOS 26.x（含 iPhone 17 系列）。
> 编译**必须**在 macOS 上完成——iOS 应用无法在 Windows 上出包，这是 Apple 工具链的限制，不是工程问题。

## 一、目录结构

```
ios/
├── project.yml                 # XcodeGen 工程描述（避免手写 pbxproj）
└── LibreTV/
    ├── App.swift               # 入口：起本地服务 → 加载 WKWebView
    ├── WebController.swift     # WKWebView、同步桥、锁屏暂停、亮度/常亮、下载落盘
    ├── HTTPServer.swift        # 127.0.0.1 上的极简 HTTP/1.1（静态资源/代理/内置接口/Range）
    ├── ProxyClient.swift       # 上行代理：UA/Referer、HLS 改写、缓存命中
    ├── MediaCache.swift        # 磁盘缓存（LRU，2GB 上限）
    ├── M3U8Rewriter.swift      # 清单改写（地址同源化 / 只保留已缓存码率）
    ├── Catalog.swift           # 内置演示目录 → CMS v10 JSON
    ├── Bridge.swift            # 注入页面的同步桥（prompt ⇄ 原生）
    ├── Support.swift
    ├── Info.plist
    ├── Web/                    # 前端产物（与安卓同一份）
    ├── Media/                  # 内置演示片
    └── catalog.json
```

**为什么用 127.0.0.1 而不是自定义 scheme**：`http://127.0.0.1` 属于安全上下文，
`Cache Storage`、`crypto.subtle`（下载 HLS 的 AES 解密要用）才可用；自定义 scheme 下这些会失效。

**同步桥为什么用 `prompt`**：网页在初始化时就要同步拿到 `getConfig()`，
而 `WKScriptMessageHandler` 是异步的。`prompt()` 通过
`WKUIDelegate.runJavaScriptTextInputPanelWithPrompt` 直接返回字符串，不弹任何界面。

## 二、前端更新后同步资源

```bash
cd libreTV-src
npm run build:mobile          # 构建安卓用前端产物（两端共用）
node scripts/mobile/sync-ios-web.mjs
```

## 三、安装方案 A：有 Mac（最稳）

1. 装工具：
   ```bash
   brew install xcodegen
   ```
2. 生成工程并打开：
   ```bash
   cd libreTV-src/ios
   xcodegen generate
   open LibreTV.xcodeproj
   ```
3. 在 Xcode 里：
   - 选中 `LibreTV` target → **Signing & Capabilities**
   - `Team` 选你的 Apple ID（免费账号即可，Personal Team）
   - `Bundle Identifier` 改成全世界唯一的，例如 `com.你的名字.libretv`
   - 手机用数据线连电脑，顶部设备选你的 iPhone
4. 点 ▶️ Run。首次安装后手机上要**信任证书**：
   `设置 → 通用 → VPN 与设备管理 → 开发者 App → 你的 Apple ID → 信任`
5. 免费账号签名的 App **7 天后过期**，重连 Xcode 再 Run 一次即可续期。

## 四、安装方案 B：没有 Mac（Windows 也能做）

思路：用 GitHub 的 macOS 机器编译出**未签名 ipa**，再用 Sideloadly 以你的 Apple ID 签名安装。

1. 把整个仓库推到你的 GitHub（私有仓库即可）。
2. 仓库 → **Actions** → 选 `build-ios-ipa` → **Run workflow**。
   （也可以直接 push 到 `ios/**` 触发）
3. 等 5~10 分钟，构建完成后在该次运行的页面底部下载产物 `LibreTV-unsigned-ipa`，解压得到 `.ipa`。
4. Windows 上装 [Sideloadly](https://sideloadly.io/)，用数据线连 iPhone：
   - IPA 选刚下载的文件
   - Apple ID 填你的（普通账号即可）
   - 点 Start，按提示输入密码（用于生成签名证书，只在本机）
5. 装好后同样去 **设置 → 通用 → VPN 与设备管理** 信任开发者证书。
6. 免费账号同样是 7 天有效期，Sideloadly 有「自动续签」可挂后台。

> 首次签名时 iOS 可能要求开启「开发者模式」：
> 设置 → 隐私与安全性 → 开发者模式 → 打开并重启。

## 五、安装方案 C：TestFlight（有付费开发者账号时最省心）

1. 用方案 A 在 Xcode 里 `Product → Archive`；
2. Organizer → Distribute App → App Store Connect → Upload；
3. App Store Connect 里创建 App、上传构建版本、加自己为内部测试员；
4. iPhone 装 TestFlight，接受邀请安装。有效期 90 天，无需每周续签。

## 六、功能对照（与安卓 1.7.1 一致）

| 能力 | 实现位置 | 说明 |
|---|---|---|
| 搜索/详情/换源/片库 | 前端（共用） | 与安卓完全同一份代码 |
| 单击/双击控制条、长按 3 倍速 | 前端 | 手势逻辑在网页层 |
| 左半屏亮度 / 右半屏音量 | 前端 + 原生 | 亮度走 `UIScreen.brightness` |
| 横屏自动全屏 | 前端 | `fullscreenWeb`（不依赖 Fullscreen API） |
| 离线缓存 / 不耗流量 | 原生代理层 | 与安卓同一套 URL 缓存策略 |
| 下载本集 | 原生 | 存到「文件 App › 我的 iPhone › LibreTV」 |
| 锁屏/切后台暂停 | 原生 | `didEnterBackground` + `__libretvPause__` |
| AbortSignal 兼容 | 前端 | 已在 polyfills 里，两端共用 |

**与安卓的差异**（iOS 平台限制，非缺陷）：

- 没有公共「下载」目录，下载文件落在 App 自己的 Documents（文件 App 可见），需要在 Info.plist 打开
  `UIFileSharingEnabled`（已开）；
- 不支持「退出应用」API，`exitApp` 为空实现；
- 后台播放默认禁止（本应用设计为切后台即暂停，与安卓一致）。

## 七、常见问题

**Q：装完一打开就白屏 / 停在「正在启动本地服务」？**
A：看 Xcode 控制台。多数是 `Web` 目录没被打进 Bundle——确认 `project.yml` 里 `LibreTV/Web`
以 `type: folder` 引入，重新 `xcodegen generate`。

**Q：播放没画面、只有声音，或 m3u8 直接报错？**
A：iOS 17.1 起 WKWebView 才提供 MSE。iOS 16 上 hls.js 不可用，网页会退回原生 HLS 播放，
但部分加密流会失败——建议设备 ≥ iOS 17.1。

**Q：下载点了没反应？**
A：先确认设置 → 数据 → 「下载中转」是开着的（原生壳默认开）。iOS 上直连第三方源同样会被 ATS/CORS 拦。

**Q：屏幕亮度调不动？**
A：`UIScreen.brightness` 只影响系统亮度值，若系统开了「自动亮度」会被立刻覆盖，属正常。
