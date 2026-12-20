import Foundation
import Security
import os

struct AppConfig: Codable, Equatable {
    var port = defaultPort
    var token: String
    var quitDouyinOnSleep = true
    var customSleepMinutes: Int? = nil
    var glassOpacity = defaultGlassOpacity

    static let defaultPort = 17890, defaultGlassOpacity = 50
    static let sleepMinutesRange = 1...180, presetSleepMinutes = [15, 30, 60], glassOpacityRange = 15...95
    static func clampGlassOpacity(_ value: Int) -> Int { min(max(value, glassOpacityRange.lowerBound), glassOpacityRange.upperBound) }
}

extension AppConfig {
    /// Decodes pre-1.3 config.json files without resetting the pairing token.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decode(Int.self, forKey: .port)
        token = try c.decode(String.self, forKey: .token)
        quitDouyinOnSleep = try c.decode(Bool.self, forKey: .quitDouyinOnSleep)
        customSleepMinutes = try c.decodeIfPresent(Int.self, forKey: .customSleepMinutes)
        glassOpacity = try c.decodeIfPresent(Int.self, forKey: .glassOpacity) ?? Self.defaultGlassOpacity
    }
}

final class ConfigStore: ObservableObject {
    @Published private(set) var config: AppConfig
    private let lock: OSAllocatedUnfairLock<AppConfig>, writeLock = NSLock(), configURL: URL?

    private init(configURL: URL?, initial: AppConfig) {
        self.configURL = configURL; self.lock = OSAllocatedUnfairLock(initialState: initial); self.config = initial
    }
    convenience init(configURL: URL) { self.init(configURL: configURL, initial: Self.loadOrCreate(at: configURL, readingFrom: configURL)) }
    convenience init(ephemeralForSmokeTest: Bool = false) {
        if ephemeralForSmokeTest { self.init(configURL: nil, initial: AppConfig(port: 0, token: Self.generateHexToken())); return }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let cfgURL = base.appendingPathComponent("CouchSwipe/config.json", isDirectory: false)
        let legacyURL = base.appendingPathComponent("DouyinRemote/config.json", isDirectory: false)
        self.init(configURL: cfgURL, initial: Self.loadOrCreate(at: cfgURL, readingFrom: Self.migrateLegacy(from: legacyURL, to: cfgURL)))
    }

    var port: Int { lock.withLock(\.port) }
    var token: String { lock.withLock(\.token) }
    var quitDouyinOnSleep: Bool { lock.withLock(\.quitDouyinOnSleep) }
    var customSleepMinutes: Int? { lock.withLock(\.customSleepMinutes) }
    var glassOpacity: Int { lock.withLock(\.glassOpacity) }

    func verifyToken(_ candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        let a = Array(candidate.utf8), b = Array(token.utf8)
        return a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    @discardableResult
    func resetToken() -> String { let next = Self.generateHexToken(); update { $0.token = next }; return next }
    func setQuitDouyinOnSleep(_ enabled: Bool) { update { $0.quitDouyinOnSleep = enabled } }
    func setCustomSleepMinutes(_ minutes: Int?) { update { $0.customSleepMinutes = minutes.flatMap { AppConfig.sleepMinutesRange.contains($0) ? $0 : nil } } }
    func setGlassOpacity(_ percent: Int) { update { $0.glassOpacity = AppConfig.clampGlassOpacity(percent) } }

    private func update(_ mutate: (inout AppConfig) -> Void) {
        let updated: AppConfig? = writeLock.withLock {
            let next: AppConfig? = lock.withLock { state in
                var candidate = state; mutate(&candidate)
                guard candidate != state else { return nil }
                state = candidate; return candidate
            }
            if let next, let configURL { Self.write(next, to: configURL) }
            return next
        }
        if let updated { DispatchQueue.main.async { self.config = updated } }
    }

    static func generateHexToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func migrateLegacy(from legacyURL: URL, to cfgURL: URL) -> URL {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: cfgURL.path), fm.fileExists(atPath: legacyURL.path) else { return cfgURL }
        let staging = cfgURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            let copy = staging.appendingPathComponent("config.json", isDirectory: false)
            try Data(contentsOf: legacyURL).write(to: copy)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            try fm.linkItem(at: copy, to: cfgURL)
            return cfgURL
        } catch { return fm.fileExists(atPath: cfgURL.path) ? cfgURL : legacyURL }
    }

    private static func loadOrCreate(at cfgURL: URL, readingFrom sourceURL: URL) -> AppConfig {
        if let data = try? Data(contentsOf: sourceURL), var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            let before = cfg
            if !(1024...65535).contains(cfg.port) { cfg.port = AppConfig.defaultPort }
            let hex = cfg.token.count == 32 && cfg.token.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
            if !hex { cfg.token = generateHexToken() }
            if let m = cfg.customSleepMinutes, !AppConfig.sleepMinutesRange.contains(m) { cfg.customSleepMinutes = nil }
            cfg.glassOpacity = AppConfig.clampGlassOpacity(cfg.glassOpacity)
            if sourceURL == cfgURL {
                if cfg != before { write(cfg, to: cfgURL) } else { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgURL.path) }
            }
            return cfg
        }
        let created = AppConfig(token: generateHexToken())
        if sourceURL == cfgURL { write(created, to: cfgURL) }
        return created
    }

    private static func write(_ config: AppConfig, to cfgURL: URL) {
        let fm = FileManager.default, dir = cfgURL.deletingLastPathComponent()
        do {
            if !fm.fileExists(atPath: dir.path) { try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(config).write(to: cfgURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgURL.path)
        } catch {}
    }
}
