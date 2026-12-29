<div align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CouchSwipe Icon" />
  <h1>CouchSwipe（躺刷）</h1>
  <p>躺床或窝沙发上，用手机顺手遥控 Mac 外接大屏刷抖音。<br/>原生 Swift 构建 · 零第三方依赖 · 纯局域网直连，不走代理不耗流量</p>
  <p><a href="README.md">English</a> · <strong>简体中文</strong></p>
</div>

<p align="center">
  <img src="docs/screenshots/remote.png" width="30%" alt="触控板主屏与合集胶囊" />
  <img src="docs/screenshots/comments.png" width="30%" alt="大字评论阅读器" />
  <img src="docs/screenshots/finish-up.png" width="30%" alt="收工：定时息屏与滑动关屏" />
</p>

## 核心特性

- **原生轻量 Mac 端**：纯 Swift 直接调用 macOS 系统框架（`AppKit` / `SwiftUI` / `Network` / `CoreGraphics` / `CoreAudio`）编译打包，零 Electron、零 Node、零第三方依赖。关闭主窗口（`⌘W`）后遥控服务在后台运行；可一键拉起抖音，连着外接显示器时自动把抖音窗口移到大屏。
- **跟手的触控板**：上下滑切视频、轻点暂停、双击点赞、长按 2.0× 倍速（松手恢复，Mac 端 60 秒看门狗防卡键）、左右滑快进快退。手指一落下就有触感反馈；手指走够 14px 才判方向，斜着往上划仍算切视频；从底栏或合集胶囊上起手的上划也能切视频。
- **音量与 Mac 实时同步**：触控区最右 11% 是音量滑轨，经 CoreAudio 直接读写系统音量，在 Mac 上按音量键或从控制中心调节，手机上也立刻跟着变。外接显示器走 HDMI / DisplayPort 音频、系统无法直接调音时，滑轨改为按档调节，向抖音发送应用内音量快捷键。Android 客户端还可以用手机的实体音量键调 Mac 音量。
- **大字评论阅读器**：在手机上直接读当前视频的评论和楼中楼回复，字号可调；评论里的图片点开即全屏，支持双指缩放、双击放大、拖动关闭。
- **合集一键下一集**：刷到合集视频时，底部浮出合集胶囊，点「下一集」直接跳下一集；点合集名打开大字选集列表。
- **收工**：定时 15 / 30 / 45 / 60 分钟后停播并关屏，Mac 程序坞图标显示剩余分钟。也可以滑动确认立即关屏，或只退出抖音（3 秒内点两次生效，防误触）。触发时先退出抖音（或暂停并静音）释放音频与防休眠断言，再调用 `pmset displaysleepnow` 息屏，即使开着 `caffeinate` 也能关屏。
- **状态即时同步**：手机端挂起请求等 Mac 端的变化，抖音切前后台、音量、收工设置、合集标题一变，手机马上更新，不靠频繁轮询。
- **零安装网页端 + 原生 Android 客户端**：
  - **网页端**：iPhone / Android 浏览器扫码即连，单文件零依赖，可添加到主屏幕（PWA），支持屏幕常亮锁（Wake Lock）与触感反馈。默认深色，顶栏可切换浅色。
  - **Android 原生端**：纯 Java + Android SDK 构建，安装包内置网页资源；通过 mDNS（`_http._tcp`）自动发现局域网内的 Mac，路由器重分 IP 后自动重连；主屏误触系统返回只会提示「再返回一次退出」。
- **纯局域网安全配对**：默认监听本机 `17890` 端口，用 `SecRandomCopyBytes` 生成 128 位随机 Token 并以常量时间比对鉴权。可随时在 Mac 主窗口重置配对码，全程不经过任何云端服务器。
- **签名发布与应用内更新**：发布版用固定证书签名，升级后辅助功能授权保持有效；Mac 与 Android 都能在应用内检查更新，Mac 端只接受同一证书签名的更新包。

## 快速上手

### 1. 安装 Mac 端

