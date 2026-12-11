import AppKit
import Foundation
import SwiftUI

// MARK: - Headless CLI Modes

private func printJSON(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        fputs("{\"error\":\"json_encode_failed\"}\n", stderr)
        exit(1)
    }
    print(text)
}

private func runCheckMode() -> Never {
    let configStore = ConfigStore()
    let controller = DouyinController(configStore: configStore)
    let report = controller.checkReportDictionary()
    printJSON(report)
    exit(0)
}

private struct HTTPResponseSnapshot {
    let statusCode: Int
    let body: Data
    var json: [String: Any]? {
        try? JSONSerialization.jsonObject(with: body, options: []) as? [String: Any]
    }
}

private func performSyncHTTP(
    url: URL,
    method: String = "GET",
    headers: [String: String] = [:],
    bodyObject: [String: Any]? = nil
) throws -> HTTPResponseSnapshot {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
    request.httpMethod = method
    for (k, v) in headers {
        request.setValue(v, forHTTPHeaderField: k)
    }
    if let bodyObject = bodyObject {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [])
    }

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 5.0
    config.timeoutIntervalForResource = 5.0
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let semaphore = DispatchSemaphore(value: 0)
    var outData: Data?
    var outResponse: HTTPURLResponse?
    var outError: Error?

    session.dataTask(with: request) { data, response, error in
        outData = data
        outResponse = response as? HTTPURLResponse
        outError = error
        semaphore.signal()
    }.resume()

    if semaphore.wait(timeout: .now() + 6.0) == .timedOut {
        throw NSError(domain: "SmokeTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP 请求超时: \(url.absoluteString)"])
    }
    if let err = outError {
        throw err
    }
    guard let httpResp = outResponse else {
        throw NSError(domain: "SmokeTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少 HTTP 响应"])
    }
    return HTTPResponseSnapshot(statusCode: httpResp.statusCode, body: outData ?? Data())
}

