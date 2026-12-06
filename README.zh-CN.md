<div align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CouchSwipe Icon" />
  <h1>CouchSwipe（躺刷）</h1>
  <p>躺床或窝沙发上，用手机顺手遥控 Mac 外接大屏刷抖音。<br/>原生 Swift 构建 · 零第三方依赖 · 纯局域网直连，不走代理不耗流量</p>
  <p><a href="README.md">English</a> · <strong>简体中文</strong></p>
</div>

## 核心特性

- **原生轻量 Mac 端**：纯 Swift 直接调用 macOS 系统框架（`AppKit` / `SwiftUI` / `Network` / `CoreGraphics` / `CoreAudio`）编译打包，零 Electron、零 Node、零第三方依赖。关闭主窗口（`⌘W`）后遥控服务在后台静默运行；支持一键拉起抖音，并在连接外接显示器时自动将抖音窗口移至外接大屏。
- **清晰顺手的深色触控板**：手机端采用常规深色界面，手势提示与快捷按钮清晰可读。支持上下滑切视频、轻点暂停、双击点赞、长按 2.0× 倍速（松手即恢复，内置 60 秒看门狗防止断连卡键）、左右滑快进快退。触控区最右 18% 为独立音量滑轨，支持连续调节系统音量；当外接显示器通过 HDMI / DisplayPort 输出音频导致系统无法直接调音时，状态栏自动标出 `HDMI` 并无缝降级为按档发送抖音应用内音量快捷键。
- **评论区独立滚屏**：轻触顶部模式胶囊或底部「评论」键，即可展开/收起抖音右侧评论抽屉并切入「评论滚屏模式」。上下拖动时自动将鼠标定位至评论区发送像素级滚轮事件（松手带惯性滑行），翻看长评不会误切视频。
- **睡前定时停播与立即关屏**：支持 15 / 30 / 45 / 60 分钟休眠倒计时（Mac 程序坞图标实时显示剩余分钟角标）以及带二次确认防误触的「立即停播并关屏」。触发时先退出抖音（或暂停播放并系统静音）以释放音频与防休眠断言，再调用 `pmset displaysleepnow` 立即息屏，即使系统开着 `caffeinate` 防待机也能正常关屏。
- **零安装网页端 + 原生 Android 客户端**：
  - **Web 端**：iPhone / Android 浏览器扫二维码即连，单文件零依赖，支持添加到主屏幕（PWA）、屏幕常亮锁（Wake Lock）与触感反馈。
  - **Android 原生端**：纯 Java + Android SDK 构建，安装包内置前端静态资源，打开即现；通过 mDNS（`_http._tcp`）自动发现局域网内的 Mac，路由器重分 IP 后自动重连无需重扫，具备原生屏幕常亮与细腻震动反馈。
- **纯局域网安全配对**：默认在本地监听 `17890` 端口，使用 `SecRandomCopyBytes` 生成 128 位随机 Token 并以常量时间比对鉴权。首次扫码配对写入本地存储后自动抹除地址栏参数，可随时在 Mac 主窗口一键重置配对码，全程不经过任何云端服务器。

## 快速上手

### 1. 编译安装 Mac 端

确认已安装 Xcode Command Line Tools（未安装可执行 `xcode-select --install`）与抖音 Mac 桌面版（`/Applications/抖音.app`），克隆仓库并运行安装脚本：

```bash
git clone https://github.com/MeloMei/CouchSwipe.git
cd CouchSwipe
./install.sh --launch
```

脚本会将源码编译、打包并本地签名至 `~/Applications/躺刷.app`（不带 `--launch` 则仅安装不自动启动）。

### 2. 授予辅助功能权限

首次打开「躺刷」主窗口：

1. 点击右侧状态卡中的 **「前往授权辅助功能」**，在「系统设置 → 隐私与安全性 → 辅助功能」中开启 **「躺刷」**。
2. 回到「躺刷」窗口点击 **「重新检测」**，确认状态变为「已授权」。
3. 若首次通信时 macOS 弹出「本地网络」访问提示，请点击允许。

### 3. 连接手机遥控

确保手机与 Mac 连接在同一局域网（同一 Wi-Fi）：

- **方式 A：手机浏览器扫码（零安装，推荐）**
  直接用手机相机或浏览器扫描 Mac「躺刷」主窗口左侧二维码即可开始遥控。iOS Safari / Android Chrome 均可「添加到主屏幕」以全屏独立窗口运行。

- **方式 B：编译安装原生 Android 客户端（可选）**
  若本机已安装 JDK 17+、`zip` 及 Android SDK（需 `platforms;android-34` 与 `build-tools;35.0.0`）：
  ```bash
  export ANDROID_HOME="$HOME/Library/Android/sdk" # 按实际 SDK 路径调整
  ./android/build_local.sh
  ```
  若本机未装 Android SDK，但已安装并登录 `google-colab-cli`（首次可执行 `colab usage` 登录），可通过云端沙盒编译取回 APK：
  ```bash
  ./android/build_via_colab.sh
  ```
  生成的安装包位于 `android/build/CouchSwipe.apk`。安装打开后会自动通过 mDNS 搜索局域网内的 Mac，首次复制粘贴配对链接或配对码即可完成绑定，后续打开自动直连。

## 手势与操作一览

### 触控区手势

