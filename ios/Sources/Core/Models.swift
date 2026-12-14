import Foundation

enum ThemePreference: String, CaseIterable, Sendable {
    case system, dark, light
}

enum CommentFontSize: String, CaseIterable, Sendable {
    case small, medium, large

    var points: CGFloat {
        switch self {
        case .small: 16
        case .medium: 19
        case .large: 22
        }
    }
}

enum ConnectionLinkState: Equatable, Sendable {
    case connecting, connected, offline, unauthorized
}

struct ToastNotice: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case normal, warning }
    let id = UUID()
    let message: String
    let kind: Kind
}

enum PairError: LocalizedError, Equatable, Sendable {
    case invalidPayload, noEndpoint, unauthorized, invalidStatus, unreachable, superseded

    var errorDescription: String? {
        switch self {
        case .invalidPayload: "请扫描「躺刷」配对二维码，或输入配对链接或 32 位十六进制配对码"
        case .noEndpoint: "没有发现 Mac，请确认在同一局域网，或使用 Mac 上带 IP 的配对链接"
        case .unauthorized: "配对码无效，请重新扫描 Mac 上的二维码"
        case .invalidStatus: "这个地址没有返回有效的「躺刷」状态"
        case .unreachable: "连不上 Mac，请检查局域网权限和 Mac 上的「躺刷」服务"
        case .superseded: "本次配对已取消"
        }
    }
}

private extension KeyedDecodingContainer {
    func read<T: Decodable>(_ key: Key, default fallback: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback
    }
}

enum DouyinCommentSegment: Decodable, Equatable, Sendable {
    case text(String)
    case emoji(alt: String, url: String)

    var plainText: String {
        switch self {
        case .text(let value): value
        case .emoji(let alt, _): alt
        }
    }

    private enum CodingKeys: String, CodingKey { case type, alt, url, text }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if try fields.read(.type, default: "text") == "emoji" {
            self = try .emoji(alt: fields.read(.alt, default: ""), url: fields.read(.url, default: ""))
        } else {
            self = try .text(fields.read(.text, default: ""))
        }
    }
}

struct RemoteStatus: Decodable, Equatable, Sendable {
    let ok: Bool
    let accessibility: Bool
    let appVersion: String
    let audioDevice: String
    let douyinRunning: Bool
    let douyinFrontmost: Bool
    let douyinOpening: Bool
    let douyinFeedState: String
    let douyinFeedError: String?
    let host: String
    let ip: String
    let port: Int
    let volume: Int?
    let volumeAdjustable: Bool
    let muted: Bool
    let sleepAction: String
    let sleepTimerRemainingSec: Int
    let sleepTimerTotalSec: Int
    let customSleepMinutes: Int?
    let hasSeries: Bool
    let seriesTitle: String?

    private enum CodingKeys: String, CodingKey {
        case ok, accessibility, appVersion, audioDevice, douyinRunning, douyinFrontmost, douyinOpening
        case douyinFeedState, douyinFeedError, host, ip, port, volume, volumeAdjustable, muted, sleepAction
        case sleepTimerRemainingSec, sleepTimerTotalSec, customSleepMinutes, hasSeries, seriesTitle
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ok = try fields.read(.ok, default: false)
        accessibility = try fields.read(.accessibility, default: false)
        appVersion = try fields.read(.appVersion, default: "")
        audioDevice = try fields.read(.audioDevice, default: "")
        douyinRunning = try fields.read(.douyinRunning, default: false)
        douyinFrontmost = try fields.read(.douyinFrontmost, default: false)
        douyinOpening = try fields.read(.douyinOpening, default: false)
        douyinFeedState = try fields.read(.douyinFeedState, default: "unknown")
        douyinFeedError = try fields.decodeIfPresent(String.self, forKey: .douyinFeedError)
        host = try fields.read(.host, default: "")
        ip = try fields.read(.ip, default: "")
        port = try fields.read(.port, default: 0)
        volume = try fields.decodeIfPresent(Int.self, forKey: .volume)
        volumeAdjustable = try fields.read(.volumeAdjustable, default: false)
        muted = try fields.read(.muted, default: false)
        sleepAction = try fields.read(.sleepAction, default: "")
        sleepTimerRemainingSec = try fields.read(.sleepTimerRemainingSec, default: 0)
        sleepTimerTotalSec = try fields.read(.sleepTimerTotalSec, default: 0)
        customSleepMinutes = try fields.decodeIfPresent(Int.self, forKey: .customSleepMinutes)
        hasSeries = try fields.read(.hasSeries, default: false)
        seriesTitle = try fields.decodeIfPresent(String.self, forKey: .seriesTitle)
    }

