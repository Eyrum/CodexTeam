import Foundation
import Network

@MainActor func runTrustedDiscoveryTests() throws {
    let key = Data(repeating: 7, count: 32)
    let discovery = TrustedDiscovery()
    var events: [NWEndpoint?] = []
    let id = discovery.begin(key: key) { events.append($0) }
    func service(_ name: String, domain: String = "local.") -> NWEndpoint {
        .service(name: name, type: "_codexteam._tcp", domain: domain, interface: nil)
    }
    let name = DiscoveryLabel.make(at: 100, key: key)
    precondition(name.utf8.count <= 63 && name != DiscoveryLabel.make(at: 100, key: key))
    let first = service(name)
    let second = service(DiscoveryLabel.make(at: 130, key: key))
    let forged = service(String(name.dropLast()) + (name.last == "0" ? "1" : "0"))
    discovery.receive([forged, service(name, domain: "example."), second,
                       service(DiscoveryLabel.make(at: 40, key: key)),
                       service(DiscoveryLabel.make(at: 100, key: Data([1])))], session: id, at: 100)
    precondition(events == [nil])
    discovery.receive([first], session: id, at: 100)
    discovery.receive([first], session: id, at: 101)
    discovery.receive([first, second], session: id, at: 130)
    discovery.receive([first], session: id, at: 131)
    discovery.receive([], session: id, at: 132)
    precondition(events == [nil, first, second, first, nil])
    discovery.receive([second], session: id, at: 133)
    discovery.refresh(at: 190)
    precondition(events == [nil, first, second, first, nil, second, nil])
    discovery.stop()
    discovery.receive([second], session: id, at: 134)
    precondition(events.count == 7)
    events.removeAll()
    let next = discovery.begin(key: key) { events.append($0) }
    discovery.receive([first], session: id, at: 135)
    discovery.receive([second], session: next, at: 135)
    precondition(events == [nil, second])
    var failures = 0
    discovery.finishBrowsing(session:id) { failures += 1 }
    discovery.receive([], session:next, at:136)
    precondition(failures == 0 && events == [nil, second, nil])
    discovery.finishBrowsing(session:next) { failures += 1 }
    discovery.finishBrowsing(session:next) { failures += 1 }
    discovery.receive([second], session:next, at:137)
    precondition(failures == 1 && events == [nil, second, nil])
    discovery.stop()
}
