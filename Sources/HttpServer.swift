import Darwin
import Foundation
import Network
import os

final class HttpServer {
    private let configStore: ConfigStore, controller: DouyinController, enableBonjour: Bool
    private let serverQueue = DispatchQueue(label: "com.melomei.couchswipe.http")
    private let requestQueue = DispatchQueue(label: "com.melomei.couchswipe.http.worker", attributes: .concurrent)
    private var listener: NWListener?, activity: NSObjectProtocol?, heldRequests: [HeldRequest] = [], connections: [ClientConnection] = [], acceptedConnections = 0
    private(set) var boundPort = 0

    /// mtime-keyed pre-assembled HTTP/1.1 responses for `web/` assets.
    private struct CachedStatic {
        let path: String; let mtimeSec: Int; let mtimeNsec: Int; let size: off_t
        let getKA: Data; let getClose: Data; let headKA: Data; let headClose: Data
    }
    private let staticCache = OSAllocatedUnfairLock(initialState: [String: CachedStatic]())

    static let maxHoldSeconds: TimeInterval = 25, maxHeldRequests = 8, idleTimeout: TimeInterval = 60, maxConnections = 32
    private static let maxBodyBytes = 65_536, maxHeaderBytes = 16_384, maxBufferedBytes = 73_728, compactThreshold = 8_192
    private static let requestTimeout: TimeInterval = 5, reopenDelay: TimeInterval = 0.5, headerSeparator = Data("\r\n\r\n".utf8)
    private static let commonHeaders =
        "Cache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\n" +
        "Access-Control-Allow-Headers: Content-Type, X-Auth-Token, Authorization\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\n\r\n"
    private static let mimeTypes: [String: String] = [
        "html": "text/html; charset=utf-8", "htm": "text/html; charset=utf-8", "webmanifest": "application/manifest+json; charset=utf-8",
        "svg": "image/svg+xml; charset=utf-8", "js": "application/javascript; charset=utf-8", "mjs": "application/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8", "json": "application/json; charset=utf-8", "png": "image/png", "ico": "image/x-icon"
    ]
    private static let staticReceipts: [String: String] = [
        "quit_douyin": "退出抖音", "next": "上滑 · 下一条", "prev": "下滑 · 上一条", "play_pause": "播放 / 暂停",
        "like": "点赞", "comment": "评论模式", "comments_open": "打开评论", "comments_close": "收起评论",
        "comments_more": "加载更多评论", "comments_expand": "展开回复", "series_open": "打开选集", "series_close": "收起选集",
        "series_next": "合集 · 下一集", "series_select": "切换合集分集", "series_more": "加载更多选集",
        "favorite": "收藏", "clear_screen": "清屏", "fullscreen": "全屏", "web_fullscreen": "网页全屏",
        "seek_forward": "快进", "seek_backward": "快退", "speed_down": "2.0× 倍速", "speed_up": "恢复 1.0×",
        "scroll": "滚动评论", "launch_douyin": "一键开刷", "start_watching": "一键开刷"
    ]

    init(configStore: ConfigStore, controller: DouyinController, enableBonjour: Bool = true) {
        self.configStore = configStore; self.controller = controller; self.enableBonjour = enableBonjour
    }