    var isValid: Bool {
        ok && (1...65535).contains(port) && !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct DouyinCommentImage: Decodable, Equatable, Sendable {
    let url: String
    let alt: String
    let width: Int?
    let height: Int?

    private enum CodingKeys: String, CodingKey {
        case url, alt, width, height
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        url = try fields.read(.url, default: "")
        alt = try fields.read(.alt, default: "")
        width = try fields.decodeIfPresent(Int.self, forKey: .width)
        height = try fields.decodeIfPresent(Int.self, forKey: .height)
    }
}

struct DouyinCommentItem: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let author: String
    let avatarUrl: String?
    let segments: [DouyinCommentSegment]
    let images: [DouyinCommentImage]
    let text: String
    let meta: String
    let likes: String
    let tags: [String]
    let expandLabel: String?
    private(set) var replies: [DouyinCommentItem]

    private enum CodingKeys: String, CodingKey {
        case id, author, avatarUrl, segments, images, text, meta, likes, tags, expandLabel, replies
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.read(.id, default: "")
        author = try fields.read(.author, default: "")
        avatarUrl = try fields.decodeIfPresent(String.self, forKey: .avatarUrl)
        segments = try fields.read(.segments, default: [])
        images = try fields.read(.images, default: [])
        text = try fields.decodeIfPresent(String.self, forKey: .text) ?? segments.map(\.plainText).joined()
        meta = try fields.read(.meta, default: "")
        likes = try fields.read(.likes, default: "")
        tags = try fields.read(.tags, default: [])
        expandLabel = try fields.decodeIfPresent(String.self, forKey: .expandLabel)
        replies = try fields.read(.replies, default: [])
    }

    static func merge(_ previous: Self, _ incoming: Self) -> Self {
        var updated = incoming
        updated.replies = previous.replies.mergingByID(incoming.replies, combine: merge)
        return updated
    }
}

struct DouyinCommentsSnapshot: Decodable, Equatable, Sendable {
    let ok: Bool?
    let open: Bool
    let totalText: String?
    let comments: [DouyinCommentItem]
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case ok, open, totalText, comments, error
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ok = try fields.decodeIfPresent(Bool.self, forKey: .ok)
        open = try fields.read(.open, default: false)
        totalText = try fields.decodeIfPresent(String.self, forKey: .totalText)
        comments = try fields.read(.comments, default: [])
        error = try fields.decodeIfPresent(String.self, forKey: .error)
    }
}

struct DouyinSeriesEpisode: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let index: Int
    let title: String
    let duration: String
    let coverUrl: String?
    var playing: Bool

    private enum CodingKeys: String, CodingKey {
        case id, index, title, duration, coverUrl, playing
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.read(.id, default: "")
        index = try fields.read(.index, default: 0)
        title = try fields.read(.title, default: "")
        duration = try fields.read(.duration, default: "")
        coverUrl = try fields.decodeIfPresent(String.self, forKey: .coverUrl)
        playing = try fields.read(.playing, default: false)
    }
}

struct DouyinSeriesSnapshot: Decodable, Equatable, Sendable {
    let ok: Bool?
    let open: Bool
    let title: String?
    let totalText: String?
    let currentIndex: Int?
    let hasNext: Bool
    let episodes: [DouyinSeriesEpisode]
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case ok, open, title, totalText, currentIndex, hasNext, episodes, error
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ok = try fields.decodeIfPresent(Bool.self, forKey: .ok)
        open = try fields.read(.open, default: false)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        totalText = try fields.decodeIfPresent(String.self, forKey: .totalText)
        currentIndex = try fields.decodeIfPresent(Int.self, forKey: .currentIndex)
        hasNext = try fields.read(.hasNext, default: false)
        episodes = try fields.read(.episodes, default: [])
        error = try fields.decodeIfPresent(String.self, forKey: .error)
    }
}

