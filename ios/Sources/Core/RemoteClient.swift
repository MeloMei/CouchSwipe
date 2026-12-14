import Foundation

struct RemoteConnection: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int
    let token: String

    init?(scheme: String, host: String, port: Int, token: String) {
        guard ["http", "https"].contains(scheme), PairingPayload.isDirectHost(host),
              (1...65535).contains(port), PairingPayload.isValidToken(token) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
        self.token = token
    }
}

struct ActionReceipt: Decodable, Sendable {
    let ok: Bool
    let status: RemoteStatus?
    let pending: Bool?
    let error: String?
    let receipt: String?
    let comments: DouyinCommentsSnapshot?
    let series: DouyinSeriesSnapshot?
}

enum RemoteError: LocalizedError {
    case notPaired, unauthorized, invalidResponse, timeout, offline, rejected(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: "请先与 Mac 配对"
        case .unauthorized: PairError.unauthorized.errorDescription
        case .invalidResponse: "Mac 返回的数据不完整，请重试"
        case .timeout: "等待 Mac 响应超时，尚未确认操作结果"
        case .offline: PairError.unreachable.errorDescription
        case .rejected(let reason): reason
        }
    }
}

// Never forward the pairing header to an HTTP redirect destination.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor RemoteClient {
    private let session: URLSession
    private let redirects = NoRedirects()
    private let decoder = JSONDecoder()

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func status(_ connection: RemoteConnection) async throws -> RemoteStatus {
        let status: RemoteStatus = try await request(connection, path: "/api/status", timeout: 3)
        guard status.isValid else { throw RemoteError.invalidResponse }
        return status
    }

    func request<Response: Decodable & Sendable>(
        _ connection: RemoteConnection, path: String, body: Data? = nil, timeout: TimeInterval
    ) async throws -> Response {
        var components = URLComponents()
        components.scheme = connection.scheme
        components.host = connection.host.contains(":") ? "[\(connection.host)]" : connection.host
        components.port = connection.port
        components.path = path
        guard let url = components.url else { throw RemoteError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(connection.token, forHTTPHeaderField: "X-Auth-Token")
        request.httpShouldHandleCookies = false
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: redirects)
            guard let http = response as? HTTPURLResponse else { throw RemoteError.invalidResponse }
            if http.statusCode == 401 { throw RemoteError.unauthorized }
            guard http.statusCode == 200 else { throw RemoteError.invalidResponse }
            return try decoder.decode(Response.self, from: data)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? RemoteError.timeout : RemoteError.offline
        } catch is DecodingError {
            throw RemoteError.invalidResponse
        }
    }
}
