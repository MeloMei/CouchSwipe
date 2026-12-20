import Foundation
import Network
import SwiftUI
import UIKit

enum ThemePreference: String, CaseIterable, Sendable {
    case system, dark, light
    var colorScheme: ColorScheme? { self == .system ? nil : (self == .dark ? .dark : .light) }
}

enum CommentFontSize: String, CaseIterable, Sendable {
    case small, medium, large
    var points: CGFloat { self == .small ? 16 : self == .medium ? 19 : 22 }
}

enum ConnectionLinkState: Equatable, Sendable { case connecting, connected, offline, unauthorized }
struct Endpoint: Equatable, Sendable { let host: String, port: Int }

struct ToastNotice: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case normal, warning }
    let id = UUID(), message: String, kind: Kind
}

enum RemoteError: LocalizedError, Equatable, Sendable {
    case notPaired, invalidPayload, noEndpoint, unauthorized, invalidStatus
    case invalidResponse, timeout, offline, superseded, rejected(String)
    var errorDescription: String? {
        switch self {
        case .notPaired: "请先与 Mac 配对"
        case .invalidPayload: "请扫描「躺刷」配对二维码，或输入配对链接或 32 位十六进制配对码"
        case .noEndpoint: "没有发现 Mac，请确认在同一局域网，或使用 Mac 上带 IP 的配对链接"
        case .unauthorized: "配对码无效，请重新扫描 Mac 上的二维码"
        case .invalidStatus: "这个地址没有返回有效的「躺刷」状态"
        case .invalidResponse: "Mac 返回的数据不完整，请重试"
        case .timeout: "等待 Mac 响应超时，尚未确认操作结果"
        case .offline: "连不上 Mac，请检查局域网权限和 Mac 上的「躺刷」服务"
        case .superseded: "本次配对已取消"
        case .rejected(let reason): reason
        }
    }
}

struct RemoteConnection: Equatable, Sendable {
    let scheme, host, token: String, port: Int
    init?(scheme: String, host: String, port: Int, token: String) {
        guard ["http", "https"].contains(scheme), PairingPayload.isDirectHost(host),
              (1...65535).contains(port), PairingPayload.isValidToken(token) else { return nil }
        (self.scheme, self.host, self.port, self.token) = (scheme, host, port, token)
    }
}

protocol DefaultValue: Decodable, Equatable { static var defaultValue: Self { get } }
extension Bool: DefaultValue { static let defaultValue = false }
extension Int: DefaultValue { static let defaultValue = 0 }
extension String: DefaultValue { static let defaultValue = "" }
extension Array: DefaultValue where Element: Decodable & Equatable { static var defaultValue: Self { [] } }

@propertyWrapper
struct Fallback<T: DefaultValue>: Decodable, Equatable {
    var wrappedValue: T = .defaultValue
    init(wrappedValue: T = .defaultValue) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(T?.self) ?? .defaultValue }
}
extension Fallback: Sendable where T: Sendable {}
extension KeyedDecodingContainer {
    func decode<T: DefaultValue>(_ type: Fallback<T>.Type, forKey key: Key) throws -> Fallback<T> { try decodeIfPresent(type, forKey: key) ?? Fallback() }
}

struct ActionReceipt: Decodable, Sendable {
    let ok: Bool, status: RemoteStatus?, pending: Bool?, error: String?
    let comments: DouyinCommentsSnapshot?, series: DouyinSeriesSnapshot?
}

enum DouyinCommentSegment: Decodable, Equatable, Sendable {
    case text(String), emoji(alt: String, url: String)
    var plainText: String { switch self { case .text(let s), .emoji(let s, _): s } }
    private enum CodingKeys: String, CodingKey { case type, alt, url, text }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = (try c.decodeIfPresent(String.self, forKey: .type)) == "emoji"
            ? .emoji(alt: try c.decodeIfPresent(String.self, forKey: .alt) ?? "", url: try c.decodeIfPresent(String.self, forKey: .url) ?? "")
            : .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "")
    }
}