| 区域 / 模式 | 手势 | 功能 | Mac 端底层动作 |
| :--- | :--- | :--- | :--- |
| 触控区（刷视频模式） | 上滑 | 下一条视频 | 发送 `↓` |
| 触控区（刷视频模式） | 下滑 | 上一条视频 | 发送 `↑` |
| 触控区 | 轻点 | 播放 / 暂停 | 发送 `Space` |
| 触控区 | 双击 | 点赞 | 发送 `Z` |
| 触控区 | 长按不放 | 2.0× 倍速播放，松开恢复原速 | 按住 / 释放 `→`（含 60s 超时释放保护） |
| 触控区 | 左滑 / 右滑 | 快退 / 快进 | 发送 `←` / `→` |
| 右侧音量条（右 18%） | 上下拖动 | 调节音量 | 系统音量 `0–100`；HDMI 输出自动降级为 `Shift` + `=` / `-` |
| 触控区（评论滚屏模式） | 上下拖动 | 滚动评论列表（松手惯性滑行） | 光标自动移至右侧评论抽屉并发送像素级滚轮事件 |

### 快捷栏与面板功能

| 位置 | 按钮 | 说明 | 对应抖音快捷键 / 系统动作 |
| :--- | :--- | :--- | :--- |
| 快捷栏 / 顶部胶囊 | 评论 | 开关抖音评论区，并同步切换「评论滚屏模式」 | `X` |
| 快捷栏 | 清屏 | 切换抖音界面清屏模式 | `J` |
| 快捷栏 | 全屏 | 切换抖音全屏模式 | `H` |
| 快捷栏 | 静音 | 切换系统音频静音 | `osascript` 输出静音 |
| 快捷栏 | 休眠定时 | 15 / 30 / 45 / 60 分钟定时、息屏退出抖音开关、二次确认立即停播关屏 | 退出抖音（或暂停并静音）+ `pmset displaysleepnow` |
| 快捷栏 | 打开抖音 | 启动或唤起抖音，存在外接显示器时自动移至外接屏 | 打开 `/Applications/抖音.app` + 窗口移屏 |
| 更多面板 | 收藏 | 收藏当前视频 | `C` |
| 更多面板 | 网页全屏 | 切换抖音网页全屏模式 | `Y` |
| 更多面板 | 手势速查 / 重新配对 / 刷新连接 | 查看手势提示、更换配对码或重新发起连接探测 | 前端状态与 mDNS 重扫 |

> **Mac 窗口小贴士**：按 `⌘W` 关闭窗口后服务仍在后台监听；按 `⌘0`（菜单栏「窗口 → 躺刷」）或点击程序坞图标可重新呼出主窗口，`⌘Q` 完全退出应用。终端可执行 `~/Applications/躺刷.app/Contents/MacOS/CouchSwipe --check` 输出环境诊断信息，或用 `--smoke-test` 运行本地自检。

## 目录结构

```text
CouchSwipe/
├── Assets/          # 应用图标资源 (AppIcon.png / AppIcon.icns)
├── Sources/         # macOS 原生端源码 (SwiftUI 窗口、HTTP 服务、按键与音频控制、休眠逻辑)
├── web/             # 零依赖手机触控端前端 (index.html / manifest.webmanifest / icon.svg)
├── android/         # 原生 Android 客户端源码与无 Gradle 快速构建脚本
├── install.sh       # macOS 一键编译、打包与本地签名脚本
├── README.md        # 英文说明文档
├── README.zh-CN.md  # 简体中文说明文档
└── LICENSE          # MIT 许可证
```

## 环境要求

- **Mac 端**：Apple Silicon（`arm64`）Mac，macOS 14.0（Sonoma）及以上；Xcode Command Line Tools；[抖音 Mac 桌面版](https://www.douyin.com/)（安装于 `/Applications/抖音.app`）。
- **手机端**：iOS / Android 现代浏览器均可直接扫码使用；原生 Android 客户端需 Android 8.0（API 26）及以上。

## 常见问题

**1. 重新执行 `./install.sh` 编译后，系统设置里「辅助功能」明明开着，为什么仍提示未授权？**
`install.sh` 采用本地临时签名（ad-hoc `codesign`），每次重新编译后二进制哈希变化，macOS 隐私权限数据库（TCC）中的旧记录不会自动匹配新文件。请前往「系统设置 → 隐私与安全性 → 辅助功能」，将「躺刷」开关先关闭再重新打开（或移除后重新添加 `~/Applications/躺刷.app`），随后点击主窗口「重新检测」即可。

**2. 手机和 Mac 在同一个 Wi-Fi 下，为什么扫码打不开或提示未连接？**
- **检查手机代理分流**：若手机开启了 Clash、Surge、Shadowrocket、Stash 等工具（尤其是 TUN 或全局模式），请将局域网私有网段（`192.168.0.0/16`、`10.0.0.0/8`、`172.16.0.0/12`）及 `*.local` 规则设为 `DIRECT` 直连，避免局域网请求被转发至外部代理节点。
- **检查网络隔离与权限**：确认路由器未开启「AP 隔离 / 访客网络」，并在 macOS「系统设置 → 隐私与安全性 → 本地网络」中允许「躺刷」访问局域网。

**3. 外接显示器走 HDMI / DP 音频时，为什么不能直接设音量百分比或点系统静音？**
macOS 对绝大多数 HDMI / DisplayPort 数字音频通道禁用了系统级音量控制。躺刷检测到当前输出设备不支持系统调音时会自动切换为 `HDMI` 档位模式，在右侧滑轨上下拖动时直接向抖音发送应用内音量加减快捷键（`Shift` + `=` / `-`）。

**4. 服务端口与配对信息保存在哪里？**
保存在 `~/Library/Application Support/CouchSwipe/config.json`（文件权限 `0600`），默认端口为 `17890`。如需调整端口可修改其中的 `port` 字段（`1024–65535`）后重启「躺刷」；如需吊销旧手机的访问权限，点击主窗口左下角「重置配对码」即可。

## License

基于 [MIT License](LICENSE) 开源，Copyright (c) 2026 MeloMei。
