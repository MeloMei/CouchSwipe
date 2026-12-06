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

private func runSmokeTestMode() -> Never {
    let configStore = ConfigStore(ephemeralForSmokeTest: true)
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true)
    let server = HttpServer(configStore: configStore, controller: controller, enableBonjour: false)

    do {
        let port = try server.start(port: 0, timeoutSec: 5.0)
        defer {
            controller.cancelSleepTimer(notify: false)
            server.stop()
        }

        let base = "http://127.0.0.1:\(port)"
        let token = configStore.token

        // 1. Missing token -> 401
        let unauth = try performSyncHTTP(url: URL(string: "\(base)/api/status")!)
        try assertCondition(unauth.statusCode == 401, "无 token /api/status 应返回 401，实际为 \(unauth.statusCode)")

        // 2. Wrong token -> 401
        let wrong = try performSyncHTTP(
            url: URL(string: "\(base)/api/status")!,
            headers: ["X-Auth-Token": "00000000000000000000000000000000"]
        )
        try assertCondition(wrong.statusCode == 401, "错误 token /api/status 应返回 401，实际为 \(wrong.statusCode)")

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
        try assertCondition(statusJSON["volumeAdjustable"] is Bool, "/api/status 缺少 volumeAdjustable")
        try assertCondition((statusJSON["sleepTimerRemainingSec"] as? Int) == 0, "初始 sleepTimerRemainingSec 应为 0")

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

        printJSON([
            "ok": true,
            "boundPort": port,
            "checks": [
                "missingTokenReturns401": true,
                "wrongTokenReturns401": true,
                "statusJsonValid": true,
                "sleepTimerSetAndCancel": true,
                "staticWebRoutes200": true,
                "actionDryRun": true
            ]
        ])
        exit(0)
    } catch {
        fputs("Smoke test failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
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
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: MainWindowLayout.size),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "躺刷"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.tabbingMode = .disallowed
        // The Window menu has its own ⌘0 item that also works while the window is closed.
        window.isExcludedFromWindowsMenu = true
        // Closing only hides the window; the remote server keeps serving the phone until ⌘Q.
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindowView(viewModel: viewModel))
        window.setContentSize(MainWindowLayout.size)
        window.delegate = self
        window.center()
        return window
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
        let remaining = controller.sleepTimerRemainingSec()
        NSApp.dockTile.badgeLabel = remaining > 0 ? "\(max(1, Int(ceil(Double(remaining) / 60.0))))分" : nil
    }
}

// MARK: - Entry Point

let arguments = CommandLine.arguments
if arguments.contains("--check") {
    runCheckMode()
} else if arguments.contains("--smoke-test") {
    runSmokeTestMode()
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