private func assertCondition(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw NSError(domain: "SmokeTest", code: 3, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func checkDouyinLaunchEnvironment() throws {
    let flag = "ELECTRON_RUN_AS_NODE"
    let initial = ProcessInfo.processInfo.environment
    try assertCondition(getenv(flag) == nil && initial[flag] == nil, "进程入口应清除 Electron 的 Node 模式")
    try assertCondition(setenv(flag, "1", 1) == 0, "无法模拟 Electron 调用方")
    defer { unsetenv(flag) }

    let configuration = DouyinController.douyinLaunchConfiguration()
    try assertCondition(getenv(flag) == nil && ProcessInfo.processInfo.environment == initial,
                        "拉起抖音应只清除 ELECTRON_RUN_AS_NODE")
    try assertCondition(configuration.environment.isEmpty, "启动配置应保留系统默认的 GUI 环境")
}

private func checkDouyinWindowWait() throws {
    var pid = 1
    var exited = false
    var lookups = 0
    let stopped: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(
        of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { _ in exited },
        runningApp: { lookups += 1; return nil },
        findWindow: { _ in exited = true; return nil }
    )
    try assertCondition(stopped == .failure(.exited) && lookups == 1 &&
                        DouyinWindowError.exited.rawValue == "抖音启动后意外退出，请重试",
                        "抖音在等待窗口时退出，应复查进程并报告启动后退出")

    let handoff = DouyinController.waitForWindow(
        of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { $0 == 1 },
        runningApp: { 2 }, findWindow: { $0 == 2 ? "推荐窗口" : nil }
    )
    try assertCondition(handoff == .success("推荐窗口") && pid == 2, "推荐流应使用接替进程的窗口和 PID")

    let timeout: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(
        of: &pid, until: .distantPast, isTerminated: { _ in false },
        runningApp: { lookups += 1; return nil }, findWindow: { _ in nil }
    )
    try assertCondition(timeout == .failure(.notReady) && lookups == 1, "进程存活但窗口超时，应报告窗口尚未就绪")
}

private func runSmokeTestMode() -> Never {
    let configStore = ConfigStore(ephemeralForSmokeTest: true)
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true)
    let server = HttpServer(configStore: configStore, controller: controller, enableBonjour: false)

    do {
        try checkDouyinLaunchEnvironment()
        try checkDouyinWindowWait()
        let port = try server.start(port: 0, timeoutSec: 5.0)
        defer {
            controller.cancelSleepTimer(notify: false)
            server.stop()
        }

        let base = "http://127.0.0.1:\(port)"
        let token = configStore.token
        let postSleep = { (body: [String: Any]) throws -> [String: Any] in
            let response = try performSyncHTTP(
                url: URL(string: "\(base)/api/sleep")!,
                method: "POST",
                headers: ["X-Auth-Token": token],
                bodyObject: body
            )
            try assertCondition(response.statusCode == 200, "POST /api/sleep 应返回 200，实际为 \(response.statusCode)")
            return response.json ?? [:]
        }

        // 1. Missing token -> 401
        let unauth = try performSyncHTTP(url: URL(string: "\(base)/api/status")!)
        try assertCondition(unauth.statusCode == 401, "无 token /api/status 应返回 401，实际为 \(unauth.statusCode)")

        // 2. Wrong token -> 401
        let wrong = try performSyncHTTP(
            url: URL(string: "\(base)/api/status")!,
            headers: ["X-Auth-Token": "00000000000000000000000000000000"]
        )
        try assertCondition(wrong.statusCode == 401, "错误 token /api/status 应返回 401，实际为 \(wrong.statusCode)")
        try assertCondition(!controller.remoteActivity().clientConnected(), "未鉴权请求不应记录手机心跳")

        // 3. Valid token -> 200 and full status JSON
        let statusResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/status")!,
            headers: ["X-Auth-Token": token]
        )
        try assertCondition(statusResp.statusCode == 200, "有效 token /api/status 应返回 200，实际为 \(statusResp.statusCode)")
        let statusJSON = statusResp.json ?? [:]
        try assertCondition((statusJSON["ok"] as? Bool) == true, "/api/status ok 应为 true")
        try assertCondition((statusJSON["port"] as? Int) == port, "/api/status port 不匹配")
        try assertCondition(statusJSON["host"] is String, "/api/status 缺少 host")
        try assertCondition(statusJSON["ip"] is String, "/api/status 缺少 ip")
        try assertCondition(statusJSON["accessibility"] is Bool, "/api/status 缺少 accessibility")
        try assertCondition(statusJSON["douyinRunning"] is Bool, "/api/status 缺少 douyinRunning")
        try assertCondition(statusJSON["douyinFrontmost"] is Bool, "/api/status 缺少 douyinFrontmost")
        try assertCondition((statusJSON["douyinFeedState"] as? String).flatMap(DouyinFeedState.init(rawValue:)) != nil, "/api/status 推荐流状态无效")
        try assertCondition(statusJSON["douyinOpening"] as? Bool == false, "初始开刷状态应为 false")
        try assertCondition(statusJSON["douyinFeedError"] is NSNull, "初始开刷错误应为 null")
        let feedCases: [(String?, Bool, DouyinFeedState)] = [
            ("https://www.douyin.com/?recommend=1", false, .recommend),
            ("https://www.douyin.com/?recommend=1&from_nav=1", false, .recommend),
            ("https://www.douyin.com/jingxuan", false, .discover),
            ("https://www.douyin.com/follow", false, .other),
            ("https://www.douyin.com/?recommend=10", false, .other),
            ("about:blank", false, .unknown), (nil, false, .unknown),
            ("https://www.douyin.com/", true, .recommend)
        ]
        for (url, hasSlideList, expected) in feedCases {
            try assertCondition(DouyinController.classifyFeedState(urlString: url, hasSlideList: hasSlideList) == expected,
                                "页面分类错误：\(url ?? "nil")，应为 \(expected.rawValue)")
        }
        try assertCondition(statusJSON["volumeAdjustable"] is Bool, "/api/status 缺少 volumeAdjustable")
        try assertCondition((statusJSON["sleepTimerRemainingSec"] as? Int) == 0, "初始 sleepTimerRemainingSec 应为 0")
        try assertCondition((statusJSON["sleepTimerTotalSec"] as? Int) == 0, "初始 sleepTimerTotalSec 应为 0")
        try assertCondition(statusJSON["customSleepMinutes"] is NSNull, "初始 customSleepMinutes 应为 null")
        try assertCondition(controller.remoteActivity().clientConnected(), "鉴权通过的 /api/status 应记录手机心跳")

        // 4. POST /api/sleep timer -> positive remaining seconds
        let timerResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/sleep")!,
            method: "POST",
            headers: ["X-Auth-Token": token],
            bodyObject: ["mode": "timer", "minutes": 5, "quitDouyin": true]
        )
        try assertCondition(timerResp.statusCode == 200, "POST /api/sleep timer 应返回 200")
        let timerJSON = timerResp.json ?? [:]
        try assertCondition((timerJSON["ok"] as? Bool) == true, "POST /api/sleep timer ok 应为 true")
        let timerStatus = timerJSON["status"] as? [String: Any] ?? [:]
        let remAfterStart = timerStatus["sleepTimerRemainingSec"] as? Int ?? 0
        try assertCondition(remAfterStart > 0 && remAfterStart <= 300, "定时剩余秒数异常: \(remAfterStart)")
        try assertCondition((timerStatus["sleepTimerTotalSec"] as? Int) == 300, "5 分钟定时 sleepTimerTotalSec 应为 300")
        try assertCondition((timerStatus["customSleepMinutes"] as? Int) == 5, "非预设的 5 分钟应记为 customSleepMinutes")
        try assertCondition(controller.remoteActivity().actionLabel == "定时 5 分", "/api/sleep 应记录动作回执")

        // 4b. Custom durations: 180 accepted and remembered, a preset leaves the memory alone, 181 rejected.
        let longJSON = try postSleep(["mode": "timer", "minutes": 180])
        let longStatus = longJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((longJSON["ok"] as? Bool) == true, "180 分钟定时应被接受")
        try assertCondition((longStatus["sleepTimerTotalSec"] as? Int) == 10_800, "180 分钟定时 sleepTimerTotalSec 应为 10800")
        try assertCondition((longStatus["customSleepMinutes"] as? Int) == 180, "180 分钟应记为 customSleepMinutes")

        let presetJSON = try postSleep(["mode": "timer", "minutes": 30])
        let presetStatus = presetJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((presetStatus["sleepTimerTotalSec"] as? Int) == 1_800, "30 分钟定时 sleepTimerTotalSec 应为 1800")
        try assertCondition((presetStatus["customSleepMinutes"] as? Int) == 180, "预设时长不应覆盖已记住的自定义时长")

        let tooLongJSON = try postSleep(["mode": "timer", "minutes": 181])
        try assertCondition((tooLongJSON["ok"] as? Bool) == false, "181 分钟定时应被拒绝")

        let hugeJSON = try postSleep(["mode": "timer", "minutes": 1e30, "quitDouyin": false])
        let hugeStatus = hugeJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((hugeJSON["ok"] as? Bool) == false, "超大数值应被拒绝")
        try assertCondition((hugeStatus["sleepAction"] as? String) == "quit", "无效时长不应改写休眠动作")
        try assertCondition((hugeStatus["sleepTimerTotalSec"] as? Int) == 1_800, "无效时长不应改写当前定时")
        try assertCondition((hugeStatus["customSleepMinutes"] as? Int) == 180, "无效时长不应改写自定义时长")

        // 5. POST /api/sleep cancel -> remaining seconds reset to 0
        let cancelResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/sleep")!,
            method: "POST",
            headers: ["X-Auth-Token": token],
            bodyObject: ["mode": "cancel"]
        )
        try assertCondition(cancelResp.statusCode == 200, "POST /api/sleep cancel 应返回 200")
        let cancelJSON = cancelResp.json ?? [:]
        try assertCondition((cancelJSON["ok"] as? Bool) == true, "POST /api/sleep cancel ok 应为 true")
        let cancelStatus = cancelJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((cancelStatus["sleepTimerRemainingSec"] as? Int) == 0, "取消后 sleepTimerRemainingSec 应归零")
        try assertCondition((cancelStatus["sleepTimerTotalSec"] as? Int) == 0, "取消后 sleepTimerTotalSec 应归零")

        let replacedGeneration = controller.startSleepTimer(seconds: 300)
        let newGeneration = controller.startSleepTimer(seconds: 600)
        let expiredAt = Date().addingTimeInterval(900)
        try assertCondition(!controller.sleepTimerDidFire(generation: replacedGeneration, at: expiredAt), "改设后的旧回调不应触发休眠")
        let replacement = controller.sleepTimerSnapshot()
        try assertCondition(replacement.remainingSec > 0 && replacement.totalSec == 600, "旧回调不应清除新定时")
        controller.cancelSleepTimer()
        try assertCondition(!controller.sleepTimerDidFire(generation: newGeneration, at: expiredAt), "取消后的旧回调不应触发休眠")
        let cancelled = controller.sleepTimerSnapshot()
        try assertCondition(cancelled.remainingSec == 0 && cancelled.totalSec == 0, "取消后的定时快照应归零")
        let activeGeneration = controller.startSleepTimer(seconds: 300)
        try assertCondition(controller.sleepTimerDidFire(generation: activeGeneration, at: expiredAt), "当前代际到期应触发休眠")
        try assertCondition(!controller.sleepTimerDidFire(generation: activeGeneration, at: expiredAt), "同一代际只能触发一次")

        // 6. Static web routes (index.html, manifest.webmanifest, icon.svg)
        let indexResp = try performSyncHTTP(url: URL(string: "\(base)/")!)
        try assertCondition(indexResp.statusCode == 200, "GET / 应返回 200，实际为 \(indexResp.statusCode)")
        let manifestResp = try performSyncHTTP(url: URL(string: "\(base)/manifest.webmanifest")!)
        try assertCondition(manifestResp.statusCode == 200, "GET /manifest.webmanifest 应返回 200，实际为 \(manifestResp.statusCode)")
        let iconResp = try performSyncHTTP(url: URL(string: "\(base)/icon.svg")!)
        try assertCondition(iconResp.statusCode == 200, "GET /icon.svg 应返回 200，实际为 \(iconResp.statusCode)")

        // 7. POST /api/action dry-run sanity check
        let actResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/action")!,
            method: "POST",
            headers: ["X-Auth-Token": token],
            bodyObject: ["action": "next"]
        )
        try assertCondition(actResp.statusCode == 200 && (actResp.json?["ok"] as? Bool) == true, "POST /api/action dry-run 失败")
        try assertCondition(controller.remoteActivity().actionLabel == "上滑 · 下一条", "/api/action 应记录动作回执")

        for action in ["launch_douyin", "start_watching"] {
            let launch = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                             headers: ["X-Auth-Token": token], bodyObject: ["action": action])
            try assertCondition(launch.statusCode == 200 && launch.json?["ok"] as? Bool == true, "\(action) dry-run 失败")
            let accepted = launch.json?["status"] as? [String: Any]
            try assertCondition(launch.json?["pending"] as? Bool == true && accepted?["douyinOpening"] as? Bool == true,
                                "冷启动应先返回进行中的回执")
            try assertCondition(accepted?["douyinFeedError"] is NSNull, "重试时应清除上次错误")
            let deadline = Date().addingTimeInterval(2)
            var finished: [String: Any] = [:]
            repeat {
                let poll = try performSyncHTTP(url: URL(string: "\(base)/api/status")!, headers: ["X-Auth-Token": token])
                finished = poll.json ?? [:]
                if finished["douyinOpening"] as? Bool == false { break }
                Thread.sleep(forTimeInterval: 0.02)
            } while Date() < deadline
            try assertCondition(finished["douyinOpening"] as? Bool == false &&
                                finished["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue &&
                                finished["douyinFeedError"] as? String == "自检模拟抖音未能启动", "模拟启动失败应回传真实状态和原因")
            try assertCondition(controller.remoteActivity().actionLabel == "一键开刷", "\(action) 应记录开刷回执")
        }

        let quit = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                       headers: ["X-Auth-Token": token], bodyObject: ["action": "quit_douyin"])
        let quitStatus = quit.json?["status"] as? [String: Any]
        try assertCondition(quit.statusCode == 200 && quit.json?["ok"] as? Bool == true &&
                            controller.remoteActivity().actionLabel == "退出抖音", "退出抖音应成功并记录回执")
        try assertCondition(quitStatus?["douyinRunning"] as? Bool == false &&
                            quitStatus?["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue &&
                            quitStatus?["douyinOpening"] as? Bool == false && quitStatus?["douyinFeedError"] is NSNull,
                            "抖音未运行时退出应清除上次开刷状态")

        configStore.setQuitDouyinOnSleep(false)
        let power = try postSleep(["mode": "now", "quitDouyin": true])
        try assertCondition(power["ok"] as? Bool == true && controller.remoteActivity().actionLabel == "锁屏关屏",
                            "立即收工应成功并记录锁屏关屏回执")
        let powerStatus = power["status"] as? [String: Any]
        try assertCondition(powerStatus?["sleepAction"] as? String == "mute", "立即收工不应改写 Mac 的息屏偏好")

        printJSON([
            "ok": true,
            "boundPort": port,
            "checks": [
                "missingTokenReturns401": true,
                "wrongTokenReturns401": true,
                "statusJsonValid": true,
                "sleepTimerSetAndCancel": true,
                "staleSleepTimerCallbacksIgnored": true,
                "hugeSleepDurationRejectedWithoutChangingConfig": true,
                "customSleepMinutesRememberedAndBounded": true,
                "statusReportsSleepTotalAndCustom": true,
                "remoteHeartbeatAndReceipt": true,
                "staticWebRoutes200": true,
                "feedStatusFields": true,
                "feedClassification": true,
                "launchDryRunAndReceipt": true,
                "coldLaunchPendingAndFailure": true,
                "douyinLaunchEnvironment": true,
                "windowWaitExitHandoffAndTimeout": true,
                "actionDryRun": true,
                "quitDouyinDryRunAndReceipt": true,
                "lockAndDisplaySleepDryRunAndReceipt": true,
                "sleepNowPreservesSleepAction": true,
                "canResolveLockScreenSymbol": DouyinController.canResolveLockScreenSymbol()
            ]
        ])
        exit(0)
    } catch {
        fputs("Smoke test failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

// MARK: - Offscreen Window Previews

/// Renders the main window states to 2x PNGs without creating a window, activating the app, or starting the server.
@MainActor
private func runRenderPreviewMode(outputPath: String) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let outputDir = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    } catch {
        fputs("无法创建预览目录: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    let configStore = ConfigStore(ephemeralForSmokeTest: true)
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true)
    var written: [String: Any] = [:]

    for scene in MainWindowPreviewScene.allCases {
        let viewModel = MainWindowViewModel(configStore: configStore, controller: controller, loadsLiveState: false)
        scene.configure(viewModel)
        let content = MainWindowView(viewModel: viewModel)
            .environment(\.colorScheme, scene.colorScheme)
            .environment(\.displayScale, 2)
            .environment(\.isSnapshot, true)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2

        let fileURL = outputDir.appendingPathComponent(scene.fileName, isDirectory: false)
        guard let cgImage = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            fputs("渲染失败: \(scene.fileName)\n", stderr)
            exit(1)
        }
        do {
            try png.write(to: fileURL, options: .atomic)
        } catch {
            fputs("写入失败: \(fileURL.path) \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        written[scene.fileName] = ["path": fileURL.path, "pixelWidth": cgImage.width, "pixelHeight": cgImage.height, "bytes": png.count]
    }

    printJSON(["ok": true, "previews": written])
    exit(0)
}

// MARK: - Dock Application Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let configStore = ConfigStore()
    private lazy var controller = DouyinController(configStore: configStore)
    private lazy var server = HttpServer(configStore: configStore, controller: controller, enableBonjour: true)
    private lazy var viewModel = MainWindowViewModel(configStore: configStore, controller: controller)

    private var window: NSWindow!
    private var dockBadgeTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = buildMainMenu()

        controller.onStateDidChange = { [weak self] in
            guard let self else { return }
            self.updateDockBadge()
            if self.isWindowVisible {
                self.viewModel.refreshSnapshot(refreshAudioInBackground: false)
            }
        }

        do {
            let bound = try server.start(port: configStore.port)
            viewModel.setServerState(running: true, port: bound, error: nil)
        } catch {
            viewModel.setServerState(running: false, port: configStore.port, error: error.localizedDescription)
        }

        window = buildMainWindow()
        showMainWindow()

        // The window is usually closed while the phone drives playback, so the sleep countdown lives on the Dock tile.
        updateDockBadge()
        dockBadgeTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.updateDockBadge()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        dockBadgeTimer?.invalidate()
        viewModel.stopLivePolling()
        controller.cancelSleepTimer(notify: false)
        server.stop()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if isWindowVisible {
            viewModel.startLivePolling()
        } else {
            viewModel.stopLivePolling()
        }
    }

    private var isWindowVisible: Bool {
        window?.occlusionState.contains(.visible) == true
    }

    @objc private func showMainWindow() {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        viewModel.startLivePolling()
    }

    private func buildMainWindow() -> NSWindow {
        let hostingView = NSHostingView(rootView: MainWindowView(viewModel: viewModel))
        // The root view fixes its width and hugs its height, so the window follows the content without animating.
        hostingView.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hostingView.fittingSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "躺刷"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Only the title strip drags the window, so the volume slider never moves it.
        window.isMovableByWindowBackground = false
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0x0F / 255, green: 0x0F / 255, blue: 0x12 / 255, alpha: 1)
                : NSColor(srgbRed: 0xF7 / 255, green: 0xF6 / 255, blue: 0xF3 / 255, alpha: 1)
        }
        window.tabbingMode = .disallowed
        // The Window menu has its own ⌘0 item that also works while the window is closed.
        window.isExcludedFromWindowsMenu = true
        // Closing only hides the window; the remote server keeps serving the phone until ⌘Q.
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.setContentSize(hostingView.fittingSize)
        window.addTitlebarAccessoryViewController(buildPairingAccessory())
        window.delegate = self
        window.center()
        return window
    }

    private func buildPairingAccessory() -> NSTitlebarAccessoryViewController {
        let artwork = NSHostingView(rootView: PairingTitlebarButton(viewModel: viewModel))
        artwork.frame.size = artwork.fittingSize
        artwork.autoresizingMask = [.width, .height]

        let container = NSView(frame: artwork.frame)
        container.addSubview(artwork)
        let button = PairingTitlebarHitTarget(frame: NSRect(
            x: 0, y: 0,
            width: artwork.frame.width - MainWindowLayout.pairingButtonTrailingInset,
            height: MainWindowLayout.pairingButtonHeight
        ))
        button.autoresizingMask = [.minYMargin]
        button.isTransparent = true
        button.toolTip = "手机扫码配对"
        button.setAccessibilityLabel("配对")
        button.target = self
        button.action = #selector(togglePairing)
        container.addSubview(button)

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = container
        accessory.layoutAttribute = .right
        return accessory
    }

    @objc private func togglePairing() {
        if viewModel.pairingVisible {
            viewModel.hidePairing()
        } else {
            viewModel.showPairing()
        }
    }

    private func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于躺刷", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏躺刷", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出躺刷", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        addSubmenu(appMenu, titled: "躺刷", to: mainMenu)

        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        addSubmenu(editMenu, titled: "编辑", to: mainMenu)

        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(.separator())
        let showItem = windowMenu.addItem(withTitle: "躺刷", action: #selector(showMainWindow), keyEquivalent: "0")
        showItem.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        addSubmenu(windowMenu, titled: "窗口", to: mainMenu)
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }

    private func addSubmenu(_ submenu: NSMenu, titled title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    private func updateDockBadge() {
        let remaining = controller.sleepTimerSnapshot().remainingSec
        NSApp.dockTile.badgeLabel = remaining > 0 ? "\(max(1, Int(ceil(Double(remaining) / 60.0))))分" : nil
    }
}

// MARK: - Entry Point

// Electron hosts set this for their own helpers. CouchSwipe launches GUI applications.
unsetenv("ELECTRON_RUN_AS_NODE")
let arguments = CommandLine.arguments
if arguments.contains("--check") {
    runCheckMode()
} else if arguments.contains("--smoke-test") {
    runSmokeTestMode()
} else if let flagIndex = arguments.firstIndex(of: "--render-preview") {
    guard flagIndex + 1 < arguments.count else {
        fputs("用法: --render-preview <输出目录>\n", stderr)
        exit(2)
    }
    MainActor.assumeIsolated {
        runRenderPreviewMode(outputPath: arguments[flagIndex + 1])
    }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
