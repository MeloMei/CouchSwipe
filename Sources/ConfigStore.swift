import Foundation
import Security

struct AppConfig: Codable, Equatable {
    var port: Int
    var token: String
    var quitDouyinOnSleep: Bool
    /// Last non-preset sleep duration someone started, offered as the fourth preset on both clients.
    var customSleepMinutes: Int?
    /// How opaque the Mac window's glass base is, in percent.
    var glassOpacity: Int

    static let defaultPort = 17890
    static let sleepMinutesRange = 1...180
    static let presetSleepMinutes = [15, 30, 60]
    static let glassOpacityRange = 15...95
    static let defaultGlassOpacity = 50

    static func clampGlassOpacity(_ value: Int) -> Int {
        min(max(value, glassOpacityRange.lowerBound), glassOpacityRange.upperBound)
    }
}

extension AppConfig {
    /// Fields added after 1.0 decode as optional, so an older config.json keeps its pairing token instead of failing to decode.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        port = try container.decode(Int.self, forKey: .port)
        token = try container.decode(String.self, forKey: .token)
        quitDouyinOnSleep = try container.decode(Bool.self, forKey: .quitDouyinOnSleep)
        customSleepMinutes = try container.decodeIfPresent(Int.self, forKey: .customSleepMinutes)
        glassOpacity = try container.decodeIfPresent(Int.self, forKey: .glassOpacity) ?? AppConfig.defaultGlassOpacity
    }
}

final class ConfigStore: ObservableObject {
    @Published private(set) var config: AppConfig

    private var backingConfig: AppConfig
    private let queue = DispatchQueue(label: "com.melomei.couchswipe.config")
    /// `nil` keeps the store in memory only, for the smoke test and offscreen previews.
    private let configURL: URL?

    private init(configURL: URL?, initial: AppConfig) {
        self.configURL = configURL
        self.backingConfig = initial
        self.config = initial
    }

    /// Reads and writes one specific config file, without migrating the legacy location.
    convenience init(configURL: URL) {
        self.init(configURL: configURL, initial: ConfigStore.loadOrCreateConfig(at: configURL, readingFrom: configURL))
    }

    convenience init(ephemeralForSmokeTest: Bool = false) {
        if ephemeralForSmokeTest {
            self.init(configURL: nil, initial: AppConfig(
                port: 0,
                token: ConfigStore.generateHexToken(),
                quitDouyinOnSleep: true,
                customSleepMinutes: nil,
                glassOpacity: AppConfig.defaultGlassOpacity
            ))
            return
        }

        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dirURL = appSupport.appendingPathComponent("CouchSwipe", isDirectory: true)
        let cfgURL = dirURL.appendingPathComponent("config.json", isDirectory: false)
        let legacyURL = appSupport.appendingPathComponent("DouyinRemote", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)

        let sourceURL = ConfigStore.migrateLegacyConfig(from: legacyURL, to: cfgURL)
        self.init(configURL: cfgURL, initial: ConfigStore.loadOrCreateConfig(at: cfgURL, readingFrom: sourceURL))
    }

    var port: Int {
        queue.sync { backingConfig.port }
    }

    var token: String {
        queue.sync { backingConfig.token }
    }

    var quitDouyinOnSleep: Bool {
        queue.sync { backingConfig.quitDouyinOnSleep }
    }

    var customSleepMinutes: Int? {
        queue.sync { backingConfig.customSleepMinutes }
    }

    var glassOpacity: Int {
        queue.sync { backingConfig.glassOpacity }
    }

    func verifyToken(_ candidate: String?) -> Bool {
        guard let candidate = candidate, !candidate.isEmpty else { return false }
        let expected = token
        return constantTimeEquals(candidate, expected)
    }

    @discardableResult
    func resetToken() -> String {
        let newToken = ConfigStore.generateHexToken()
        update { $0.token = newToken }
        return newToken
    }

    func setQuitDouyinOnSleep(_ enabled: Bool) {
        update { $0.quitDouyinOnSleep = enabled }
    }

    func setCustomSleepMinutes(_ minutes: Int?) {
        let normalized = minutes.flatMap { AppConfig.sleepMinutesRange.contains($0) ? $0 : nil }
        update { $0.customSleepMinutes = normalized }
    }

    func setGlassOpacity(_ percent: Int) {
        let clamped = AppConfig.clampGlassOpacity(percent)
        update { $0.glassOpacity = clamped }
    }

    private func update(_ mutate: (inout AppConfig) -> Void) {
        let updated: AppConfig? = queue.sync {
            var next = backingConfig
            mutate(&next)
            guard next != backingConfig else { return nil }
            backingConfig = next
            persistIfNeeded(next)
            return next
        }
        guard let updated else { return }
        DispatchQueue.main.async {
            self.config = updated
        }
    }

    static func generateHexToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func persistIfNeeded(_ value: AppConfig) {
        guard let cfgURL = configURL else { return }
        ConfigStore.writeConfig(value, to: cfgURL, directory: cfgURL.deletingLastPathComponent())
    }

    private static func migrateLegacyConfig(from legacyURL: URL, to cfgURL: URL) -> URL {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: cfgURL.path), fm.fileExists(atPath: legacyURL.path) else {
            return cfgURL
        }

        let dirURL = cfgURL.deletingLastPathComponent()
        let staging = dirURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            let copy = staging.appendingPathComponent("config.json", isDirectory: false)
            try Data(contentsOf: legacyURL).write(to: copy)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            // Publish the private copy without replacing a config written by another instance.
            try fm.linkItem(at: copy, to: cfgURL)
            return cfgURL
        } catch {
            return fm.fileExists(atPath: cfgURL.path) ? cfgURL : legacyURL
        }
    }

    private static func loadOrCreateConfig(at cfgURL: URL, readingFrom sourceURL: URL) -> AppConfig {
        let dirURL = cfgURL.deletingLastPathComponent()
        if let data = try? Data(contentsOf: sourceURL),
           let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) {
            var normalized = decoded
            var dirty = false
            if !(1024...65535).contains(normalized.port) {
                normalized.port = AppConfig.defaultPort
                dirty = true
            }
            if !isValidHexToken(normalized.token) {
                normalized.token = generateHexToken()
                dirty = true
            }
            if let minutes = normalized.customSleepMinutes, !AppConfig.sleepMinutesRange.contains(minutes) {
                normalized.customSleepMinutes = nil
                dirty = true
            }
            let clampedGlass = AppConfig.clampGlassOpacity(normalized.glassOpacity)
            if clampedGlass != normalized.glassOpacity {
                normalized.glassOpacity = clampedGlass
                dirty = true
            }
            if sourceURL == cfgURL {
                if dirty {
                    writeConfig(normalized, to: cfgURL, directory: dirURL)
                } else {
                    ensureStrictPermissions(at: cfgURL)
                }
            }
            return normalized
        }

        let created = AppConfig(
            port: AppConfig.defaultPort,
            token: generateHexToken(),
            quitDouyinOnSleep: true,
            customSleepMinutes: nil,
            glassOpacity: AppConfig.defaultGlassOpacity
        )
        if sourceURL == cfgURL {
            writeConfig(created, to: cfgURL, directory: dirURL)
        }
        return created
    }

    private static func writeConfig(_ config: AppConfig, to cfgURL: URL, directory dirURL: URL) {
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: dirURL.path) {
                try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: cfgURL, options: .atomic)
            ensureStrictPermissions(at: cfgURL)
        } catch {
            // Keep running with in-memory config if disk write fails.
        }
    }

    private static func ensureStrictPermissions(at cfgURL: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgURL.path)
    }

    private static func isValidHexToken(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }

    private func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
