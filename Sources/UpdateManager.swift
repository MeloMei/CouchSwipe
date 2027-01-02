import AppKit
import Foundation
import Security

struct ReleaseUpdateInfo: Equatable { let version: String; let downloadURL: URL; let htmlURL: URL }
enum ReleaseCheckResult: Equatable { case upToDate, available(ReleaseUpdateInfo), invalidRelease(String) }

enum UpdateState: Equatable {
    case idle, checking(manual: Bool), upToDate, available(ReleaseUpdateInfo), downloading(Double), installing
    case checkFailed(String), installFailed(ReleaseUpdateInfo, String)
    var candidate: ReleaseUpdateInfo? { switch self { case .available(let i), .installFailed(let i, _): i; default: nil } }
}

enum RunningSignature: Equatable {
    case adhoc, signed(designatedRequirement: String), unreadable
    static func classify(signatureFlags: UInt32?, designatedRequirement: String?) -> RunningSignature {
        guard let signatureFlags else { return .unreadable }
        if signatureFlags & SecCodeSignatureFlags.adhoc.rawValue != 0 { return .adhoc }
        return designatedRequirement?.nilIfEmpty.map { .signed(designatedRequirement: $0) } ?? .unreadable
    }
    static func ofRunningApp() -> RunningSignature {
        var running: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?, req: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return .unreadable }
        if SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req { SecRequirementCopyString(req, [], &text) }
        return classify(signatureFlags: flags, designatedRequirement: text as String?)
    }
}

final class UpdateManager: ObservableObject {
    static let expectedBundleID = "com.melomei.couchswipe", expectedAssetName = "CouchSwipe-macOS-arm64.zip", expectedAppName = "躺刷.app"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/MeloMei/CouchSwipe/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/MeloMei/CouchSwipe/releases")!, autoCheckCooldown: TimeInterval = 6 * 3600

    @Published private(set) var state: UpdateState = .idle
    var onStateDidChange: ((UpdateState) -> Void)?
    typealias ReleaseResponse = (Data?, URLResponse?, Error?) -> Void
    typealias ReleaseRequest = (String, @escaping ReleaseResponse) -> Void
    typealias SignatureCheck = (_ app: URL, _ requirement: String?) -> Bool

    private let isDryRunSmokeTest: Bool, currentVersion: String, requestRelease: ReleaseRequest
    private var ignoredVersion: String?, lastAutoCheckAt: Date?, upToDateResetWorkItem: DispatchWorkItem?, lastReportedProgress = -1.0

    init(isDryRunSmokeTest: Bool = false, currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         requestRelease: @escaping ReleaseRequest = UpdateManager.requestGitHubRelease) {
        self.isDryRunSmokeTest = isDryRunSmokeTest; self.currentVersion = currentVersion; self.requestRelease = requestRelease
    }
    var releasePageURL: URL { state.candidate?.htmlURL ?? Self.releasesPageURL }

