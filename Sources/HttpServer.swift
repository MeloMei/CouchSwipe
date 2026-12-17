import Foundation
import Network

final class HttpServer {
    private let configStore: ConfigStore
    private let controller: DouyinController
    private let enableBonjour: Bool
    private let serverQueue = DispatchQueue(label: "com.melomei.couchswipe.http")
    private let requestQueue = DispatchQueue(label: "com.melomei.couchswipe.http.worker", attributes: .concurrent)

    private var listener: NWListener?
    private(set) var boundPort: Int = 0
    private var isRunning = false
    // Only touched on serverQueue, oldest first.
    private var heldRequests: [HeldRequest] = []
    private var connections: [ClientConnection] = []
    private var acceptedConnections = 0

    /// Longest a status request may be held, and how many may be held at once.
    static let maxHoldSeconds: TimeInterval = 25
    static let maxHeldRequests = 8

    private static let maxBodyBytes = 65_536
    private static let maxHeaderBytes = 16_384
    /// What one connection may have buffered: a request in flight plus whatever the peer queued behind it.
    private static let maxBufferedBytes = 73_728
    /// How long a kept-alive connection may sit between requests, and how long one request may take to arrive.
    static let idleTimeout: TimeInterval = 60
    private static let requestTimeout: TimeInterval = 5
    /// Open connections at most; a phone browser keeps up to six, so this leaves room for several phones.
    static let maxConnections = 32

    init(configStore: ConfigStore, controller: DouyinController, enableBonjour: Bool = true) {
        self.configStore = configStore
        self.controller = controller
        self.enableBonjour = enableBonjour
    }