    @discardableResult
    func start(port: Int, timeoutSec: TimeInterval = 5.0) throws -> Int {
        let opened = DispatchSemaphore(value: 0); var startError: Error?
        controller.onStatusRevisionAdvance = { [weak self] in self?.serverQueue.async { self?.releaseAdvancedRequests() } }
        controller.onNetworkAddressDidChange = { [weak self] in self?.serverQueue.async { self?.evictClientsForNetworkChange() } }
        try serverQueue.sync { try openListener(port: port) { startError = $0; opened.signal() } }
        if opened.wait(timeout: .now() + timeoutSec) == .timedOut {
            stop(); throw NSError(domain: "HttpServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "HTTP 服务启动超时"])
        }
        if let startError { stop(); throw startError }
        // Douyin covers this app's window for as long as it is used, and App Nap then starves requests under load. Only `latencyCritical`
        // also spares short waits, which otherwise stretch past 60 ms. Idle system sleep stays allowed.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Serving the phone remote")
        return serverQueue.sync { activity = awake; return boundPort }
    }

    /// Runs on `serverQueue`; `onFirstState` hears once whether the port opened. A failure after that replaces the listener on the same
    /// port: losing mDNSResponder fails the whole listener, so the phone would find the port closed until the app is relaunched.
    private func openListener(port: Int, onFirstState: @escaping (Error?) -> Void) throws {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp); params.allowLocalEndpointReuse = true
        let nwListener: NWListener
        if port == 0 { nwListener = try NWListener(using: params) }
        else {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                throw NSError(domain: "HttpServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效端口号: \(port)"])
            }
            nwListener = try NWListener(using: params, on: nwPort)
        }
        if enableBonjour { nwListener.service = NWListener.Service(name: "CouchSwipe", type: "_http._tcp") }
        nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
            guard let self, let nwListener, nwListener === self.listener else { return }
            switch state {
            case .ready where self.boundPort == 0: self.boundPort = Int(nwListener.port?.rawValue ?? UInt16(port)); onFirstState(nil)
            case .failed(let error):
                nwListener.cancel()
                if self.boundPort == 0 { onFirstState(error) } else { self.reopen(after: nwListener) }
            default: break
            }
        }
        nwListener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener = nwListener; nwListener.start(queue: serverQueue)
    }
    private func reopen(after failed: NWListener) {
        serverQueue.asyncAfter(deadline: .now() + Self.reopenDelay) { [weak self] in
            guard let self, self.listener === failed else { return }
            do { try self.openListener(port: self.boundPort) { _ in } } catch { self.reopen(after: failed) }
        }
    }

    func stop() {
        controller.onStatusRevisionAdvance = nil
        controller.onNetworkAddressDidChange = nil
        serverQueue.sync { listener?.cancel(); listener = nil; heldRequests.forEach(drop); connections.forEach(close); activity.map(ProcessInfo.processInfo.endActivity); activity = nil }
        controller.handleAllClientsDisconnected()
    }
    var heldRequestCount: Int { serverQueue.sync { heldRequests.count } }
    var acceptedConnectionCount: Int { serverQueue.sync { acceptedConnections } }
    var staticCacheEntryCount: Int { staticCache.withLock(\.count) }

    // MARK: - Persistent Connections (Zero-Copy Read Cursor)

    private final class ClientConnection {
        enum Phase { case idle, reading(RequestTrace), processing, closed }
        let id: Int; let connection: NWConnection; let timer: DispatchSourceTimer
        var phase = Phase.idle, buffer = Data(), readOffset = 0, requestCount = 0, peerFinished = false, idleSince = DispatchTime.now()
        init(id: Int, connection: NWConnection, queue: DispatchQueue) {
            self.id = id; self.connection = connection; self.timer = DispatchSource.makeTimerSource(queue: queue)
        }
        var isIdle: Bool { if case .idle = phase { return true }; return false }
        var isClosed: Bool { if case .closed = phase { return true }; return false }
        var unreadCount: Int { buffer.count - readOffset }
        var unreadSlice: Data { buffer[readOffset...] }
        func consume(_ count: Int) {
            readOffset += count
            if readOffset >= buffer.count { buffer.removeAll(keepingCapacity: buffer.count <= 16_384); readOffset = 0 }
            else if readOffset >= HttpServer.compactThreshold { buffer.removeSubrange(0..<readOffset); readOffset = 0 }
        }
    }
    private struct Exchange { let client: ClientConnection; let trace: RequestTrace; let keepAlive: Bool; let isHead: Bool }

    private func accept(_ connection: NWConnection) {
        if connections.count >= Self.maxConnections {
            guard let stalest = connections.filter(\.isIdle).min(by: { $0.idleSince < $1.idleSince }) else { connection.cancel(); return }
            close(stalest)
        }
        acceptedConnections += 1
        let client = ClientConnection(id: acceptedConnections, connection: connection, queue: serverQueue)
        connections.append(client)
        client.timer.setEventHandler { [weak self, weak client] in
            if let self, let client { switch client.phase { case .idle, .reading: self.close(client); case .processing, .closed: break } }
        }
        client.idleSince = .now(); client.timer.schedule(deadline: .now() + Self.idleTimeout); client.timer.resume()
        connection.stateUpdateHandler = { [weak self, weak client] state in
            if let self, let client { switch state { case .failed, .cancelled: self.close(client); default: break } }
        }
        connection.start(queue: serverQueue); receive(client)
    }

    private func receive(_ client: ClientConnection) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, !client.isClosed else { return }
            if let data { client.buffer.append(data) }
            guard error == nil else { self.close(client); return }
            if isComplete { client.peerFinished = true }
            self.advance(client)
            if !isComplete, !client.isClosed { self.receive(client) }
        }
    }

    private func advance(_ client: ClientConnection) {
        let trace: RequestTrace
        switch client.phase {
        case .closed: return
        case .processing:
            if client.unreadCount > Self.maxBufferedBytes { close(client) }
            else if client.peerFinished, let held = heldRequests.first(where: { $0.exchange.client === client }) { drop(held) }
            return
        case .idle:
            let slice = client.unreadSlice, first = slice.firstIndex { $0 != 0x0D && $0 != 0x0A } ?? slice.endIndex
            if first > slice.startIndex { client.consume(first - slice.startIndex) }
            guard client.unreadCount > 0 else { if client.peerFinished { close(client) }; return }
            client.requestCount += 1; trace = RequestTrace(connection: client.id, request: client.requestCount)
            client.phase = .reading(trace); client.timer.schedule(deadline: .now() + Self.requestTimeout)
        case .reading(let current): trace = current
        }
        switch HttpRequest.frame(client.unreadSlice) {
        case .incomplete: if client.peerFinished { close(client) }
        case .rejected(let status, let reason, let message):
            client.phase = .processing; client.timer.schedule(deadline: .distantFuture)
            sendJSON(status, reason, ["ok": false, "error": message], to: Exchange(client: client, trace: trace, keepAlive: false, isHead: false))
        case .complete(let req, let consumed):
            client.consume(consumed); client.phase = .processing; client.timer.schedule(deadline: .distantFuture); trace.mark("received")
            let exchange = Exchange(client: client, trace: trace, keepAlive: req.keepAlive, isHead: req.method == "HEAD")
            requestQueue.async { self.route(req, exchange) }
        }
    }

    private func responseSent(_ exchange: Exchange, error: NWError?) {
        let client = exchange.client
        guard case .processing = client.phase else { return }
        guard error == nil, exchange.keepAlive else { close(client); return }
        client.phase = .idle; client.idleSince = .now(); client.timer.schedule(deadline: .now() + Self.idleTimeout); advance(client)
    }
    private func close(_ client: ClientConnection) {
        guard !client.isClosed else { return }
        client.phase = .closed; client.timer.cancel(); connections.removeAll { $0 === client }
        if let held = heldRequests.first(where: { $0.exchange.client === client }) { _ = finish(held, disconnected: true) }
        client.connection.cancel()
        if connections.isEmpty { controller.handleAllClientsDisconnected() }
    }

    // MARK: - HTTP Framing & Routing

    struct HttpRequest {
        let method: String; let target: String; let headers: [String: String]; let body: Data; let keepAlive: Bool
        enum Framing { case incomplete, complete(HttpRequest, consumed: Int), rejected(status: Int, reason: String, message: String) }

        static func frame(_ buffer: Data) -> Framing {
            let tooLarge = Framing.rejected(status: 431, reason: "Request Header Fields Too Large", message: "请求头过长")
            guard let sep = buffer.range(of: HttpServer.headerSeparator) else { return buffer.count > HttpServer.maxHeaderBytes ? tooLarge : .incomplete }
            guard sep.lowerBound - buffer.startIndex <= HttpServer.maxHeaderBytes else { return tooLarge }
            let head = buffer[buffer.startIndex..<sep.lowerBound]
            guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return .rejected(status: 400, reason: "Bad Request", message: "无法解析请求头") }
            let lines = text.components(separatedBy: "\r\n"), reqLine = lines[0].split(separator: " ", omittingEmptySubsequences: true)
            guard reqLine.count >= 2 else { return .rejected(status: 400, reason: "Bad Request", message: "请求行格式错误") }
            var headers: [String: String] = [:], contentLengths = Set<String>()
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let k = String(line[..<colon]).trimmed.lowercased(), v = String(line[line.index(after: colon)...]).trimmed
                if k == "content-length" { contentLengths.insert(v) }; headers[k] = v
            }
            guard headers["transfer-encoding"] == nil else { return .rejected(status: 501, reason: "Not Implemented", message: "不支持分块传输的请求体") }
            guard contentLengths.count <= 1, let bodyLen = Int(contentLengths.first ?? "0"), bodyLen >= 0 else { return .rejected(status: 400, reason: "Bad Request", message: "无效的 Content-Length") }
            guard bodyLen <= HttpServer.maxBodyBytes else { return .rejected(status: 413, reason: "Payload Too Large", message: "请求体超过 64KB 限制") }
            let bodyEnd = sep.upperBound + bodyLen; guard buffer.endIndex >= bodyEnd else { return .incomplete }
            let version = reqLine.count >= 3 ? reqLine[2].uppercased() : "HTTP/1.0"
            let opts = Set((headers["connection"] ?? "").lowercased().split(separator: ",").map { String($0).trimmed })
            return .complete(HttpRequest(method: reqLine[0].uppercased(), target: String(reqLine[1]), headers: headers,
                                         body: bodyLen == 0 ? Data() : Data(buffer[sep.upperBound..<bodyEnd]),
                                         keepAlive: !opts.contains("close") && (version == "HTTP/1.1" || opts.contains("keep-alive"))),
                             consumed: bodyEnd - buffer.startIndex)
        }
    }

    private func route(_ req: HttpRequest, _ exchange: Exchange) {
        let trace = exchange.trace; trace.mark("dispatched")
        let pathOnly = req.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.target
        trace.describe(method: req.method, path: pathOnly)
        if req.method == "OPTIONS" { sendResponse(204, "No Content", "text/plain; charset=utf-8", Data(), to: exchange); return }
        let comps = URLComponents(string: "http://localhost" + req.target), path = comps?.path ?? pathOnly
        guard path.hasPrefix("/api/") else {
            guard req.method == "GET" || req.method == "HEAD" else { sendJSON(405, "Method Not Allowed", ["ok": false, "error": "Method Not Allowed"], to: exchange); return }
            serveStatic(path: path, headOnly: req.method == "HEAD", to: exchange); return
        }
        guard configStore.verifyToken(extractToken(headers: req.headers, queryItems: comps?.queryItems)) else {
            sendJSON(401, "Unauthorized", ["ok": false, "error": "unauthorized"], to: exchange); return
        }
        controller.recordClientHeartbeat(); trace.mark("authorized")

        switch (req.method, path) {
        case ("GET", "/api/status"):
            if let q = comps?.queryItems, let w = q.first(where: { $0.name == "wait" })?.value.flatMap(Double.init), w.isFinite, w > 0,
               let rev = q.first(where: { $0.name == "rev" })?.value.flatMap(UInt64.init) {
                trace.describe(method: req.method, path: path, detail: "hold"); holdStatusRequest(afterRevision: rev, wait: min(w, Self.maxHoldSeconds), exchange: exchange); return
            }
            sendJSON(200, "OK", controller.statusDictionary(boundPort: boundPort), to: exchange)
        case ("GET", "/api/comments"):
            let s = controller.commentsSnapshot(); var res = s.toDictionary(); res["ok"] = s.error == nil; sendJSON(200, "OK", res, to: exchange)
        case ("GET", "/api/series"):
            let s = controller.seriesSnapshot(); var res = s.toDictionary(); res["ok"] = s.error == nil; sendJSON(200, "OK", res, to: exchange)
        case ("POST", "/api/action"), ("POST", "/api/sleep"):
            handleJSONPost(path: path, body: req.body, exchange: exchange)
        default: sendJSON(404, "Not Found", ["ok": false, "error": "未知接口"], to: exchange)
        }
    }

    private func handleJSONPost(path: String, body: Data, exchange: Exchange) {
        guard !body.isEmpty, let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(400, "Bad Request", ["ok": false, "error": "请求体必须是合法 JSON 对象"], to: exchange); return
        }
        let isAction = path == "/api/action"
        if isAction { exchange.trace.describe(method: "POST", path: path, detail: payload["action"] as? String) }
        let outcome = isAction ? controller.handleAction(payload: payload, trace: exchange.trace) : controller.handleSleep(payload: payload)
        if isAction { exchange.trace.mark("handled") }
        let status = controller.statusDictionary(boundPort: boundPort, pendingFeed: outcome.pendingFeed)
        if isAction { exchange.trace.mark("status") }

        var res: [String: Any] = ["ok": outcome.ok, "status": status]
        let receipt = isAction ? Self.actionReceipt(payload: payload, status: status) : Self.sleepReceipt(payload: payload, status: status)
        if outcome.ok, let label = receipt {
            controller.recordRemoteAction(label)
            if outcome.commentsSnapshot != nil || outcome.seriesSnapshot != nil { res["receipt"] = label }
        }
        if outcome.pending { res["pending"] = true }
        if let c = outcome.commentsSnapshot { res["comments"] = c.toDictionary() }
        if let s = outcome.seriesSnapshot { res["series"] = s.toDictionary() }
        if let err = outcome.error { res["error"] = err }
        sendJSON(200, "OK", res, to: exchange)
    }

    // MARK: - Long Polling, Receipts & Static Cache

    private final class HeldRequest {
        let exchange: Exchange; let afterRevision: UInt64; let timer: DispatchSourceTimer
        init(exchange: Exchange, afterRevision: UInt64, timer: DispatchSourceTimer) { self.exchange = exchange; self.afterRevision = afterRevision; self.timer = timer }
    }

    private func holdStatusRequest(afterRevision: UInt64, wait: TimeInterval, exchange: Exchange) {
        serverQueue.async { [self] in
            while heldRequests.count >= Self.maxHeldRequests, let oldest = heldRequests.first { release(oldest) }
            let timer = DispatchSource.makeTimerSource(queue: serverQueue); timer.schedule(deadline: .now() + wait)
            let req = HeldRequest(exchange: exchange, afterRevision: afterRevision, timer: timer)
            timer.setEventHandler { [weak self, weak req] in if let self, let req { self.release(req) } }
            heldRequests.append(req); controller.beginHeldClientRequest(); timer.resume()
            if exchange.client.isClosed || exchange.client.peerFinished { drop(req) }
            else if controller.currentStatusRevision > afterRevision { release(req) }
        }
    }
    private func releaseAdvancedRequests() { let rev = controller.currentStatusRevision; for req in heldRequests where req.afterRevision < rev { release(req) } }
    private func finish(_ req: HeldRequest, disconnected: Bool = false) -> Bool {
        guard let idx = heldRequests.firstIndex(where: { $0 === req }) else { return false }
        heldRequests.remove(at: idx); req.timer.cancel(); controller.endHeldClientRequest(refreshSeenAt: !disconnected); return true
    }
    private func release(_ req: HeldRequest) {
        guard finish(req) else { return }; req.exchange.trace.mark("released")
        requestQueue.async { self.sendJSON(200, "OK", self.controller.statusDictionary(boundPort: self.boundPort), to: req.exchange) }
    }
    private func drop(_ req: HeldRequest) { if finish(req, disconnected: true) { close(req.exchange.client) } }
    private func evictClientsForNetworkChange() {
        for req in Array(heldRequests) where finish(req, disconnected: true) {
            req.exchange.trace.mark("net_evicted")
            let closingExchange = Exchange(client: req.exchange.client, trace: req.exchange.trace, keepAlive: false, isHead: req.exchange.isHead)
            requestQueue.async { self.sendJSON(200, "OK", self.controller.statusDictionary(boundPort: self.boundPort), to: closingExchange) }
        }
        connections.filter(\.isIdle).forEach(close)
    }

    private static func actionReceipt(payload: [String: Any], status: [String: Any]) -> String? {
        guard let action = payload["action"] as? String else { return nil }
        if let label = staticReceipts[action] { return label }
        if action == "mute_toggle" { return (status["muted"] as? Bool) == true ? "静音" : "取消静音" }
        guard ["volume_set", "volume_step", "volume_up", "volume_down"].contains(action) else { return nil }
        return (status["volume"] as? Int).flatMap { (status["volumeAdjustable"] as? Bool) == true ? "音量 \($0)%" : nil } ?? "调节音量"
    }
    private static func sleepReceipt(payload: [String: Any], status: [String: Any]) -> String? {
        switch payload["mode"] as? String { case "timer": "定时 \(max(1, (status["sleepTimerTotalSec"] as? Int ?? 0) / 60)) 分"; case "cancel": "取消定时"; case "now": "锁屏关屏"; default: nil }
    }
    private func extractToken(headers: [String: String], queryItems: [URLQueryItem]?) -> String? {
        if let tok = headers["x-auth-token"], !tok.isEmpty { return tok }
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") { return String(auth.dropFirst(7)).trimmed }
        return queryItems?.first { ($0.name == "t" || $0.name == "token") && !($0.value ?? "").isEmpty }?.value
    }

    private func serveStatic(path: String, headOnly: Bool, to exchange: Exchange) {
        let name = path == "/" ? "index.html" : String(path.drop(while: { $0 == "/" }))
        guard !name.isEmpty, !name.contains(".."), !name.contains("/"), !name.contains("\\") else { sendJSON(404, "Not Found", ["ok": false, "error": "Not Found"], to: exchange); return }
        if let e = loadCachedStatic(named: name) {
            sendPrebuilt(headOnly ? (exchange.keepAlive ? e.headKA : e.headClose) : (exchange.keepAlive ? e.getKA : e.getClose), status: 200, to: exchange); return
        }
        if name == "index.html" {
            let html = "<!doctype html><meta charset=\"utf-8\"><title>躺刷</title><body style=\"background:#0F0F12;color:#EDEBE8;font-family:system-ui;padding:32px\"><h3>前端资源未就绪</h3><p>未找到 Resources/web/index.html，请确认 web/ 已打入应用包。</p></body>"
            sendResponse(503, "Service Unavailable", "text/html; charset=utf-8", Data(html.utf8), to: exchange)
        } else { sendJSON(404, "Not Found", ["ok": false, "error": "Not Found"], to: exchange) }
    }

    static let requiredWebAssets = ["index.html", "manifest.webmanifest", "icon.svg"]
    static func webAssetRoots(fileManager fm: FileManager = .default) -> [URL] {
        [Bundle.main.resourceURL, URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)].compactMap { $0 }
    }
    static func inspectWebAssets(roots: [URL] = webAssetRoots()) -> (complete: Bool, root: String?, files: [String: Int], missing: [String]) {
        let fm = FileManager.default
        var resolvedRoot: String?, files: [String: Int] = [:], missing: [String] = []
        for name in requiredWebAssets {
            var st = stat()
            if let url = roots.map({ $0.appendingPathComponent("web/\(name)", isDirectory: false) })
                .first(where: { fm.fileExists(atPath: $0.path) && stat($0.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_size > 0 }) {
                if resolvedRoot == nil { resolvedRoot = url.deletingLastPathComponent().path }
                files[name] = Int(st.st_size)
            } else {
                missing.append(name)
            }
        }
        return (missing.isEmpty, resolvedRoot, files, missing)
    }

    private func loadCachedStatic(named filename: String) -> CachedStatic? {
        var st = stat()
        if let c = staticCache.withLock({ $0[filename] }) {
            if stat(c.path, &st) == 0, st.st_mtimespec.tv_sec == c.mtimeSec, st.st_mtimespec.tv_nsec == c.mtimeNsec, st.st_size == c.size { return c }
            staticCache.withLock { _ = $0.removeValue(forKey: filename) }
        }
        let fm = FileManager.default, roots = Self.webAssetRoots(fileManager: fm)
        guard let url = roots.map({ $0.appendingPathComponent("web/\(filename)", isDirectory: false) }).first(where: { fm.fileExists(atPath: $0.path) }),
              stat(url.path, &st) == 0, let data = try? Data(contentsOf: url) else { return nil }
        let mime = Self.mimeTypes[(filename as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
        let entry = CachedStatic(
            path: url.path, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size,
            getKA: Self.buildResponse(200, "OK", mime, data, keepAlive: true, isHead: false), getClose: Self.buildResponse(200, "OK", mime, data, keepAlive: false, isHead: false),
            headKA: Self.buildResponse(200, "OK", mime, data, keepAlive: true, isHead: true), headClose: Self.buildResponse(200, "OK", mime, data, keepAlive: false, isHead: true)
        )
        staticCache.withLock { $0[filename] = entry }; return entry
    }

    private static func buildResponse(_ status: Int, _ reason: String, _ contentType: String, _ body: Data, keepAlive: Bool, isHead: Bool) -> Data {
        let conn = keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=\(Int(idleTimeout))\r\n" : "Connection: close\r\n"
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n\(conn)\(commonHeaders)"
        var payload = Data(); payload.reserveCapacity(header.utf8.count + (isHead ? 0 : body.count))
        payload.append(contentsOf: header.utf8); if !isHead { payload.append(body) }; return payload
    }
    private func sendJSON(_ status: Int, _ reason: String, _ object: [String: Any], to exchange: Exchange) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        sendResponse(status, reason, "application/json; charset=utf-8", data, to: exchange)
    }
    private func sendResponse(_ status: Int, _ reason: String, _ contentType: String, _ body: Data, to exchange: Exchange) {
        sendPrebuilt(Self.buildResponse(status, reason, contentType, body, keepAlive: exchange.keepAlive, isHead: exchange.isHead), status: status, to: exchange)
    }
    private func sendPrebuilt(_ payload: Data, status: Int, to exchange: Exchange) {
        exchange.client.connection.send(content: payload, completion: .contentProcessed { [self] error in
            exchange.trace.finish(status: status); responseSent(exchange, error: error)
        })
    }
}
