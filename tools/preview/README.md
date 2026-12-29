# 网页端预览工具

不用真机和 Mac，直接看 `web/index.html` 在 Pixel 9（412×915，DPR 2.625，带触摸，UA 含 `Chrome/` 因而启用玻璃折射）上的样子。零依赖，只要 Node 26 和本机的 chrome-headless-shell。

- `mock_mac.mjs`：模拟 Mac 端服务，接口、字段、鉴权、错误文案对照 `Sources/HttpServer.swift` 与 `DouyinController.swift`，状态在内存里，动作会真的改变状态。
- `shoot.mjs`：无头截图、步骤脚本、抽帧、连拍、比图。
- `scenes.mjs`：一条命令截全部主要状态，并拼总览图。
- `flows.test.mjs`：主要流程的自动检查，走真实触摸，断言发出的请求和界面最终状态；`remote.mjs` 是它用的手机遥控器。
- `fixtures/`：评论、合集、图片（本地生成的 SVG，不访问外网）。

## 流程检查

改完 `web/` 或合并后跑一遍，本机约 45 秒；PR 里由 CI 的 `web` 任务跑同一条命令。

```bash
node --test tools/preview/flows.test.mjs
node --test --test-name-pattern 收工 tools/preview/flows.test.mjs   # 只跑名字里带「收工」的
```

每条流程用自己的页面和 mock。页面有未捕获异常、多发少发请求、顺序或参数不对、浮层打不开或关不掉，都会失败，并打印已收到的请求和当时屏幕上的字。

加流程时：控件按读屏能读到的角色和名称找（`tap('button', '收藏')`），文字按屏幕上看得见的断言（`sees('已收藏')`），请求用 `sent({ action: 'favorite' })` 逐条报出；不带参数的 `sent()` 表示到此没有别的请求。不要用 id、类名和动画时长，改结构和动效时才不会误报。改了按钮名称或提示文案，要同步改这里。

需要 Node 22 以上。本机用默认的 chrome-headless-shell；`COUCHSWIPE_CHROME` 是给 CI 指向 runner 自带 Chrome 用的。

## 端口与并发

- mock 默认监听 `18100`（harness 号段），**绝不使用 17890**（正式版躺刷）。其他 worker 请用自己号段：`--port 181xx`。
- `shoot.mjs` / `scenes.mjs` 默认在进程内自起一份 mock，端口随机空闲，互不冲突；也可用 `--mock 18105` 或 `--mock http://127.0.0.1:18105` 指向一份已在跑的 mock。
- 无头浏览器的调试端口是随机空闲端口（`--remote-debugging-port=0`），每次用独立临时 `--user-data-dir`，并用独立的浏览器上下文（localStorage 互不污染）。一次运行只开一个实例，正常结束、异常、Ctrl-C 都会杀掉进程并删除临时目录。

## 起 mock

```bash
node tools/preview/mock_mac.mjs --port 18100 --scene default --latency 0
# 已就绪: http://127.0.0.1:18100/?t=c0ffee00c0ffee00c0ffee00c0ffee00
```

浏览器打开上面带 `?t=` 的地址即配对并进入已连接主屏；页面读的是当前工作树的 `web/`，不缓存，改完刷新即可。

场景：`default`、`hdmi`、`not-running`、`opening`、`discover`、`other`、`background`、`ax-off`、`unauthorized`（一律 401）、`offline`（不响应）、`feed-error`、`timer-running`。运行时切换（仅供工具使用）：

```bash
curl -s -X POST localhost:18100/__mock/scene -d '{"scene":"hdmi"}'
curl -s -X POST localhost:18100/__mock/set   -d '{"video":1,"latency":800,"volume":30}'
curl -s localhost:18100/__mock/state
```

视频序号 `video`：0 无合集；1 属于「电影解说」合集（第 3 集）；2 无合集；3 属于「三分钟读懂中国史」合集；4 无合集。上滑 / 下滑在这五条里循环，切视频后约 0.7 秒合集胶囊才出现（和真机一样要等下一次读取）。

## 截图

```bash
node tools/preview/shoot.mjs --out /tmp/x home                 # 主屏，深色，玻璃 50
node tools/preview/shoot.mjs --theme light --glass 80 --reduced-motion --scene hdmi --out /tmp/x home
```

选项：`--theme dark|light`、`--glass 15..95`、`--reduced-motion`、`--scene`、`--video`、`--latency ms`、`--mock`、`--out`、`--no-token`（不预置配对）、`--path`（自定义入口，如 `/?t=<32位十六进制>` 走扫码链接配对流程）。输出 PNG 为 1082×2402。

## 步骤脚本

用 `--do "步骤; 步骤"`、重复 `--step`，或 `--steps-file steps.mjs`（`export default [...]`，元素可以是字符串或对象）：

