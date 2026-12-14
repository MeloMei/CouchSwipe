import Foundation
import Network

@MainActor
final class BonjourBrowser {
    var onDiscovery: (@MainActor (String, Int) -> Void)?
    var onLoss: (@MainActor () -> Void)?

    private var browser: NWBrowser?
    private var services: Set<NWEndpoint> = []
    private var resolving: [NWEndpoint: NWConnection] = [:]
    private var resolved: [NWEndpoint: (host: String, port: Int)] = [:]
    private var selected: NWEndpoint?
    private var retry: Task<Void, Never>?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let matches = results.compactMap { result -> NWEndpoint? in
                guard case .service(let name, _, _, _) = result.endpoint,
                      name.localizedCaseInsensitiveContains("CouchSwipe") || name.contains("躺刷") else { return nil }
                return result.endpoint
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.update(Set(matches))
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.stop()
                self.scheduleRetry()
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        retry?.cancel()
        retry = nil
        browser?.cancel()
        browser = nil
        update([])
    }

    func restart() {
        stop()
        start()
    }

    private func update(_ endpoints: Set<NWEndpoint>) {
        for endpoint in services.subtracting(endpoints) {
            resolving.removeValue(forKey: endpoint)?.cancel()
            resolved[endpoint] = nil
        }
        services = endpoints
        if let selected, !services.contains(selected) {
            self.selected = nil
            onLoss?()
            publish()
        }
        for service in services where resolving[service] == nil && resolved[service] == nil {
            resolve(service)
        }
    }

    private func resolve(_ service: NWEndpoint) {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: service, using: parameters)
        resolving[service] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .ready, .failed, .cancelled:
                Task { @MainActor in
                    guard let connection else { return }
                    self?.finish(service, connection)
                }
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak connection] in
            guard let connection else { return }
            self?.finish(service, connection)
        }
    }

    private func finish(_ service: NWEndpoint, _ connection: NWConnection) {
        guard resolving[service] === connection else { return }
        resolving[service] = nil
        defer { connection.cancel() }
        guard case .ready = connection.state,
              case .hostPort(.ipv4(let address), let port) = connection.currentPath?.remoteEndpoint,
              port.rawValue > 0 else {
            scheduleRetry()
            return
        }
        let host = address.rawValue.map(String.init).joined(separator: ".")
        guard PairingPayload.isLANIPv4(host) else { return }
        resolved[service] = (host, Int(port.rawValue))
        publish()
    }

    private func publish() {
        guard selected == nil, let (service, address) = resolved.first else { return }
        selected = service
        onDiscovery?(address.host, address.port)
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