// Mac snapshots may cover only visible rows. Keep the reading order and off-screen rows.
extension Array where Element: Identifiable, Element.ID == String {
    func mergingByID(_ page: Self, combine: (Element, Element) -> Element = { _, new in new }) -> Self {
        var result: Self = []
        var indices: [String: Int] = [:]
        for item in self + page where !item.id.isEmpty {
            if let index = indices[item.id] {
                result[index] = combine(result[index], item)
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
    let scheme: String
    let host: String
    let port: Int
    let token: String
    var isLocal: Bool { host.hasSuffix(".local") }

    private init(scheme: String, host: String, port: Int, token: String) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.token = token
    }

    static func isValidToken(_ token: String) -> Bool {
        token.wholeMatch(of: #/[0-9a-fA-F]{32}/#) != nil
    }

    private static func isIPv4(_ host: String, allowLoopback: Bool) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == host else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (172, 16...31), (192, 168), (100, 64...127): return true
        case (127, _): return allowLoopback
        default: return false
        }
    }

    static func isLANIPv4(_ host: String) -> Bool {
        isIPv4(host, allowLoopback: false)
    }

    static func isDirectHost(_ host: String) -> Bool {
        if host == "localhost" || isIPv4(host, allowLoopback: true) { return true }
        guard host.wholeMatch(of: #/[0-9a-f:.]+/#) != nil else { return false }
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { bytes in
            (bytes[0] & 0xfe == 0xfc) || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
                || (bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1)
        }
    }

    static func parse(_ raw: String) -> PairingPayload? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidToken(value) { return Self(scheme: "http", host: "", port: 0, token: value) }

        guard let url = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(),
              ["", "/", "/pair"].contains(url.percentEncodedPath),
              let separator = value.range(of: "://") else { return nil }

        var params: [String: String] = [:]
        for section in [url.percentEncodedQuery, url.percentEncodedFragment].compactMap({ $0 }) {
            for part in section.split(separator: "&") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard var key = pair[0].removingPercentEncoding else { return nil }
                if key == "token" { key = "t" }
                guard ["t", "host", "port"].contains(key) else { continue }
                guard params[key] == nil, pair.count == 2, let decoded = pair[1].removingPercentEncoding else { return nil }
                params[key] = decoded
            }
        }
        guard let token = params["t"], isValidToken(token) else { return nil }

        // Inspect the authority before URL host rewriting, IDNA conversion or DNS lookup.
        let authority = value[separator.upperBound...].prefix { !"/?#".contains($0) }
        var host: String
        let rawPort: String
        switch scheme {
        case "couchswipe":
            guard authority.lowercased() == "pair", let name = params["host"],
                  name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            host = name.lowercased()
            rawPort = params["port"] ?? String(defaultPort)
        case "http", "https":
            guard let match = authority.wholeMatch(of: #/(\[[a-fA-F0-9:.]+\]|[a-zA-Z0-9.-]+)(?::([0-9]+))?/#) else { return nil }
            host = match.1.lowercased()
            rawPort = match.2.map(String.init) ?? (scheme == "https" ? "443" : "80")
        default: return nil
        }
        if host.hasPrefix("["), host.hasSuffix("]"), host.contains(":") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".local.") { host.removeLast() }
        let local = host.count <= 253 && host.wholeMatch(of: #/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+local/#) != nil
        guard local || isDirectHost(host), rawPort.wholeMatch(of: #/[0-9]+/#) != nil,
              let port = Int(rawPort), (1...65535).contains(port) else { return nil }
        return Self(scheme: scheme == "https" ? "https" : "http", host: host, port: port, token: token)
    }
}