struct RemoteStatus: Decodable, Equatable, Sendable {
    var ok, accessibility, douyinRunning, douyinFrontmost, douyinOpening, volumeAdjustable, muted, hasSeries: Bool?
    var appVersion, douyinFeedState, douyinFeedError, host, seriesTitle: String?
    var port, volume, sleepTimerRemainingSec, sleepTimerTotalSec: Int?
    var isValid: Bool { ok == true && (1...65535).contains(port ?? 0) && !(host ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

struct DouyinCommentImage: Decodable, Equatable, Sendable {
    var url, alt: String?, width, height: Int?
}

struct DouyinCommentItem: Decodable, Equatable, Identifiable, Sendable {
    @Fallback var id: String
    var author, avatarUrl, text, meta, likes, expandLabel: String?
    var segments: [DouyinCommentSegment]?, images: [DouyinCommentImage]?, tags: [String]?, replies: [DouyinCommentItem]?
    var bodyText: String { text ?? (segments ?? []).map(\.plainText).joined() }
    static func merge(_ previous: Self, _ incoming: Self) -> Self {
        var next = incoming
        let merged = (previous.replies ?? []).mergingByID(incoming.replies ?? [], combine: merge)
        next.replies = merged.isEmpty ? nil : merged
        return next
    }
}

struct DouyinCommentsSnapshot: Decodable, Equatable, Sendable {
    var ok: Bool?, totalText: String?, error: String?
    @Fallback var open: Bool
    @Fallback var comments: [DouyinCommentItem]
}

struct DouyinSeriesEpisode: Decodable, Equatable, Identifiable, Sendable {
    @Fallback var id: String
    @Fallback var index: Int
    @Fallback var playing: Bool
    var title, duration, coverUrl: String?
}

struct DouyinSeriesSnapshot: Decodable, Equatable, Sendable {
    var ok: Bool?, title: String?, totalText: String?, currentIndex: Int?, error: String?
    @Fallback var open: Bool
    @Fallback var episodes: [DouyinSeriesEpisode]
}

extension Array where Element: Identifiable, Element.ID == String {
    func mergingByID(_ page: Self, combine: (Element, Element) -> Element = { _, new in new }) -> Self {
        var result: Self = [], indices: [String: Int] = [:]
        for item in self + page where !item.id.isEmpty {
            if let idx = indices[item.id] {
                result[idx] = combine(result[idx], item)
            } else {
                indices[item.id] = result.count
                result.append(item)
            }
        }
        return result
    }
}

struct PairingPayload: Equatable, Sendable {
    static let defaultPort = 17890
    let scheme, host, token: String, port: Int
    var isLocal: Bool { host.hasSuffix(".local") }
    static func isValidToken(_ token: String) -> Bool { token.wholeMatch(of: #/[0-9a-fA-F]{32}/#) != nil }
    static func isLANIPv4(_ host: String) -> Bool { checkIPv4(host, loopback: false) }

    private static func checkIPv4(_ host: String, loopback: Bool) -> Bool {
        guard let b = IPv4Address(host)?.rawValue, b.map(String.init).joined(separator: ".") == host else { return false }
        return switch (b[0], b[1]) {
        case (10, _), (172, 16...31), (192, 168), (100, 64...127): true
        case (127, _): loopback
        default: false
        }
    }

    static func isDirectHost(_ host: String) -> Bool {
        if host == "localhost" || checkIPv4(host, loopback: true) { return true }
        guard host.wholeMatch(of: #/[0-9a-f:.]+/#) != nil, let b = IPv6Address(host)?.rawValue else { return false }
        return (b[0] & 0xfe == 0xfc) || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || (b.prefix(15).allSatisfy { $0 == 0 } && b[15] == 1)
    }

    static func parse(_ raw: String) -> PairingPayload? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidToken(value) { return Self(scheme: "http", host: "", token: value, port: 0) }
        guard let url = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), ["", "/", "/pair"].contains(url.percentEncodedPath),
              let sep = value.range(of: "://") else { return nil }
        var params: [String: String] = [:]
        for part in [url.percentEncodedQuery, url.percentEncodedFragment].compactMap({ $0 }).flatMap({ $0.split(separator: "&") }) {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv[0].removingPercentEncoding else { return nil }
            let key = rawKey == "token" ? "t" : rawKey
            guard ["t", "host", "port"].contains(key) else { continue }
            guard params[key] == nil, kv.count == 2, let decoded = kv[1].removingPercentEncoding else { return nil }
            params[key] = decoded
        }
        guard let token = params["t"], isValidToken(token) else { return nil }
        let authority = value[sep.upperBound...].prefix { !"/?#".contains($0) }
        var host: String
        let rawPort: String
        if scheme == "couchswipe" {
            guard authority.lowercased() == "pair", let name = params["host"], name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            (host, rawPort) = (name.lowercased(), params["port"] ?? String(defaultPort))
        } else if scheme == "http" || scheme == "https" {
            guard let m = authority.wholeMatch(of: #/(\[[a-fA-F0-9:.]+\]|[a-zA-Z0-9.-]+)(?::([0-9]+))?/#) else { return nil }
            (host, rawPort) = (m.1.lowercased(), m.2.map(String.init) ?? (scheme == "https" ? "443" : "80"))
        } else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]"), host.contains(":") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".local.") { host.removeLast() }
        let local = host.count <= 253 && host.wholeMatch(of: #/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+local/#) != nil
        guard local || isDirectHost(host), rawPort.wholeMatch(of: #/[0-9]+/#) != nil,
              let port = Int(rawPort), (1...65535).contains(port) else { return nil }
        return Self(scheme: scheme == "https" ? "https" : "http", host: host, token: token, port: port)
    }
}

@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light), rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy), note = UINotificationFeedbackGenerator()
    static func tick() { light.impactOccurred() }
    static func ticking(_ action: @escaping () -> Void) -> () -> Void {
        {
            tick()
            action()
        }
    }
    static func confirm() { note.notificationOccurred(.success) }
    static func boundary() { heavy.impactOccurred() }
    static func warn() { note.notificationOccurred(.warning) }
    static func detent() {
        rigid.impactOccurred(intensity: 0.65)
        rigid.prepare()
    }
}
