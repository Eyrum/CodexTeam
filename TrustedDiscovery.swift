import Foundation
import Network
import CryptoKit

// A matching advertisement is only a hint. Peer must authenticate each connection.
enum DiscoveryLabel {
    static let type = "_codexteam._tcp"
    static let domain = "local."

    private static func tag(_ body: String, key: Data) -> String {
        let input = Data("CodexTeam/discovery/v1/local./_codexteam._tcp/\(body)".utf8)
        return HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func make(at second: Int, key: Data) -> String {
        let nonce = String(format: "%016llx", UInt64.random(in: .min ... .max))
        let body = "\(String(second, radix: 16))-\(nonce)"
        return body + "-" + tag(body, key: key)
    }

    static func issued(_ endpoint: NWEndpoint, at second: Int, key: Data) -> Int? {
        guard case let .service(name, kind, zone, _) = endpoint,
              kind == type, zone == domain, name.utf8.count <= 63 else { return nil }
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, let time = Int(parts[0], radix: 16),
              time >= 0, String(time, radix: 16) == parts[0],
              time <= second + 5, time > second - 60,
              parts[1].utf8.count == 16, parts[1].allSatisfy({ $0.isHexDigit }),
              parts[2].utf8.count == 24 else { return nil }
        let expected = tag("\(parts[0])-\(parts[1])", key: key)
        let difference = zip(expected.utf8, parts[2].utf8).reduce(UInt8(0)) {
            $0 | ($1.0 ^ $1.1)
        }
        return difference == 0 ? time : nil
    }
}

@MainActor final class TrustedDiscovery {
    private weak var listener: NWListener?
    private var browser: NWBrowser?
    private var timer: Task<Void, Never>?
    private var key = Data()
    private var session = UUID()
    private var endpoints = Set<NWEndpoint>()
    private var selected: NWEndpoint?
    private var update: (@MainActor (NWEndpoint?) -> Void)?

    init() {}

    private static var now: Int { Int(Date().timeIntervalSince1970) }

    func startHosting(on listener: NWListener, key: Data) {
        stop()
        guard !key.isEmpty else { listener.service = nil; return }
        self.listener = listener
        self.key = key
        advertise()
        timer = Task { [weak self, session] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.session == session else { return }
                self.advertise()
            }
        }
    }

    private func advertise() {
        listener?.service = NWListener.Service(name: DiscoveryLabel.make(at: Self.now, key: key),
                                               type: DiscoveryLabel.type, domain: DiscoveryLabel.domain)
    }

    func startBrowsing(key: Data, stopped: @escaping @MainActor () -> Void, update: @escaping @MainActor (NWEndpoint?) -> Void) {
        let id = begin(key: key, update: update)
        guard id == session, !key.isEmpty else { return }
        let browser = NWBrowser(for: .bonjour(type: DiscoveryLabel.type, domain: DiscoveryLabel.domain),
                                using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                self?.receive(Set(results.map(\.endpoint)), session: id, at: Self.now)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.session == id else { return }
                switch state {
                case .ready:
                    self.receive(Set(self.browser?.browseResults.map(\.endpoint) ?? []), session: id, at: Self.now)
                case .waiting:
                    self.receive([], session: id, at: Self.now)
                case .failed, .cancelled:
                    self.finishBrowsing(session:id, stopped:stopped)
                default: break
                }
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.session == id else { return }
                self.refresh(at: Self.now)
            }
        }
        browser.start(queue: .main)
    }

    // Empty results can recover on this browser. A terminal state requires
    // a new browser, and must not invalidate a later session.
    func finishBrowsing(session id: UUID, stopped: @MainActor () -> Void) {
        guard session == id, update != nil else { return }
        stop()
        stopped()
    }

    // Separate snapshot processing from Bonjour so it can also run offline.
    func begin(key: Data, update: @escaping @MainActor (NWEndpoint?) -> Void) -> UUID {
        stop()
        let id = session
        if !key.isEmpty {
            self.key = key
            self.update = update
        }
        update(nil)
        return id
    }

    func receive(_ snapshot: Set<NWEndpoint>, session id: UUID, at second: Int) {
        guard session == id, update != nil else { return }
        endpoints = snapshot
        refresh(at: second)
    }

    func refresh(at second: Int) {
        let next = endpoints.compactMap { endpoint -> (NWEndpoint, Int)? in
            DiscoveryLabel.issued(endpoint, at: second, key: key).map { (endpoint, $0) }
        }.max { ($0.1, $0.0.debugDescription) < ($1.1, $1.0.debugDescription) }?.0
        guard next != selected else { return }
        selected = next
        update?(next)
    }

    func stop() {
        session = UUID()
        timer?.cancel()
        timer = nil
        browser?.cancel()
        browser = nil
        listener?.service = nil
        listener = nil
        key = Data()
        endpoints.removeAll()
        selected = nil
        update = nil
    }
}