    static func parseSemVer(_ raw: String) -> (Int, Int, Int)? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        let nums = parts.compactMap { p -> Int? in guard let v = Int(p), v >= 0, String(v) == p else { return nil }; return v }
        return parts.count == 3 && nums.count == 3 ? (nums[0], nums[1], nums[2]) : nil
    }
    static func isVersionNewer(_ remote: String, than current: String) -> Bool {
        guard let r = parseSemVer(remote), let c = parseSemVer(current) else { return false }; return r > c
    }
    static func matchesRelease(_ bundleVersion: String, target: String, current: String) -> Bool { bundleVersion == target && isVersionNewer(bundleVersion, than: current) }
    static func isTrustedGitHubAssetURL(_ url: URL, allowAPIHost: Bool = false) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, let host = c.host?.lowercased(), !host.isEmpty else { return false }
        let suffix = ".githubusercontent.com"
        return host == "github.com" || (allowAPIHost && host == "api.github.com") || (host.hasSuffix(suffix) && host.count > suffix.count)
    }

    static func parseGitHubRelease(data: Data, currentVersion: String) -> ReleaseCheckResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = json["tag_name"] as? String else { return .invalidRelease("更新响应格式异常") }
        if json["draft"] as? Bool == true || json["prerelease"] as? Bool == true { return .upToDate }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let remote = parseSemVer(version) else { return .invalidRelease("发布版本号格式异常") }
        guard let current = parseSemVer(currentVersion) else { return .invalidRelease("当前应用版本号格式异常") }
        guard remote > current else { return .upToDate }
        guard let assets = json["assets"] as? [[String: Any]], let asset = assets.first(where: { ($0["name"] as? String) == expectedAssetName }) else { return .invalidRelease("v\(version) 缺少 macOS 更新包") }
        guard let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)), isTrustedGitHubAssetURL(url) else { return .invalidRelease("v\(version) 的 macOS 更新包地址无效") }
        let html = (json["html_url"] as? String).flatMap(URL.init(string:)).flatMap { isTrustedGitHubAssetURL($0) ? $0 : nil } ?? releasesPageURL
        return .available(ReleaseUpdateInfo(version: version, downloadURL: url, htmlURL: html))
    }

    static func validateUpdateSignature(of app: URL, running: RunningSignature, check: SignatureCheck = checkStaticCodeSignature) -> NSError? {
        switch running {
        case .unreadable: makeError("无法读取当前应用的签名，请打开发布页手动更新")
        case .adhoc: check(app, nil) ? nil : makeError("更新包代码签名校验失败")
        case .signed(let req): check(app, req) ? nil : makeError("更新包签名校验未通过：签名者与当前应用不一致，或更新包已损坏")
        }
    }
    static func checkStaticCodeSignature(of app: URL, requirementText: String?) -> Bool {
        var code: SecStaticCode?, req: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        if let requirementText, SecRequirementCreateWithString(requirementText as CFString, [], &req) != errSecSuccess || req == nil { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode), req) == errSecSuccess
    }
    static func verifyWritableAppBundle(bundleURL: URL = Bundle.main.bundleURL) -> Result<URL, NSError> {
        let appURL = bundleURL.standardizedFileURL, fm = FileManager.default
        guard appURL.pathExtension.lowercased() == "app" else { return .failure(makeError("当前未在 .app 应用包内运行，请打开发布页手动更新")) }
        guard fm.isWritableFile(atPath: appURL.path), fm.isWritableFile(atPath: appURL.deletingLastPathComponent().path) else { return .failure(makeError("当前应用目录不可写，请打开发布页手动更新")) }
        return .success(appURL)
    }

    func checkForUpdates(manual: Bool) {
        guard !isDryRunSmokeTest else { return }
        switch state { case .checking: if manual { ignoredVersion = nil; setState(.checking(manual: true)) }; return; case .downloading, .installing: return; default: break }
        if !manual, let last = lastAutoCheckAt, Date().timeIntervalSince(last) < Self.autoCheckCooldown { return }
        lastAutoCheckAt = Date(); if manual { ignoredVersion = nil }; upToDateResetWorkItem?.cancel(); upToDateResetWorkItem = nil
        setState(.checking(manual: manual))
        requestRelease(currentVersion) { [weak self] data, response, error in self?.handleCheckResponse(data: data, response: response, error: error) }
    }
    func ignoreCurrentUpdate() { if case .available(let i) = state { ignoredVersion = i.version; setState(.idle) } }
    func dismissFailure() { switch state { case .checkFailed, .installFailed: setState(.idle); default: break } }
    func retry() { switch state { case .checkFailed: checkForUpdates(manual: true); case .installFailed: installUpdate(); default: break } }

    func installUpdate() {
        guard !isDryRunSmokeTest, let info = state.candidate else { return }
        guard Self.isTrustedGitHubAssetURL(info.downloadURL) else { setState(.checkFailed("更新地址无效，请打开发布页手动下载")); return }
        let targetAppURL: URL
        switch Self.verifyWritableAppBundle() { case .success(let u): targetAppURL = u; case .failure(let e): setState(.installFailed(info, e.localizedDescription)); return }
        let fm = FileManager.default, tempRoot = fm.temporaryDirectory.appendingPathComponent("CouchSwipeUpdate-\(UUID().uuidString)", isDirectory: true)
        do { try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { setState(.installFailed(info, "无法创建更新临时目录")); return }
        let zipURL = tempRoot.appendingPathComponent(Self.expectedAssetName, isDirectory: false)
        lastReportedProgress = -1.0; setState(.downloading(0))
        let delegate = SessionDelegate(allowAPIHost: false, destinationURL: zipURL, onProgress: { [weak self] p in
            DispatchQueue.main.async { guard let self, p <= 0 || p >= 1 || p - self.lastReportedProgress >= 0.01 else { return }; self.lastReportedProgress = p; self.setState(.downloading(p)) }
        }, onComplete: { [weak self] err in
            if let err { try? fm.removeItem(at: tempRoot); self?.setState(.installFailed(info, err.localizedDescription)); return }
            self?.setState(.installing)
            DispatchQueue.global(qos: .userInitiated).async { self?.extractVerifyAndLaunch(info: info, targetAppURL: targetAppURL, zipURL: zipURL, tempRoot: tempRoot) }
        })
        let (req, session) = Self.makeSession(url: info.downloadURL, version: currentVersion, timeout: 30, resource: 300, delegate: delegate)
        session.downloadTask(with: req).resume()
    }

    private static func requestGitHubRelease(currentVersion: String, completion: @escaping ReleaseResponse) {
        let (req, session) = makeSession(url: latestReleaseAPIURL, version: currentVersion, timeout: 10, resource: 10, accept: "application/vnd.github+json", delegate: SessionDelegate(allowAPIHost: true))
        session.dataTask(with: req) { data, response, error in session.finishTasksAndInvalidate(); DispatchQueue.main.async { completion(data, response, error) } }.resume()
    }
    private static func makeSession(url: URL, version: String, timeout: TimeInterval, resource: TimeInterval, accept: String? = nil, delegate: SessionDelegate) -> (URLRequest, URLSession) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        req.setValue("CouchSwipe/\(version)", forHTTPHeaderField: "User-Agent")
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = timeout; cfg.timeoutIntervalForResource = resource
        return (req, URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil))
    }

    private func handleCheckResponse(data: Data?, response: URLResponse?, error: Error?) {
        guard case .checking(let manual) = state else { return }
        if error != nil { setState(manual ? .checkFailed("无法连接 GitHub，请检查网络") : .idle); return }
        guard let http = response as? HTTPURLResponse else { setState(manual ? .checkFailed("检查更新响应异常") : .idle); return }
        guard http.statusCode == 200 else {
            let msg = (http.statusCode == 403 || http.statusCode == 429) ? "GitHub 请求受限，请稍后再试" : "检查更新失败（HTTP \(http.statusCode)）"
            setState(manual ? .checkFailed(msg) : .idle); return
        }
        switch Self.parseGitHubRelease(data: data ?? Data(), currentVersion: currentVersion) {
        case .available(let info): setState((!manual && ignoredVersion == info.version) ? .idle : .available(info))
        case .invalidRelease(let reason): setState(.checkFailed(reason))
        case .upToDate:
            guard manual else { setState(.idle); return }; setState(.upToDate)
            let item = DispatchWorkItem { [weak self] in if self?.state == .upToDate { self?.setState(.idle) } }
            upToDateResetWorkItem = item; DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
        }
    }

    private func extractVerifyAndLaunch(info: ReleaseUpdateInfo, targetAppURL: URL, zipURL: URL, tempRoot: URL) {
        let fm = FileManager.default, stagingID = UUID()
        let stagedAppURL = Self.stagingURL(for: targetAppURL, id: stagingID), extractDir = tempRoot.appendingPathComponent("extract", isDirectory: true)
        do {
            defer { try? fm.removeItem(at: tempRoot) }
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard ProcessRunner.run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extractDir.path], timeout: 30).exitCode == 0 else { throw Self.makeError("解压更新包失败") }
            let items = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]).filter { $0.lastPathComponent != "__MACOSX" && $0.lastPathComponent != ".DS_Store" }
            let apps = items.filter { $0.pathExtension.lowercased() == "app" }
            guard items.count == 1, apps.count == 1, let newApp = apps.first(where: { $0.lastPathComponent == Self.expectedAppName }) ?? apps.first else { throw Self.makeError("更新包内未找到有效的躺刷应用") }
            let vals = try newApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals.isDirectory == true, vals.isSymbolicLink != true else { throw Self.makeError("更新包应用结构异常") }
            guard let bundle = Bundle(url: newApp), bundle.bundleIdentifier == Self.expectedBundleID else { throw Self.makeError("更新包 Bundle ID 校验失败") }
            guard let newVer = bundle.infoDictionary?["CFBundleShortVersionString"] as? String, Self.matchesRelease(newVer, target: info.version, current: currentVersion) else { throw Self.makeError("更新包版本校验失败") }
            if let sigErr = Self.validateUpdateSignature(of: newApp, running: RunningSignature.ofRunningApp()) { throw sigErr }
            if case .failure(let writeErr) = Self.verifyWritableAppBundle(bundleURL: targetAppURL) { throw writeErr }
            guard let exec = Bundle.main.executableURL else { throw Self.makeError("找不到更新程序") }
            try fm.moveItem(at: newApp, to: stagedAppURL)
            let helper = ProcessRunner.makeNullProcess(exec.path, ["--install-staged-update", String(getpid()), stagingID.uuidString])
            helper.currentDirectoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true); try helper.run()
        } catch { try? fm.removeItem(at: stagedAppURL); setState(.installFailed(info, error.localizedDescription)); return }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private func setState(_ next: UpdateState) { let apply = { self.state = next; self.onStateDidChange?(next) }; if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) } }
    static func makeError(_ message: String, code: Int = 1) -> NSError { NSError(domain: "UpdateManager", code: code, userInfo: [NSLocalizedDescriptionKey: message]) }
    private static func stagingURL(for target: URL, id: UUID) -> URL { target.deletingLastPathComponent().appendingPathComponent(".CouchSwipe-update-staging.\(id.uuidString).app", isDirectory: true) }

    static func installStagedUpdate(oldPID: pid_t, stagingID: UUID) -> Bool {
        let target = Bundle.main.bundleURL.standardizedFileURL, staged = stagingURL(for: target, id: stagingID)
        guard oldPID > 1, Bundle.main.bundleIdentifier == expectedBundleID, target.pathExtension.lowercased() == "app" else { return false }
        let deadline = DispatchTime.now() + 10
        while kill(oldPID, 0) == 0 || errno != ESRCH {
            guard DispatchTime.now() < deadline else { try? FileManager.default.removeItem(at: staged); return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return swapAndRelaunch(target: target, staged: staged, launch: launchAndCheck)
    }

    static func swapAndRelaunch(target: URL, staged: URL, launch: (URL) -> Bool) -> Bool {
        let fm = FileManager.default, swap = { renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0 }
        guard swap() else { try? fm.removeItem(at: staged); _ = launch(target); return false }
        if launch(target) { try? fm.removeItem(at: staged); return true }
        guard swap() else { return false }; try? fm.removeItem(at: staged); _ = launch(target); return false
    }

    static let relaunchAppearTimeout: TimeInterval = 12.0, relaunchStabilityWindow: TimeInterval = 1.5

    private static func launchAndCheck(_ target: URL) -> Bool {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        let startedAt = Date().addingTimeInterval(-1.0), expectedPath = target.resolvingSymlinksInPath().path
        guard ProcessRunner.run("/usr/bin/env", ["-u", "ELECTRON_RUN_AS_NODE", "/usr/bin/open", "-g", target.path], timeout: 20).exitCode == 0 else {
            return false
        }
        func matchingCandidate() -> NSRunningApplication? {
            NSRunningApplication.runningApplications(withBundleIdentifier: expectedBundleID).first { app in
                app.processIdentifier > 0 && app.processIdentifier != getpid() && !app.isTerminated &&
                    (app.launchDate ?? .distantPast) >= startedAt &&
                    app.bundleURL?.resolvingSymlinksInPath().path == expectedPath &&
                    kill(app.processIdentifier, 0) == 0
            }
        }
        // First launch of a freshly extracted bundle can pause several seconds inside XProtect / syspolicyd before registering.
        let appearDeadline = DispatchTime.now() + relaunchAppearTimeout
        var launched: NSRunningApplication?
        while DispatchTime.now() < appearDeadline {
            if let app = matchingCandidate() { launched = app; break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        guard let app = launched ?? matchingCandidate() else { return false }
        let pid = app.processIdentifier, stableDeadline = DispatchTime.now() + relaunchStabilityWindow
        while DispatchTime.now() < stableDeadline {
            Thread.sleep(forTimeInterval: 0.15)
            if app.isTerminated || kill(pid, 0) != 0 { return false }
        }
        return !app.isTerminated && kill(pid, 0) == 0
    }
}

private final class SessionDelegate: NSObject, URLSessionDownloadDelegate {
    private let allowAPIHost: Bool, destinationURL: URL?, onProgress: ((Double) -> Void)?, onComplete: ((Error?) -> Void)?
    private var fileError: Error?, finished = false
    init(allowAPIHost: Bool, destinationURL: URL? = nil, onProgress: ((Double) -> Void)? = nil, onComplete: ((Error?) -> Void)? = nil) {
        self.allowAPIHost = allowAPIHost; self.destinationURL = destinationURL; self.onProgress = onProgress; self.onComplete = onComplete
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest req: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler((req.url.map { UpdateManager.isTrustedGitHubAssetURL($0, allowAPIHost: allowAPIHost) } ?? false) ? req : nil)
    }
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        if t > 0 { onProgress?(min(1.0, max(0.0, Double(w) / Double(t)))) }
    }
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let dst = destinationURL else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 { fileError = UpdateManager.makeError("下载更新失败（HTTP \(http.statusCode)）", code: http.statusCode); return }
        do { try? FileManager.default.removeItem(at: dst); try FileManager.default.moveItem(at: location, to: dst) } catch { fileError = UpdateManager.makeError("保存更新包失败", code: 2) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        s.finishTasksAndInvalidate(); guard let onComplete, !finished else { return }; finished = true
        if let fileError { onComplete(fileError); return }
        guard let error else { onComplete(nil); return }
        onComplete(UpdateManager.makeError((error as NSError).code == NSURLErrorCancelled ? "更新下载已取消或重定向被拒绝" : "下载更新失败，请检查网络", code: 3))
    }
}
