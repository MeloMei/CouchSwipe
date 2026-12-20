import Foundation
import Network

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

actor RemoteClient {
    static let shared = RemoteClient()
    private let decoder = JSONDecoder()
    /// One session for every request, so URLSession's pool reuses the Mac's keep-alive connections.
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    func status(_ connection: RemoteConnection) async throws -> RemoteStatus {
        let status: RemoteStatus = try await request(connection, path: "/api/status", timeout: 3)
        guard status.isValid else { throw RemoteError.invalidResponse }
        return status
    }

    func request<Response: Decodable & Sendable>(
        _ connection: RemoteConnection, path: String, body: Data? = nil, timeout: TimeInterval
    ) async throws -> Response {
        guard var comp = URLComponents(string: path), comp.scheme == nil, comp.host == nil else { throw RemoteError.invalidResponse }
        (comp.scheme, comp.port) = (connection.scheme, connection.port)
        comp.host = connection.host.contains(":") ? "[\(connection.host)]" : connection.host
        var items = comp.queryItems ?? []
        if !items.contains(where: { $0.name == "t" || $0.name == "token" }) { items.append(URLQueryItem(name: "t", value: connection.token)) }
        comp.queryItems = items
        guard let url = comp.url else { throw RemoteError.invalidResponse }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(connection.token, forHTTPHeaderField: "X-Auth-Token")
        req.httpShouldHandleCookies = false
        if let body {
            (req.httpMethod, req.httpBody) = ("POST", body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { throw RemoteError.invalidResponse }
            if http.statusCode == 401 { throw RemoteError.unauthorized }
            guard http.statusCode == 200 else { throw RemoteError.invalidResponse }
            return try decoder.decode(Response.self, from: data)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? RemoteError.timeout : RemoteError.offline
        } catch is DecodingError { throw RemoteError.invalidResponse }
    }
}

@MainActor
final class BonjourBrowser {
    var onEndpoint: (@MainActor (Endpoint?) -> Void)?
    private var browser: NWBrowser?, retry: Task<Void, Never>?
    private var services: Set<NWEndpoint> = [], resolving: [NWEndpoint: NWConnection] = [:], resolved: [NWEndpoint: Endpoint] = [:]
    /// Sticks to one Mac until it disappears; every change reports the endpoint exactly once.
    private var selected: NWEndpoint? {
        didSet { if selected != oldValue { onEndpoint?(selected.flatMap { resolved[$0] }) } }
    }

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_http._tcp", domain: "local."), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            let matches = results.compactMap { res -> NWEndpoint? in
                guard case .service(let name, _, _, _) = res.endpoint,
                      name.localizedCaseInsensitiveContains("CouchSwipe") || name.contains("躺刷") else { return nil }
                return res.endpoint
            }
            Task { @MainActor in if let self, self.browser === b { self.update(Set(matches)) } }
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, self.browser === b else { return }
                self.stop()
                self.scheduleRetry()
            }
        }
        b.start(queue: .main)
    }

    func stop() {
        retry?.cancel()
        browser?.cancel()
        (retry, browser) = (nil, nil)
        update([])
    }
    func restart() {
        stop()
        start()
    }

    private func update(_ endpoints: Set<NWEndpoint>) {
        for ep in services.subtracting(endpoints) {
            resolving.removeValue(forKey: ep)?.cancel()
            resolved[ep] = nil
        }
        services = endpoints
        if let selected, !services.contains(selected) { self.selected = nil }
        for svc in services where resolving[svc] == nil && resolved[svc] == nil { resolve(svc) }
        if selected == nil { selected = resolved.keys.first }
    }

    private func resolve(_ svc: NWEndpoint) {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let conn = NWConnection(to: svc, using: params)
        resolving[svc] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            switch state {
            case .ready, .failed, .cancelled: if let conn { Task { @MainActor in self?.finish(svc, conn) } }
            default: break
            }
        }
        conn.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak conn] in if let conn { self?.finish(svc, conn) } }
    }

    private func finish(_ svc: NWEndpoint, _ conn: NWConnection) {
        guard resolving[svc] === conn else { return }
        resolving[svc] = nil
        defer { conn.cancel() }
        guard case .ready = conn.state,
              case .hostPort(.ipv4(let addr), let port) = conn.currentPath?.remoteEndpoint, port.rawValue > 0 else { return scheduleRetry() }
        let host = addr.rawValue.map(String.init).joined(separator: ".")
        guard PairingPayload.isLANIPv4(host) else { return }
        resolved[svc] = Endpoint(host: host, port: Int(port.rawValue))
        if selected == nil { selected = svc }
    }

    private func scheduleRetry() {
        guard retry == nil else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            self.start()
            self.update(self.services)
        }
    }
}
