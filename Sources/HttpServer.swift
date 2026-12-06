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

    private static let maxBodyBytes = 65_536
    private static let maxHeaderBytes = 16_384
    private static let maxTotalBytes = 73_728

    init(configStore: ConfigStore, controller: DouyinController, enableBonjour: Bool = true) {
        self.configStore = configStore
        self.controller = controller
        self.enableBonjour = enableBonjour
    }

    @discardableResult
    func start(port: Int, timeoutSec: TimeInterval = 5.0) throws -> Int {
        let params = NWParameters.tcp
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
            self?.handleConnection(connection)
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
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    // MARK: - Connection Framing

    private final class ConnectionContext {
        let connection: NWConnection
        var buffer = Data()
        var headerEndIndex: Int?
        var expectedBodyLength: Int?
        var finished = false
        let timeoutTimer: DispatchSourceTimer

        init(connection: NWConnection, queue: DispatchQueue, onTimeout: @escaping () -> Void) {
            self.connection = connection
            self.timeoutTimer = DispatchSource.makeTimerSource(queue: queue)
            self.timeoutTimer.schedule(deadline: .now() + .seconds(5))
            self.timeoutTimer.setEventHandler(handler: onTimeout)
            self.timeoutTimer.resume()
        }

        func cancelTimer() {
            timeoutTimer.cancel()
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        let context = ConnectionContext(connection: connection, queue: serverQueue) { [weak self] in
            self?.closeOnTimeout(connection)
        }

        connection.stateUpdateHandler = { state in
            if case .failed = state {
                context.cancelTimer()
                context.finished = true
            } else if case .cancelled = state {
                context.cancelTimer()
                context.finished = true
            }
        }

        connection.start(queue: serverQueue)
        receiveNextChunk(context: context)
    }

    private func closeOnTimeout(_ connection: NWConnection) {
        connection.cancel()
    }

    private func receiveNextChunk(context: ConnectionContext) {
        guard !context.finished else { return }

        context.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self = self, !context.finished else { return }

            if let data = data, !data.isEmpty {
                context.buffer.append(data)
                if context.buffer.count > HttpServer.maxTotalBytes {
                    context.finished = true
                    context.cancelTimer()
                    self.sendJSON(status: 413, reason: "Payload Too Large", object: ["ok": false, "error": "请求体超过 64KB 限制"], on: context.connection)
                    return
                }
            }

            if context.headerEndIndex == nil {
                if let sepRange = context.buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let headerLen = sepRange.lowerBound
                    if headerLen > HttpServer.maxHeaderBytes {
                        context.finished = true
                        context.cancelTimer()
                        self.sendJSON(status: 431, reason: "Request Header Fields Too Large", object: ["ok": false, "error": "请求头过长"], on: context.connection)
                        return
                    }
                    context.headerEndIndex = sepRange.upperBound
                    let headerData = context.buffer.subdata(in: 0..<headerLen)
                    guard let parsedLen = self.parseContentLength(headerData: headerData) else {
                        context.finished = true
                        context.cancelTimer()
                        self.sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "无效的 Content-Length"], on: context.connection)
                        return
                    }
                    if parsedLen > HttpServer.maxBodyBytes {
                        context.finished = true
                        context.cancelTimer()
                        self.sendJSON(status: 413, reason: "Payload Too Large", object: ["ok": false, "error": "请求体超过 64KB 限制"], on: context.connection)
                        return
                    }
                    context.expectedBodyLength = parsedLen
                } else if context.buffer.count > HttpServer.maxHeaderBytes {
                    context.finished = true
                    context.cancelTimer()
                    self.sendJSON(status: 431, reason: "Request Header Fields Too Large", object: ["ok": false, "error": "请求头过长"], on: context.connection)
                    return
                }
            }

            if let headerEnd = context.headerEndIndex, let bodyLen = context.expectedBodyLength {
                let totalNeeded = headerEnd + bodyLen
                if context.buffer.count >= totalNeeded {
                    context.finished = true
                    context.cancelTimer()
                    let rawRequest = context.buffer.subdata(in: 0..<totalNeeded)
                    let connection = context.connection
                    self.requestQueue.async {
                        self.dispatchRawRequest(rawRequest, headerEnd: headerEnd, on: connection)
                    }
                    return
                }
            }

            if isComplete || error != nil {
                context.finished = true
                context.cancelTimer()
                if let headerEnd = context.headerEndIndex, (context.expectedBodyLength ?? 0) == 0 {
                    let rawRequest = context.buffer.subdata(in: 0..<headerEnd)
                    let connection = context.connection
                    self.requestQueue.async {
                        self.dispatchRawRequest(rawRequest, headerEnd: headerEnd, on: connection)
                    }
                } else {
                    context.connection.cancel()
                }
                return
            }

            self.receiveNextChunk(context: context)
        }
    }

    private func parseContentLength(headerData: Data) -> Int? {
        guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "content-length" {
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard let num = Int(val), num >= 0 else { return nil }
                return num
            }
        }
        return 0
    }

    // MARK: - HTTP Parsing & Routing

    private func dispatchRawRequest(_ raw: Data, headerEnd: Int, on connection: NWConnection) {
        let headerData = raw.subdata(in: 0..<(headerEnd - 4))
        let bodyData = raw.subdata(in: headerEnd..<raw.count)

        guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "无法解析请求头"], on: connection)
            return
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "空请求"], on: connection)
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "请求行格式错误"], on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        if method == "OPTIONS" {
            sendResponse(status: 204, reason: "No Content", contentType: "text/plain; charset=utf-8", body: Data(), on: connection)
            return
        }

        let urlComponents = URLComponents(string: "http://localhost" + rawTarget)
        let path = urlComponents?.path ?? rawTarget.components(separatedBy: "?").first ?? "/"

        if path.hasPrefix("/api/") {
            let token = extractToken(headers: headers, queryItems: urlComponents?.queryItems)
            guard configStore.verifyToken(token) else {
                sendJSON(status: 401, reason: "Unauthorized", object: ["ok": false, "error": "unauthorized"], on: connection)
                return
            }

            switch (method, path) {
            case ("GET", "/api/status"):
                let status = controller.statusDictionary(boundPort: boundPort)
                sendJSON(status: 200, reason: "OK", object: status, on: connection)

            case ("POST", "/api/action"):
                guard let payload = parseJSONObject(bodyData) else {
                    sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "请求体必须是合法 JSON 对象"], on: connection)
                    return
                }
                let outcome = controller.handleAction(payload: payload)
                var response: [String: Any] = [
                    "ok": outcome.ok,
                    "status": controller.statusDictionary(boundPort: boundPort)
                ]
                if let err = outcome.error {
                    response["error"] = err
                }
                sendJSON(status: 200, reason: "OK", object: response, on: connection)

            case ("POST", "/api/sleep"):
                guard let payload = parseJSONObject(bodyData) else {
                    sendJSON(status: 400, reason: "Bad Request", object: ["ok": false, "error": "请求体必须是合法 JSON 对象"], on: connection)
                    return
                }
                let outcome = controller.handleSleep(payload: payload)
                var response: [String: Any] = [
                    "ok": outcome.ok,
                    "status": controller.statusDictionary(boundPort: boundPort)
                ]
                if let err = outcome.error {
                    response["error"] = err
                }
                sendJSON(status: 200, reason: "OK", object: response, on: connection)

            default:
                sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "未知接口"], on: connection)
            }
            return
        }

        guard method == "GET" || method == "HEAD" else {
            sendJSON(status: 405, reason: "Method Not Allowed", object: ["ok": false, "error": "Method Not Allowed"], on: connection)
            return
        }

        serveStatic(path: path, headOnly: method == "HEAD", on: connection)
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

    private func serveStatic(path: String, headOnly: Bool, on connection: NWConnection) {
        let normalized = path == "/" ? "index.html" : String(path.drop(while: { $0 == "/" }))
        if normalized.isEmpty || normalized.contains("..") || normalized.contains("/") || normalized.contains("\\") {
            sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "Not Found"], on: connection)
            return
        }

        guard let fileURL = locateWebFile(named: normalized),
              let data = try? Data(contentsOf: fileURL) else {
            if normalized == "index.html" {
                let message = """
                <!doctype html><meta charset="utf-8"><title>躺刷</title>
                <body style="background:#000;color:#ccc;font-family:system-ui;padding:32px">
                <h3>前端资源未就绪</h3><p>未找到 Resources/web/index.html，请确认 web/ 已打入应用包。</p></body>
                """
                let body = headOnly ? Data() : Data(message.utf8)
                sendResponse(status: 503, reason: "Service Unavailable", contentType: "text/html; charset=utf-8", body: body, on: connection)
            } else {
                sendJSON(status: 404, reason: "Not Found", object: ["ok": false, "error": "Not Found"], on: connection)
            }
            return
        }

        let mime = mimeType(for: normalized)
        sendResponse(status: 200, reason: "OK", contentType: mime, body: headOnly ? Data() : data, contentLengthOverride: data.count, on: connection)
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

    private func sendJSON(status: Int, reason: String, object: [String: Any], on connection: NWConnection) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        sendResponse(status: status, reason: reason, contentType: "application/json; charset=utf-8", body: data, on: connection)
    }

    private func sendResponse(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        contentLengthOverride: Int? = nil,
        on connection: NWConnection
    ) {
        let contentLength = contentLengthOverride ?? body.count
        var headerText = "HTTP/1.1 \(status) \(reason)\r\n"
        headerText += "Content-Type: \(contentType)\r\n"
        headerText += "Content-Length: \(contentLength)\r\n"
        headerText += "Connection: close\r\n"
        headerText += "Cache-Control: no-store\r\n"
        headerText += "Access-Control-Allow-Origin: *\r\n"
        headerText += "Access-Control-Allow-Headers: Content-Type, X-Auth-Token, Authorization\r\n"
        headerText += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        headerText += "\r\n"

        var payload = Data(headerText.utf8)
        payload.append(body)

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
