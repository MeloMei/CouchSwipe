import AppKit
import Foundation
import Security

struct ReleaseUpdateInfo: Equatable { let version: String; let downloadURL: URL; let htmlURL: URL }

enum ReleaseCheckResult: Equatable {
    case upToDate, available(ReleaseUpdateInfo), invalidRelease(String)
}

enum UpdateState: Equatable {
    case idle, checking(manual: Bool), upToDate
    case available(ReleaseUpdateInfo), downloading(Double), installing
    case checkFailed(String), installFailed(ReleaseUpdateInfo, String)

    var candidate: ReleaseUpdateInfo? {
        switch self {
        case .available(let info), .installFailed(let info, _): return info
        default: return nil
        }
    }
}

/// How the running app is signed, which decides what an update package must prove.
enum RunningSignature: Equatable {
    case adhoc
    case signed(designatedRequirement: String)
    case unreadable

    static func classify(signatureFlags: UInt32?, designatedRequirement: String?) -> RunningSignature {
        guard let signatureFlags else { return .unreadable }
        if signatureFlags & SecCodeSignatureFlags.adhoc.rawValue != 0 { return .adhoc }
        guard let designatedRequirement, !designatedRequirement.isEmpty else { return .unreadable }
        return .signed(designatedRequirement: designatedRequirement)
    }

    static func ofRunningApp() -> RunningSignature {
        var running: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return .unreadable }
        var requirement: SecRequirement?
        var requirementText: CFString?
        if SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement {
            SecRequirementCopyString(requirement, [], &requirementText)
        }
        return classify(signatureFlags: flags, designatedRequirement: requirementText as String?)
    }
}

final class UpdateManager: ObservableObject {
    static let expectedBundleID = "com.melomei.couchswipe"
    static let expectedAssetName = "CouchSwipe-macOS-arm64.zip"
    static let expectedAppName = "躺刷.app"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/MeloMei/CouchSwipe/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/MeloMei/CouchSwipe/releases")!
    static let autoCheckCooldown: TimeInterval = 6 * 3600

    @Published private(set) var state: UpdateState = .idle
    var onStateDidChange: ((UpdateState) -> Void)?

    typealias ReleaseResponse = (Data?, URLResponse?, Error?) -> Void
    typealias ReleaseRequest = (String, @escaping ReleaseResponse) -> Void

    private let isDryRunSmokeTest: Bool
    private let currentVersion: String
    private let requestRelease: ReleaseRequest
    private var ignoredVersion: String?
    private var lastAutoCheckAt: Date?
    private var upToDateResetWorkItem: DispatchWorkItem?
    private var lastReportedDownloadProgress = -1.0

    init(isDryRunSmokeTest: Bool = false,
         currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         requestRelease: @escaping ReleaseRequest = UpdateManager.requestGitHubRelease) {
        self.isDryRunSmokeTest = isDryRunSmokeTest
        self.currentVersion = currentVersion
        self.requestRelease = requestRelease
    }

    var releasePageURL: URL { state.candidate?.htmlURL ?? Self.releasesPageURL }

    // MARK: - Pure Parsing & Validation Helpers

    static func parseSemVer(_ raw: String) -> (Int, Int, Int)? {
        func component(_ part: Substring) -> Int? {
            guard let value = Int(part), value >= 0, String(value) == part else { return nil }
            return value
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = component(parts[0]),
              let minor = component(parts[1]), let patch = component(parts[2]) else { return nil }
        return (major, minor, patch)
    }

    static func isVersionNewer(_ remote: String, than current: String) -> Bool {
        guard let r = parseSemVer(remote), let c = parseSemVer(current) else { return false }
        return r > c
    }

    static func matchesRelease(_ bundleVersion: String, target: String, current: String) -> Bool {
        bundleVersion == target && isVersionNewer(bundleVersion, than: current)
    }

    static func isTrustedGitHubAssetURL(_ url: URL, allowAPIHost: Bool = false) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme?.lowercased() == "https", comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(), !host.isEmpty else { return false }
        if host == "github.com" || (allowAPIHost && host == "api.github.com") { return true }
        let suffix = ".githubusercontent.com"
        return host.hasSuffix(suffix) && host.count > suffix.count
    }