    @discardableResult
    func start(port: Int, timeoutSec: TimeInterval = 5.0) throws -> Int {
        // Every reply is one write, so Nagle would only hold a tap's answer back waiting for the phone's ACK.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if port == 0 {
            nwListener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                throw NSError(domain: "HttpServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效端口号: \(port)"])
            }
            nwListener = try NWListener(using: params, on: nwPort)
        }

        if enableBonjour {
            nwListener.service = NWListener.Service(name: "CouchSwipe", type: "_http._tcp")
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        var startError: Error?
        var readyPort = 0

        nwListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                readyPort = Int(nwListener.port?.rawValue ?? UInt16(port))
                self?.boundPort = readyPort
                self?.isRunning = true
                readySemaphore.signal()
            case .failed(let error):
                startError = error
                self?.isRunning = false
                readySemaphore.signal()
            case .cancelled:
                self?.isRunning = false
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        controller.onStatusRevisionAdvance = { [weak self] in
            self?.serverQueue.async { self?.releaseAdvancedRequests() }
        }
        self.listener = nwListener
        nwListener.start(queue: serverQueue)

        if readySemaphore.wait(timeout: .now() + timeoutSec) == .timedOut {
            nwListener.cancel()
            throw NSError(domain: "HttpServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "HTTP 服务启动超时"])
        }
        if let err = startError {
            nwListener.cancel()
            throw err
        }
        return readyPort
    }

    func stop() {
        controller.onStatusRevisionAdvance = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        serverQueue.async { [self] in
            for request in heldRequests { drop(request) }
            for client in connections { close(client) }
        }
    }

    var heldRequestCount: Int { serverQueue.sync { heldRequests.count } }
    var acceptedConnectionCount: Int { serverQueue.sync { acceptedConnections } }

    // MARK: - Persistent Connections

    /// One TCP connection carrying any number of requests, strictly one at a time (HTTP/1.1 keep-alive).
    /// Only touched on serverQueue. The connection is read for its whole life, so a peer that hangs up is
    /// noticed even while its request is being handled or held.
    private final class ClientConnection {
        enum Phase {
            /// Between requests; the idle timeout is running.
            case idle
            /// Part of a request has arrived; the request timeout is running.
            case reading(RequestTrace)
            /// A complete request is being handled, possibly held for long polling; no timeout runs.
            case processing
            case closed
        }

        let id: Int
        let connection: NWConnection
        let timer: DispatchSourceTimer
        var phase = Phase.idle
        var buffer = Data()
        var requestCount = 0
        var peerFinished = false
        var idleSince = DispatchTime.now()

        init(id: Int, connection: NWConnection, queue: DispatchQueue) {
            self.id = id
            self.connection = connection
            self.timer = DispatchSource.makeTimerSource(queue: queue)
        }

        var isIdle: Bool {
            if case .idle = phase { return true }
            return false
        }

        var isClosed: Bool {
            if case .closed = phase { return true }
            return false
        }

        func arm(after seconds: TimeInterval) { timer.schedule(deadline: .now() + seconds) }
        func disarm() { timer.schedule(deadline: .distantFuture) }
    }

    /// One request and where its answer goes. The connection is reused afterwards only when `keepAlive`.
    private struct Exchange {
        let client: ClientConnection
        let trace: RequestTrace
        let keepAlive: Bool
        let isHead: Bool

        init(client: ClientConnection, trace: RequestTrace, keepAlive: Bool, isHead: Bool = false) {
            self.client = client
            self.trace = trace
            self.keepAlive = keepAlive
            self.isHead = isHead
        }
    }

    private func accept(_ connection: NWConnection) {
        if connections.count >= HttpServer.maxConnections {
            // A connection a browser parked long ago must never lock a phone out, so the stalest idle one makes room.
            guard let stalest = connections.filter(\.isIdle).min(by: { $0.idleSince < $1.idleSince }) else {
                connection.cancel()
                return
            }
            close(stalest)
        }
        acceptedConnections += 1
        let client = ClientConnection(id: acceptedConnections, connection: connection, queue: serverQueue)
        connections.append(client)
        client.timer.setEventHandler { [weak self, weak client] in
            guard let self, let client else { return }
            switch client.phase {
            case .idle, .reading: self.close(client)
            case .processing, .closed: break
            }
        }
        becomeIdle(client)
        client.timer.resume()
        connection.stateUpdateHandler = { [weak self, weak client] state in
            switch state {
            case .failed, .cancelled:
                if let self, let client { self.close(client) }
            default:
                break
            }
        }
        connection.start(queue: serverQueue)
        receive(client)
    }

    private func receive(_ client: ClientConnection) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if case .closed = client.phase { return }
            if let data { client.buffer.append(data) }
            guard error == nil else {
                self.close(client)
                return
            }
            if isComplete { client.peerFinished = true }
            self.advance(client)
            if !isComplete, !client.isClosed { self.receive(client) }
        }
    }

    /// Moves a connection forward on whatever it has buffered: starts, completes or rejects the next request.
    private func advance(_ client: ClientConnection) {
        let trace: RequestTrace
        switch client.phase {
        case .closed:
            return
        case .processing:
            // A peer may queue its next request behind this one; one that hangs up abandons a held wait.
            if client.buffer.count > HttpServer.maxBufferedBytes {
                close(client)
            } else if client.peerFinished, let held = heldRequests.first(where: { $0.exchange.client === client }) {
                drop(held)
            }
            return
        case .idle:
            // RFC 9112 §2.2: empty lines ahead of a request line are ignored.
            let start = client.buffer.firstIndex { $0 != 0x0D && $0 != 0x0A } ?? client.buffer.endIndex
            client.buffer = client.buffer.subdata(in: start..<client.buffer.endIndex)
            guard !client.buffer.isEmpty else {
                if client.peerFinished { close(client) }
                return
            }
            client.requestCount += 1
            trace = RequestTrace(connection: client.id, request: client.requestCount)
            client.phase = .reading(trace)
            client.arm(after: HttpServer.requestTimeout)
        case .reading(let current):
            trace = current
        }

        switch HttpRequest.frame(client.buffer) {
        case .incomplete:
            if client.peerFinished { close(client) }
        case .rejected(let status, let reason, let message):
            // The rest of the stream can no longer be framed, so the connection ends with this answer.
            client.phase = .processing
            client.disarm()
            sendJSON(status: status, reason: reason, object: ["ok": false, "error": message],
                     to: Exchange(client: client, trace: trace, keepAlive: false))
        case .complete(let request, let consumed):
            client.buffer = client.buffer.subdata(in: (client.buffer.startIndex + consumed)..<client.buffer.endIndex)
            client.phase = .processing
            client.disarm()
            trace.mark("received")
            let exchange = Exchange(client: client, trace: trace, keepAlive: request.keepAlive, isHead: request.method == "HEAD")
            requestQueue.async { self.route(request, exchange) }
        }
    }

    private func becomeIdle(_ client: ClientConnection) {
        client.phase = .idle
        client.idleSince = .now()
        client.arm(after: HttpServer.idleTimeout)
    }

    private func responseSent(_ exchange: Exchange, error: NWError?) {
        let client = exchange.client
        guard case .processing = client.phase else { return }
        guard error == nil, exchange.keepAlive else {
            close(client)
            return
        }
        becomeIdle(client)
        // A request the peer already queued is served at once.
        advance(client)
    }

    /// The single way a connection ends, whoever ends it; a wait held on it ends with it.
    private func close(_ client: ClientConnection) {
        if client.isClosed { return }
        client.phase = .closed
        client.timer.cancel()
        connections.removeAll { $0 === client }
        if let held = heldRequests.first(where: { $0.exchange.client === client }) { _ = finish(held) }
        client.connection.cancel()
    }

    // MARK: - HTTP Framing

    struct HttpRequest {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
        let keepAlive: Bool

        enum Framing {
            case incomplete
            case complete(HttpRequest, consumed: Int)
            case rejected(status: Int, reason: String, message: String)
        }

        /// The first request at the front of `buffer`, framed by Content-Length as RFC 9112 §6 describes.
        static func frame(_ buffer: Data) -> Framing {
            let headerTooLarge = Framing.rejected(status: 431, reason: "Request Header Fields Too Large", message: "请求头过长")
            guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return buffer.count > HttpServer.maxHeaderBytes ? headerTooLarge : .incomplete
            }
            guard separator.lowerBound - buffer.startIndex <= HttpServer.maxHeaderBytes else { return headerTooLarge }

            let headData = buffer.subdata(in: buffer.startIndex..<separator.lowerBound)
            guard let headText = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
                return .rejected(status: 400, reason: "Bad Request", message: "无法解析请求头")
            }
            let lines = headText.components(separatedBy: "\r\n")
            let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: true)
            guard requestLine.count >= 2 else {
                return .rejected(status: 400, reason: "Bad Request", message: "请求行格式错误")
            }

            var headers: [String: String] = [:]
            var contentLengths = Set<String>()
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if key == "content-length" { contentLengths.insert(value) }
                headers[key] = value
            }
            guard headers["transfer-encoding"] == nil else {
                return .rejected(status: 501, reason: "Not Implemented", message: "不支持分块传输的请求体")
            }
            guard contentLengths.count <= 1, let bodyLength = Int(contentLengths.first ?? "0"), bodyLength >= 0 else {
                return .rejected(status: 400, reason: "Bad Request", message: "无效的 Content-Length")
            }
            guard bodyLength <= HttpServer.maxBodyBytes else {
                return .rejected(status: 413, reason: "Payload Too Large", message: "请求体超过 64KB 限制")
            }
            let bodyEnd = separator.upperBound + bodyLength
            guard buffer.endIndex >= bodyEnd else { return .incomplete }

            let version = requestLine.count >= 3 ? requestLine[2].uppercased() : "HTTP/1.0"
            let request = HttpRequest(
                method: requestLine[0].uppercased(),
                target: String(requestLine[1]),
                headers: headers,
                body: buffer.subdata(in: separator.upperBound..<bodyEnd),
                keepAlive: wantsKeepAlive(version: version, connection: headers["connection"])
            )
            return .complete(request, consumed: bodyEnd - buffer.startIndex)
        }

        /// RFC 9112 §9.3: HTTP/1.1 persists unless either side says `close`; HTTP/1.0 only when it asks for `keep-alive`.
        static func wantsKeepAlive(version: String, connection: String?) -> Bool {
            let options = Set((connection ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            if options.contains("close") { return false }
            return version == "HTTP/1.1" || options.contains("keep-alive")
        }
    }

    // MARK: - Routing

    private func route(_ request: HttpRequest, _ exchange: Exchange) {
        let trace = exchange.trace
        trace.mark("dispatched")
        let method = request.method
        let rawTarget = request.target
        let bodyData = request.body

        trace.describe(method: method, path: rawTarget.components(separatedBy: "?").first ?? rawTarget)
        if method == "OPTIONS" {
            sendResponse(status: 204, reason: "No Content", contentType: "text/plain; charset=utf-8", body: Data(), to: exchange)
            return
        }

        let urlComponents = URLComponents(string: "http://localhost" + rawTarget)
        let path = urlComponents?.path ?? rawTarget.components(separatedBy: "?").first ?? "/"

        if path.hasPrefix("/api/") {
            let token = extractToken(headers: request.headers, queryItems: urlComponents?.queryItems)
            guard configStore.verifyToken(token) else {
                sendJSON(status: 401, reason: "Unauthorized", object: ["ok": false, "error": "unauthorized"], to: exchange)
                return
            }
            controller.recordClientHeartbeat()
            trace.mark("authorized")

            switch (method, path) {
            case ("GET", "/api/status"):
                if let hold = StatusHold(queryItems: urlComponents?.queryItems) {
                    trace.describe(method: method, path: path, detail: "hold")
                    holdStatusRequest(hold, exchange)
                    return
                }
                let status = controller.statusDictionary(boundPort: boundPort)
                sendJSON(status: 200, reason: "OK", object: status, to: exchange)

            case ("GET", "/api/comments"):
                let snapshot = controller.commentsSnapshot()
                var response = snapshot.toDictionary()
                response["ok"] = snapshot.error == nil
                sendJSON(status: 200, reason: "OK", object: response, to: exchange)

            case ("GET", "/api/series"):
                let snapshot = controller.seriesSnapshot()
                var response = snapshot.toDictionary()
                response["ok"] = snapshot.error == nil
                sendJSON(status: 200, reason: "OK", object: response, to: exchange)

            // Bodies are read as JSON whatever Content-Type says: the web client sends text/plain so that
            // a cross-origin POST stays a simple request and never pays for a CORS preflight.
            case ("POST", "/api/action"):
                guard let payload = parseJSONObject(bodyData) else {
                    sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "请求体必须是合法 JSON 对象"], to: exchange)
                    return
                }
                trace.describe(method: method, path: path, detail: payload["action"] as? String)
                let outcome = controller.handleAction(payload: payload, trace: trace)
                trace.mark("handled")
                let panelAction = outcome.commentsSnapshot != nil || outcome.seriesSnapshot != nil
                let status = controller.statusDictionary(boundPort: boundPort, pendingFeed: outcome.pendingFeed)
                trace.mark("status")
                var response: [String: Any] = [
                    "ok": outcome.ok,
                    "status": status
                ]
                if outcome.ok, let label = HttpServer.actionReceipt(payload: payload, status: status) {
                    controller.recordRemoteAction(label)
                    if panelAction { response["receipt"] = label }
                }
                if outcome.pending { response["pending"] = true }
                if let comments = outcome.commentsSnapshot {
                    response["comments"] = comments.toDictionary()
                }
                if let series = outcome.seriesSnapshot {
                    response["series"] = series.toDictionary()
                }
                if let err = outcome.error {
                    response["error"] = err
                }
                sendJSON(status: 200, reason: "OK", object: response, to: exchange)

            case ("POST", "/api/sleep"):
                guard let payload = parseJSONObject(bodyData) else {
                    sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "请求体必须是合法 JSON 对象"], to: exchange)
                    return
                }
                let outcome = controller.handleSleep(payload: payload)
                let status = controller.statusDictionary(boundPort: boundPort)
                if outcome.ok, let label = HttpServer.sleepReceipt(payload: payload, status: status) {
                    controller.recordRemoteAction(label)
                }
                var response: [String: Any] = [
                    "ok": outcome.ok,
                    "status": status
                ]
                if let err = outcome.error {
                    response["error"] = err
                }
                sendJSON(status: 200, reason: "OK", object: response, to: exchange)

            default:
                sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "未知接口"], to: exchange)
            }
            return
        }

        guard method == "GET" || method == "HEAD" else {
            sendJSON(status: 405, reason: "Method Not Allowed", object: ["ok": false, "error": "Method Not Allowed"], to: exchange)
            return
        }

        serveStatic(path: path, headOnly: method == "HEAD", to: exchange)
    }

    // MARK: - Held Status Requests (long polling)

    /// `GET /api/status?wait=<s>&rev=<n>`: answer once the status revision passes `rev`, or after `wait`.
    /// A request without both parameters is an ordinary one and answers at once.
    struct StatusHold {
        let afterRevision: UInt64
        let wait: TimeInterval

        init?(queryItems: [URLQueryItem]?) {
            func value(_ name: String) -> String? { queryItems?.first { $0.name == name }?.value }
            guard let rawWait = value("wait").flatMap(Double.init), rawWait.isFinite, rawWait > 0,
                  let revision = value("rev").flatMap(UInt64.init) else { return nil }
            afterRevision = revision
            wait = min(rawWait, HttpServer.maxHoldSeconds)
        }
    }

    private final class HeldRequest {
        let exchange: Exchange
        let afterRevision: UInt64
        let timer: DispatchSourceTimer

        init(exchange: Exchange, afterRevision: UInt64, timer: DispatchSourceTimer) {
            self.exchange = exchange
            self.afterRevision = afterRevision
            self.timer = timer
        }
    }

    /// A held request owns no thread: it is a connection, a timer and an entry in `heldRequests`.
    /// Every way out (revision passed, timeout, peer gone, server stopped) goes through `finish`,
    /// so each request is answered or dropped exactly once and the controller's count never leaks.
    /// Its connection sits in `.processing`, so the idle timeout never cuts a wait short; it starts
    /// again once the answer is sent.
    private func holdStatusRequest(_ hold: StatusHold, _ exchange: Exchange) {
        serverQueue.async { [self] in
            // A half-dead socket must never lock a live phone out, so the oldest wait is answered to make room.
            while heldRequests.count >= HttpServer.maxHeldRequests, let oldest = heldRequests.first { release(oldest) }

            let timer = DispatchSource.makeTimerSource(queue: serverQueue)
            timer.schedule(deadline: .now() + hold.wait)
            let request = HeldRequest(exchange: exchange, afterRevision: hold.afterRevision, timer: timer)
            timer.setEventHandler { [weak self, weak request] in
                if let self, let request { self.release(request) }
            }
            heldRequests.append(request)
            controller.beginHeldClientRequest()
            timer.resume()
            // The peer may have hung up while the request was being routed.
            if exchange.client.isClosed || exchange.client.peerFinished {
                drop(request)
            } else if controller.currentStatusRevision > hold.afterRevision {
                // Registered before the check, so a change landing in between is never missed.
                release(request)
            }
        }
    }

    private func releaseAdvancedRequests() {
        let revision = controller.currentStatusRevision
        for request in heldRequests where request.afterRevision < revision { release(request) }
    }

    private func finish(_ request: HeldRequest) -> Bool {
        guard let index = heldRequests.firstIndex(where: { $0 === request }) else { return false }
        heldRequests.remove(at: index)
        request.timer.cancel()
        controller.endHeldClientRequest()
        return true
    }

    private func release(_ request: HeldRequest) {
        guard finish(request) else { return }
        request.exchange.trace.mark("released")
        requestQueue.async {
            let status = self.controller.statusDictionary(boundPort: self.boundPort)
            self.sendJSON(status: 200, reason: "OK", object: status, to: request.exchange)
        }
    }

    private func drop(_ request: HeldRequest) {
        guard finish(request) else { return }
        close(request.exchange.client)
    }

    // MARK: - Action Receipts

    /// One short line per phone action for the Mac window; continuous streams collapse to a single label.
    private static func actionReceipt(payload: [String: Any], status: [String: Any]) -> String? {
        guard let action = payload["action"] as? String else { return nil }
        switch action {
        case "quit_douyin": return "退出抖音"
        case "next": return "上滑 · 下一条"
        case "prev": return "下滑 · 上一条"
        case "play_pause": return "播放 / 暂停"
        case "like": return "点赞"
        case "comment": return "评论模式"
        case "comments_open": return "打开评论"
        case "comments_close": return "收起评论"
        case "comments_more": return "加载更多评论"
        case "comments_expand": return "展开回复"
        case "series_open": return "打开选集"
        case "series_close": return "收起选集"
        case "series_next": return "合集 · 下一集"
        case "series_select": return "切换合集分集"
        case "series_more": return "加载更多选集"
        case "favorite": return "收藏"
        case "clear_screen": return "清屏"
        case "fullscreen": return "全屏"
        case "web_fullscreen": return "网页全屏"
        case "seek_forward": return "快进"
        case "seek_backward": return "快退"
        case "speed_down": return "2.0× 倍速"
        case "speed_up": return "恢复 1.0×"
        case "scroll": return "滚动评论"
        case "launch_douyin", "start_watching": return "一键开刷"
        case "mute_toggle":
            return (status["muted"] as? Bool) == true ? "静音" : "取消静音"
        case "volume_set", "volume_step", "volume_up", "volume_down":
            if let volume = status["volume"] as? Int, (status["volumeAdjustable"] as? Bool) == true {
                return "音量 \(volume)%"
            }
            return "调节音量"
        default:
            return nil
        }
    }

    private static func sleepReceipt(payload: [String: Any], status: [String: Any]) -> String? {
        switch payload["mode"] as? String {
        case "timer":
            let totalSec = status["sleepTimerTotalSec"] as? Int ?? 0
            return "定时 \(max(1, totalSec / 60)) 分"
        case "cancel":
            return "取消定时"
        case "now":
            return "锁屏关屏"
        default:
            return nil
        }
    }

    private func extractToken(headers: [String: String], queryItems: [URLQueryItem]?) -> String? {
        if let headerToken = headers["x-auth-token"], !headerToken.isEmpty {
            return headerToken
        }
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        if let items = queryItems {
            for item in items where item.name == "t" || item.name == "token" {
                if let val = item.value, !val.isEmpty {
                    return val
                }
            }
        }
        return nil
    }

    private func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = parsed as? [String: Any] else {
            return nil
        }
        return dict
    }

    // MARK: - Static Files

    private func serveStatic(path: String, headOnly: Bool, to exchange: Exchange) {
        let normalized = path == "/" ? "index.html" : String(path.drop(while: { $0 == "/" }))
        if normalized.isEmpty || normalized.contains("..") || normalized.contains("/") || normalized.contains("\\") {
            sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "Not Found"], to: exchange)
            return
        }

        guard let fileURL = locateWebFile(named: normalized),
              let data = try? Data(contentsOf: fileURL) else {
            if normalized == "index.html" {
                let message = """
                <!doctype html><meta charset="utf-8"><title>躺刷</title>
                <body style="background:#0F0F12;color:#EDEBE8;font-family:system-ui;padding:32px">
                <h3>前端资源未就绪</h3><p>未找到 Resources/web/index.html，请确认 web/ 已打入应用包。</p></body>
                """
                let body = headOnly ? Data() : Data(message.utf8)
                sendResponse(status: 503, reason: "Service Unavailable", contentType: "text/html; charset=utf-8", body: body, to: exchange)
            } else {
                sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "Not Found"], to: exchange)
            }
            return
        }

        let mime = mimeType(for: normalized)
        sendResponse(status: 200, reason: "OK", contentType: mime, body: headOnly ? Data() : data, contentLengthOverride: data.count, to: exchange)
    }

    private func locateWebFile(named filename: String) -> URL? {
        let fm = FileManager.default
        if let bundleWeb = Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true) {
            let candidate = bundleWeb.appendingPathComponent(filename, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let devWeb = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("web", isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
        if fm.fileExists(atPath: devWeb.path) {
            return devWeb
        }
        return nil
    }

    private func mimeType(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "svg": return "image/svg+xml; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Response Writer

    private func sendJSON(status: Int, reason: String, object: [String: Any], to exchange: Exchange) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        sendResponse(status: status, reason: reason, contentType: "application/json; charset=utf-8", body: data, to: exchange)
    }

    /// Every answer leaves through here as one write, framed by Content-Length so the connection can carry the next request.
    private func sendResponse(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        contentLengthOverride: Int? = nil,
        to exchange: Exchange
    ) {
        let contentLength = contentLengthOverride ?? body.count
        var headerText = "HTTP/1.1 \(status) \(reason)\r\n"
        headerText += "Content-Type: \(contentType)\r\n"
        headerText += "Content-Length: \(contentLength)\r\n"
        if exchange.keepAlive {
            headerText += "Connection: keep-alive\r\n"
            headerText += "Keep-Alive: timeout=\(Int(HttpServer.idleTimeout))\r\n"
        } else {
            headerText += "Connection: close\r\n"
        }
        headerText += "Cache-Control: no-store\r\n"
        headerText += "Access-Control-Allow-Origin: *\r\n"
        headerText += "Access-Control-Allow-Headers: Content-Type, X-Auth-Token, Authorization\r\n"
        headerText += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        headerText += "\r\n"

        var payload = Data(headerText.utf8)
        if !exchange.isHead {
            payload.append(body)
        }

        // The completion runs on serverQueue, the connection's queue.
        exchange.client.connection.send(content: payload, completion: .contentProcessed { [self] error in
            exchange.trace.finish(status: status)
            responseSent(exchange, error: error)
        })
    }
}