**下载发布版（推荐）**：从 [Releases](https://github.com/MeloMei/CouchSwipe/releases/latest) 下载 `CouchSwipe-macOS-arm64.zip`，解压后把「躺刷」拖到 `~/Applications` 或 `/Applications`。发布版用自签名证书签名、没有经过 Apple 公证，第一次打开会被系统拦下：到「系统设置 → 隐私与安全性」底部点「仍要打开」即可，之后不再提示。

**从源码编译**：确认已安装 Xcode Command Line Tools（`xcode-select --install`），然后：

```bash
git clone https://github.com/MeloMei/CouchSwipe.git
cd CouchSwipe
./install.sh --launch
```

脚本把源码编译、打包并签名到 `~/Applications/躺刷.app`（不带 `--launch` 则只安装不启动）。默认是本地临时签名（ad-hoc）；想让每次重新编译后辅助功能授权依然有效，见下方「代码签名」。

两种方式都需要先装好[抖音 Mac 桌面版](https://www.douyin.com/)（`/Applications/抖音.app`）。

### 2. 授予辅助功能权限

首次打开「躺刷」主窗口，点状态卡里的 **「前往授权」**，在「系统设置 → 隐私与安全性 → 辅助功能」中打开 **「躺刷」**，主窗口会自动变成「已授权」。若手机首次连接时 macOS 弹出「本地网络」访问提示，请点允许。

### 3. 连接手机

手机与 Mac 连在同一个 Wi-Fi 下：

- **方式 A：手机浏览器扫码（零安装）**
  点 Mac 主窗口里的「扫码连接」，用手机相机或浏览器扫描二维码即可开始遥控。iOS Safari / Android Chrome 都可以「添加到主屏幕」，以全屏独立窗口运行。

- **方式 B：Android 客户端**
  从 [Releases](https://github.com/MeloMei/CouchSwipe/releases/latest) 下载 `CouchSwipe.apk` 安装。打开后会自动搜索局域网内的 Mac，首次扫码或粘贴配对链接完成绑定，之后打开自动直连。

  也可以自己编译，需要 JDK 17+、`zip` 和 Android SDK（`platforms;android-34` 与 `build-tools;35.0.0`）：
  ```bash
  export ANDROID_HOME="$HOME/Library/Android/sdk" # 按实际 SDK 路径调整
  ./android/build_local.sh
  ```
  本机没有 Android SDK 但已安装并登录 `google-colab-cli`（首次执行 `colab usage` 登录）时，可在云端沙盒编译后取回：
  ```bash
  ./android/build_via_colab.sh
  ```
  安装包输出到 `android/build/CouchSwipe.apk`。

## 手势与操作一览

### 触控区手势

| 区域 / 模式 | 手势 | 功能 | Mac 端动作 |
| :--- | :--- | :--- | :--- |
| 触控区（刷视频模式） | 上滑 | 下一条视频 | `↓` |
| 触控区（刷视频模式） | 下滑 | 上一条视频 | `↑` |
| 底栏 / 合集胶囊 | 按住后上下滑 | 同触控区上下滑；不滑则是普通点按 | `↓` / `↑` |
| 触控区 | 轻点 | 播放 / 暂停 | `Space` |
| 触控区 | 双击 | 点赞 | `Z` |
| 触控区 | 长按不放 | 2.0× 倍速，松开恢复 | 按住 / 释放 `→`（60 秒超时自动释放） |
| 触控区 | 左滑 / 右滑 | 快退 / 快进 | `←` / `→` |
| 右侧音量条（最右 11%） | 上下拖动 | 调节音量 | CoreAudio 系统音量 `0–100`；HDMI 输出改发 `Shift` + `=` / `-` |
| 触控区（评论滚屏模式，阅读器读不到评论时的备用） | 上下拖动 | 滚动大屏上的抖音评论区（松手惯性滑行） | 光标移到右侧评论抽屉并发送像素级滚轮事件 |

### 按钮与面板

| 位置 | 按钮 | 说明 | 抖音快捷键 / 系统动作 |
| :--- | :--- | :--- | :--- |
| 底栏 | 点赞 | 点赞当前视频 | `Z` |
| 底栏 | 评论 | 打开手机端评论阅读器 | 打开并读取抖音评论区 |
| 底栏 | 收藏 | 收藏当前视频 | `C` |
| 底栏 | 静音 | 切换系统静音 | CoreAudio 输出静音 |
| 底栏 | 全屏 | 切换抖音全屏 | `H` |
| 顶栏 | 太阳 / 月亮 | 切换深浅色 | — |
| 顶栏 | 电源 | 打开收工：定时息屏、立即关屏、仅退出抖音 | 退出抖音（或暂停并静音）+ `pmset displaysleepnow` |
| 合集胶囊 | 合集名 / 下一集 | 打开选集列表 / 跳到下一集 | 操作抖音合集侧栏 |
| 更多面板 | 清屏 / 网页全屏 | 切换抖音清屏或网页全屏 | `J` / `Y` |
| 更多面板 | 刷新连接 / 重新配对 | 重新探测连接或更换配对码 | 前端状态与 mDNS 重扫 |
| 更多面板 | 实体音量键控 Mac（Android） | 用手机音量键调 Mac 音量 | CoreAudio 系统音量 |
| 更多面板 | 玻璃 / 检查更新 | 调节界面玻璃质感；检查并安装新版 | — |

> **Mac 窗口小贴士**：`⌘W` 关窗后服务仍在后台；`⌘0`（菜单栏「窗口 → 躺刷」）或点程序坞图标重新呼出主窗口，`⌘Q` 完全退出。终端执行 `~/Applications/躺刷.app/Contents/MacOS/CouchSwipe --check` 输出环境诊断，`--smoke-test` 运行本地自检，`--render-preview <目录>` 离屏导出主窗口预览图。

## 代码签名

macOS 按签名记住辅助功能授权。ad-hoc 签名每次编译都变，所以重新编译后要重新授权；用固定证书签名时，授权按「包名 + 证书」记录，升级后保持有效，应用内更新也会核对新包是同一证书签的。

自己编译也想用固定签名，可以生成一个自签名证书（放在独立钥匙串里，不碰登录钥匙串）：

```bash
COUCHSWIPE_IDENTITY_PASSPHRASE_FILE=<口令文件> \
  scripts/create_codesign_identity.sh <钥匙串文件> <备份.p12>
security unlock-keychain <钥匙串文件>   # 每次登录或重启后一次
COUCHSWIPE_CODESIGN_IDENTITY=<证书 SHA-1> COUCHSWIPE_CODESIGN_KEYCHAIN=<钥匙串文件> ./install.sh
```

## 目录结构

```text
CouchSwipe/
├── Assets/          # 应用图标
├── Sources/         # macOS 原生端（SwiftUI 窗口、HTTP 服务、按键与音频控制、收工逻辑、应用内更新）
├── web/             # 零依赖手机触控端（index.html / manifest.webmanifest / icon.svg）
├── android/         # 原生 Android 客户端与免 Gradle 构建脚本
├── ios/             # 原生 iOS 客户端（SwiftUI）
├── scripts/         # Mac 打包、签名证书生成
├── tools/icon/      # 从 web/icon.svg 画出 Mac 和 iOS 的 App 图标
├── tools/preview/   # 网页端预览工具：模拟 Mac 服务、无头 Pixel 截图、流程检查
├── docs/            # README 截图
├── install.sh       # macOS 一键编译、打包与签名
└── VERSION          # 版本号唯一来源
```

## 开发

- **预览网页端**：`node tools/preview/scenes.mjs --theme both --out <目录>` 不用真机和 Mac，按 Pixel 9 尺寸截下手机端全部主要状态；用法见 [tools/preview/README.md](tools/preview/README.md)。
- **检查网页端**：`node --test tools/preview/flows.test.mjs` 对着模拟 Mac 用触摸走一遍手机端主要流程，核对发出的请求和屏幕上的结果。
- **持续集成**：向 `main` 推送或提 PR 时，GitHub Actions 按改动范围编译 Mac 端（含自检）和 Android 端，并跑手机端界面检查。
- **发布**：改 `VERSION` 后推送 `v<版本号>` 标签，工作流会编译、签名 Mac 包和 APK，并建好一个 Release 草稿，写好说明后手动发布。

## 环境要求

- **Mac 端**：Apple Silicon（`arm64`），macOS 14.0（Sonoma）及以上；[抖音 Mac 桌面版](https://www.douyin.com/)，已验证 8.8.1。评论阅读、合集识别依赖抖音界面结构，其他版本可能失效。从源码编译需要 Xcode Command Line Tools。
- **手机端**：iOS / Android 现代浏览器扫码即用；Android 客户端需 Android 8.0（API 26）及以上。

## 常见问题

**1. 升级或重新编译后，「辅助功能」明明开着，为什么仍提示未授权？**
旧记录对不上新签名。到「系统设置 → 隐私与安全性 → 辅助功能」把「躺刷」关掉再打开（或移除后重新添加），主窗口会自动变回「已授权」。发布版从 1.5.0 起使用固定证书，从 1.4.0 及更早版本升级时需要这样操作一次，之后升级不用再做；自己用 ad-hoc 签名编译时每次都要做，可以改用上面的固定签名。

**2. 手机和 Mac 在同一个 Wi-Fi 下，为什么扫码打不开或提示未连接？**
- **检查手机代理分流**：手机开着 Clash、Surge、Shadowrocket、Stash 等工具（尤其是 TUN 或全局模式）时，把局域网私有网段（`192.168.0.0/16`、`10.0.0.0/8`、`172.16.0.0/12`）和 `*.local` 设为 `DIRECT` 直连，避免局域网请求被转发到外部代理。
- **检查网络隔离与权限**：确认路由器没开「AP 隔离 / 访客网络」，并在「系统设置 → 隐私与安全性 → 本地网络」中允许「躺刷」。

**3. 外接显示器走 HDMI / DP 音频时，为什么音量变成按档调、不能静音？**
macOS 对大多数 HDMI / DisplayPort 数字音频输出不提供系统音量控制。躺刷检测到当前输出设备不能调音时，会改为向抖音发送应用内音量快捷键（`Shift` + `=` / `-`）。

**4. 服务端口与配对信息保存在哪里？**
在 `~/Library/Application Support/CouchSwipe/config.json`（文件权限 `0600`），默认端口 `17890`。改 `port` 字段（`1024–65535`）后重启「躺刷」即可换端口；想让旧手机失去访问权限，点主窗口里的「重置配对码」。

## License

基于 [MIT License](LICENSE) 开源，Copyright (c) 2026 MeloMei。

界面图标来自 [Kubai Icons](https://github.com/kubai087/kubai-icons)（Line 风格），MIT 许可，Copyright (c) 2026 Kubai087 and the Kubai Icons contributors。