    static func parseGitHubRelease(data: Data, currentVersion: String) -> ReleaseCheckResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return .invalidRelease("更新响应格式异常") }
        if json["draft"] as? Bool == true || json["prerelease"] as? Bool == true { return .upToDate }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let remote = parseSemVer(version) else { return .invalidRelease("发布版本号格式异常") }
        guard let current = parseSemVer(currentVersion) else { return .invalidRelease("当前应用版本号格式异常") }
        guard remote > current else { return .upToDate }
        guard let assets = json["assets"] as? [[String: Any]],
              let asset = assets.first(where: { ($0["name"] as? String) == expectedAssetName }) else {
            return .invalidRelease("v\(version) 缺少 macOS 更新包")
        }
        guard let urlStr = asset["browser_download_url"] as? String,
              let downloadURL = URL(string: urlStr), isTrustedGitHubAssetURL(downloadURL) else {
            return .invalidRelease("v\(version) 的 macOS 更新包地址无效")
        }
        let htmlURL = (json["html_url"] as? String).flatMap(URL.init(string:)).flatMap {
            isTrustedGitHubAssetURL($0) ? $0 : nil
        } ?? releasesPageURL
        return .available(ReleaseUpdateInfo(version: version, downloadURL: downloadURL, htmlURL: htmlURL))
    }

    typealias SignatureCheck = (_ app: URL, _ requirement: String?) -> Bool

    /// Signature gate for a downloaded app. A build signed with a fixed identity only accepts packages
    /// that satisfy its own designated requirement (same bundle ID, same certificate). An ad-hoc build's
    /// requirement is a cdhash that no later version can satisfy, so it gets the integrity check only;
    /// refusing there would permanently lock source builders out of updates.
    static func validateUpdateSignature(of app: URL, running: RunningSignature,
                                        check: SignatureCheck = checkStaticCodeSignature) -> NSError? {
        switch running {
        case .unreadable: return makeError("无法读取当前应用的签名，请打开发布页手动更新")
        case .adhoc: return check(app, nil) ? nil : makeError("更新包代码签名校验失败")
        case .signed(let requirement):
            return check(app, requirement) ? nil : makeError("更新包签名校验未通过：签名者与当前应用不一致，或更新包已损坏")
        }
    }

    static func checkStaticCodeSignature(of app: URL, requirementText: String?) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        if let requirementText {
            guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
                  requirement != nil else { return false }
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func verifyWritableAppBundle(bundleURL: URL = Bundle.main.bundleURL) -> Result<URL, NSError> {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else {
            return .failure(makeError("当前未在 .app 应用包内运行，请打开发布页手动更新"))
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: standardized.path),
              fm.isWritableFile(atPath: standardized.deletingLastPathComponent().path) else {
            return .failure(makeError("当前应用目录不可写，请打开发布页手动更新"))
        }
        return .success(standardized)
    }

    // MARK: - Update Check & State Actions

    func checkForUpdates(manual: Bool) {
        guard !isDryRunSmokeTest else { return }
        switch state {
        case .checking:
            if manual {
                ignoredVersion = nil
                setState(.checking(manual: true))
            }
            return
        case .downloading, .installing: return
        default: break
        }
        if !manual, let last = lastAutoCheckAt, Date().timeIntervalSince(last) < Self.autoCheckCooldown { return }
        lastAutoCheckAt = Date()
        if manual { ignoredVersion = nil }
        upToDateResetWorkItem?.cancel(); upToDateResetWorkItem = nil
        setState(.checking(manual: manual))
        requestRelease(currentVersion) { [weak self] data, response, error in
            self?.handleCheckResponse(data: data, response: response, error: error)
        }
    }

    func ignoreCurrentUpdate() {
        guard case .available(let info) = state else { return }
        ignoredVersion = info.version
        setState(.idle)
    }

    func dismissFailure() {
        switch state {
        case .checkFailed, .installFailed: setState(.idle)
        default: break
        }
    }

    func retry() {
        switch state {
        case .checkFailed: checkForUpdates(manual: true)
        case .installFailed: installUpdate()
        default: break
        }
    }

    func installUpdate() {
        guard !isDryRunSmokeTest, let info = state.candidate else { return }
        guard Self.isTrustedGitHubAssetURL(info.downloadURL) else {
            setState(.checkFailed("更新地址无效，请打开发布页手动下载")); return
        }
        let targetAppURL: URL
        switch Self.verifyWritableAppBundle() {
        case .success(let appURL): targetAppURL = appURL
        case .failure(let error): setState(.installFailed(info, error.localizedDescription)); return
        }
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("CouchSwipeUpdate-\(UUID().uuidString)", isDirectory: true)
        do { try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { setState(.installFailed(info, "无法创建更新临时目录")); return }

        let zipURL = tempRoot.appendingPathComponent(Self.expectedAssetName, isDirectory: false)
        lastReportedDownloadProgress = -1.0
        setState(.downloading(0))
        let delegate = SessionDelegate(
            allowAPIHost: false, destinationURL: zipURL,
            onProgress: { [weak self] progress in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if progress <= 0 || progress >= 1 || progress - self.lastReportedDownloadProgress >= 0.01 {
                        self.lastReportedDownloadProgress = progress
                        self.setState(.downloading(progress))
                    }
                }
            },
            onDownloadComplete: { [weak self] error in
                if let error {
                    try? fm.removeItem(at: tempRoot)
                    DispatchQueue.main.async { self?.setState(.installFailed(info, error.localizedDescription)) }
                    return
                }
                DispatchQueue.main.async { self?.setState(.installing) }
                DispatchQueue.global(qos: .userInitiated).async {
                    self?.extractVerifyAndLaunch(info: info, targetAppURL: targetAppURL, zipURL: zipURL, tempRoot: tempRoot)
                }
            }
        )
        let (request, session) = Self.makeSession(url: info.downloadURL, currentVersion: currentVersion,
                                                  timeout: 30, resourceTimeout: 300, delegate: delegate)
        session.downloadTask(with: request).resume()
    }

    // MARK: - Private Helpers

    private static func requestGitHubRelease(currentVersion: String, completion: @escaping ReleaseResponse) {
        let (request, session) = makeSession(url: latestReleaseAPIURL, currentVersion: currentVersion,
                                             timeout: 10, resourceTimeout: 10, accept: "application/vnd.github+json",
                                             delegate: SessionDelegate(allowAPIHost: true))
        session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async { completion(data, response, error) }
        }.resume()
    }

    private static func makeSession(url: URL, currentVersion: String, timeout: TimeInterval, resourceTimeout: TimeInterval,
                                    accept: String? = nil, delegate: SessionDelegate) -> (URLRequest, URLSession) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        request.setValue("CouchSwipe/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = resourceTimeout
        return (request, URLSession(configuration: config, delegate: delegate, delegateQueue: nil))
    }

    private func handleCheckResponse(data: Data?, response: URLResponse?, error: Error?) {
        guard case .checking(let manual) = state else { return }
        if error != nil { setState(manual ? .checkFailed("无法连接 GitHub，请检查网络") : .idle); return }
        guard let http = response as? HTTPURLResponse else { setState(manual ? .checkFailed("检查更新响应异常") : .idle); return }
        guard http.statusCode == 200 else {
            guard manual else { setState(.idle); return }
            let msg = (http.statusCode == 403 || http.statusCode == 429) ? "GitHub 请求受限，请稍后再试" : "检查更新失败（HTTP \(http.statusCode)）"
            setState(.checkFailed(msg)); return
        }
        switch Self.parseGitHubRelease(data: data ?? Data(), currentVersion: currentVersion) {
        case .available(let info):
            setState((!manual && ignoredVersion == info.version) ? .idle : .available(info))
        case .invalidRelease(let reason):
            setState(.checkFailed(reason))
        case .upToDate:
            guard manual else { setState(.idle); return }
            setState(.upToDate)
            let item = DispatchWorkItem { [weak self] in if self?.state == .upToDate { self?.setState(.idle) } }
            upToDateResetWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
        }
    }

    private func extractVerifyAndLaunch(info: ReleaseUpdateInfo, targetAppURL: URL, zipURL: URL, tempRoot: URL) {
        let fm = FileManager.default
        let stagingID = UUID()
        let stagedAppURL = Self.stagingURL(for: targetAppURL, id: stagingID)
        let extractDir = tempRoot.appendingPathComponent("extract", isDirectory: true)
        do {
            defer { try? fm.removeItem(at: tempRoot) }
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard Self.runTool("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path], timeoutSec: 30) == 0 else {
                throw Self.makeError("解压更新包失败")
            }
            let items = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
                .filter { $0.lastPathComponent != "__MACOSX" && $0.lastPathComponent != ".DS_Store" }
            let apps = items.filter { $0.pathExtension.lowercased() == "app" }
            guard items.count == 1, apps.count == 1,
                  let newAppURL = apps.first(where: { $0.lastPathComponent == Self.expectedAppName }) ?? apps.first else {
                throw Self.makeError("更新包内未找到有效的躺刷应用")
            }
            let values = try newAppURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw Self.makeError("更新包应用结构异常") }
            guard let newBundle = Bundle(url: newAppURL), newBundle.bundleIdentifier == Self.expectedBundleID else {
                throw Self.makeError("更新包 Bundle ID 校验失败")
            }
            guard let newVer = newBundle.infoDictionary?["CFBundleShortVersionString"] as? String,
                  Self.matchesRelease(newVer, target: info.version, current: currentVersion) else {
                throw Self.makeError("更新包版本校验失败")
            }
            if let signatureError = Self.validateUpdateSignature(of: newAppURL, running: RunningSignature.ofRunningApp()) {
                throw signatureError
            }
            if case .failure(let writeErr) = Self.verifyWritableAppBundle(bundleURL: targetAppURL) { throw writeErr }

            guard let executable = Bundle.main.executableURL else { throw Self.makeError("找不到更新程序") }
            try fm.moveItem(at: newAppURL, to: stagedAppURL)
            let helper = Self.makeNullProcess(executable.path, arguments: [
                "--install-staged-update", String(getpid()), stagingID.uuidString
            ])
            helper.currentDirectoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true)
            try helper.run()
        } catch {
            try? fm.removeItem(at: stagedAppURL)
            DispatchQueue.main.async { self.setState(.installFailed(info, error.localizedDescription)) }
            return
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private func setState(_ next: UpdateState) {
        let apply = { self.state = next; self.onStateDidChange?(next) }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private static func makeNullProcess(_ path: String, arguments: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path); proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice; proc.standardOutput = FileHandle.nullDevice; proc.standardError = FileHandle.nullDevice
        return proc
    }

    private static func runTool(_ path: String, arguments: [String], timeoutSec: TimeInterval) -> Int32 {
        let proc = makeNullProcess(path, arguments: arguments)
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch { return -1 }
        if done.wait(timeout: .now() + timeoutSec) == .timedOut { proc.terminate(); return -1 }
        return proc.terminationStatus
    }

    static func makeError(_ message: String, code: Int = 1) -> NSError {
        NSError(domain: "UpdateManager", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - Detached update helper

    private static func stagingURL(for target: URL, id: UUID) -> URL {
        target.deletingLastPathComponent()
            .appendingPathComponent(".CouchSwipe-update-staging.\(id.uuidString).app", isDirectory: true)
    }

    static func installStagedUpdate(oldPID: pid_t, stagingID: UUID) -> Bool {
        let target = Bundle.main.bundleURL.standardizedFileURL
        let staged = stagingURL(for: target, id: stagingID)
        let fm = FileManager.default
        guard oldPID > 1, Bundle.main.bundleIdentifier == expectedBundleID,
              target.pathExtension.lowercased() == "app" else { return false }

        let deadline = DispatchTime.now() + 10
        while kill(oldPID, 0) == 0 || errno != ESRCH {
            guard DispatchTime.now() < deadline else {
                try? fm.removeItem(at: staged)
                return false
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        return swapAndRelaunch(target: target, staged: staged, launch: launchAndCheck)
    }

    static func swapAndRelaunch(target: URL, staged: URL, launch: (URL) -> Bool) -> Bool {
        let fm = FileManager.default
        func swap() -> Bool {
            renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0
        }

        guard swap() else {
            try? fm.removeItem(at: staged)
            _ = launch(target)
            return false
        }

        // The staging path holds the only backup until launch succeeds or a second swap restores it.
        if launch(target) {
            try? fm.removeItem(at: staged)
            return true
        }
        guard swap() else { return false }
        try? fm.removeItem(at: staged)
        _ = launch(target)
        return false
    }

    private static func launchAndCheck(_ target: URL) -> Bool {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        let startedAt = Date()
        guard runTool("/usr/bin/env", arguments: ["-u", "ELECTRON_RUN_AS_NODE", "/usr/bin/open", "-g", target.path],
                      timeoutSec: 10) == 0 else { return false }
        Thread.sleep(forTimeInterval: 2)
        return NSRunningApplication.runningApplications(withBundleIdentifier: expectedBundleID).contains { app in
            app.processIdentifier > 0 && app.processIdentifier != getpid() && !app.isTerminated &&
            (app.launchDate ?? .distantPast) >= startedAt &&
            app.bundleURL?.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path &&
            kill(app.processIdentifier, 0) == 0
        }
    }
}

private final class SessionDelegate: NSObject, URLSessionDownloadDelegate {
    private let allowAPIHost: Bool; private let destinationURL: URL?
    private let onProgress: ((Double) -> Void)?; private let onDownloadComplete: ((Error?) -> Void)?
    private var fileError: Error?; private var finished = false

    init(allowAPIHost: Bool, destinationURL: URL? = nil, onProgress: ((Double) -> Void)? = nil, onDownloadComplete: ((Error?) -> Void)? = nil) {
        self.allowAPIHost = allowAPIHost; self.destinationURL = destinationURL; self.onProgress = onProgress; self.onDownloadComplete = onDownloadComplete
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, UpdateManager.isTrustedGitHubAssetURL(url, allowAPIHost: allowAPIHost) else { completionHandler(nil); return }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { onProgress?(min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let destinationURL else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            fileError = UpdateManager.makeError("下载更新失败（HTTP \(http.statusCode)）", code: http.statusCode); return
        }
        do { try? FileManager.default.removeItem(at: destinationURL); try FileManager.default.moveItem(at: location, to: destinationURL) }
        catch { fileError = UpdateManager.makeError("保存更新包失败", code: 2) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard let onDownloadComplete, !finished else { return }
        finished = true
        if let fileError { onDownloadComplete(fileError); return }
        if let error {
            let msg = (error as NSError).code == NSURLErrorCancelled ? "更新下载已取消或重定向被拒绝" : "下载更新失败，请检查网络"
            onDownloadComplete(UpdateManager.makeError(msg, code: 3)); return
        }
        onDownloadComplete(nil)
    }
}