| 步骤 | 说明 |
| --- | --- |
| `tap x y` / `press <选择器>` | 触摸点按（`Input.dispatchTouchEvent`，走真实的 pointer 事件路径，按下 160ms） |
| `swipe x1 y1 x2 y2 [ms]` | 连续派发 touchMove；事件时间戳按名义间隔推进，手势速度逐次一致 |
| `swipe-hold …` / `move x y` / `release` | 手指按住不放，用来截「跟手中」 |
| `hold x y ms` / `hold-down x y` | 长按（`hold-down` 不松手，之后 `release`） |
| `wait 300` / `wait <选择器>` / `wait <JS 表达式>` | 等毫秒 / 元素出现 / 条件成立（6 秒超时） |
| `shot 名字` | 截图到 `--out/名字.png`（截前等字体、图片、有限动画结束） |
| `scene hdmi` / `set {"video":1}` | 切 mock 场景 / 改 mock 状态 |
| `eval <JS>` | 在页面里执行（可 `return`） |
| `reload` | 重置 mock 到本次运行的起点并重新载入页面 |
| `frames 名字 <步骤>` / `burst 名字 [fps] [ms]` | 抽帧 / 连拍，见下 |

例（验收路径）：

```bash
node tools/preview/shoot.mjs --out /tmp/x --do "swipe 206 700 206 300 220; wait #seriesBar.on; shot capsule; press .sb-open; wait .ep; shot episodes; press #serList .ep:nth-child(5); wait 1400; shot switched"
```

## 抽帧与连拍

```bash
# 把「打开评论」在 0/25/50/75/100% 各截一帧 → cmt-000.png … cmt-100.png
node tools/preview/shoot.mjs --out /tmp/x --do "frames cmt press #cmtBtn"
# 滑动松手后的收尾动画；脚本触发的动作用 trigger 对象写在步骤文件里：{ frames: { name, trigger: 'poll', do: { eval: '…' } } }
node tools/preview/shoot.mjs --out /tmp/x --do "frames sw swipe 206 700 206 300 200"
# 固定帧率连拍（真实时间，默认缩到 0.5 倍），按实际时间点命名
node tools/preview/shoot.mjs --out /tmp/x --do "burst b 20 600"
```

抽帧原理：在触发事件（点按的 `click`，滑动的 `pointerup`）的处理函数跑完后，立刻在页面内暂停所有 CSS / Web 动画，再逐个把 `currentTime` 定位到所需进度，所以画面只取决于进度，不取决于时间。每个步骤结束会打印「冻结了几个有限动画」，数量为 0 说明动作没有产生 CSS / WAAPI 动画（例如纯 JS 逐帧驱动的跟手和惯性），这类动画抽不了帧，请用 `swipe-hold` 截中间态，或用 `burst`。

## 比图

```bash
node tools/preview/shoot.mjs diff a.png b.png [--out diff.png]
# {"width":1082,"height":2402,"differentPixels":0,"maxChannelDelta":0,"bounds":null}
```

零差异时退出码为 0，否则为 1；`bounds` 是差异像素的外框，`--out` 写出差异图（红色为不同处）。

## 全量清单

```bash
node tools/preview/scenes.mjs --theme both --out /tmp/all [--glass 50] [--reduced-motion] [--only home,comments]
```

每个主要状态一张图（主屏、跟手、长按倍速、音量条、静音、更多菜单、手势帮助、收工空闲与定时中、合集胶囊 / 抽屉 / 切集、评论骨架 / 列表 / 展开回复 / 带图、图片查看器、各种中央提示卡、辅助功能横幅、HDMI、顶栏定时胶囊、离线、未授权、配对各状态），写入 `<out>/<theme>/NN-名字.png`，并拼出 `<out>/overview-<theme>.png`。清单在 `scenes.mjs` 的 `GROUPS`，新增界面状态加一组步骤即可。两个主题约 80 秒。

## 已知局限

- 无头 Chrome 不是真机 WebView：没有触感反馈、`AndroidRemote` 原生桥（扫码、更新、音量键拦截都不会出现），UA 含 `Android`，所以「在『躺刷』App 中打开」一行会显示。软件渲染，玻璃折射的细节和帧率与真机不同，性能数字不能当真。
- 抽帧只覆盖 CSS 过渡、CSS 动画和 `el.animate`；`backdrop-filter` 玻璃面板（如「更多」菜单）的中间帧在少数情况下会出现两种像素结果（相同命令跑几次，0% 到 75% 有时差几十万像素），评论、选集、滑动收尾已验证逐像素一致。
- mock 里没有的东西：真实评论按需读取的延迟与失败（可用 `set {"latency":…}` 与场景粗略模拟）、真实抖音窗口的各种异常状态。
