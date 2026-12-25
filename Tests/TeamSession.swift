import Foundation

// Only phase names go into a receipt. Keep the initial comparisons separate
// from Peer.checkpoints, whose values can change as new messages arrive.
final class TeamSession {
    enum Phase: String, Codable, CaseIterable {
        case progress, acceptance

        func member(count: Int) -> Int {
            self == .progress || count == 2 ? 1 : 3
        }

        static func expected(count: Int, slot: Int) -> [Phase] {
            allCases.filter { slot == 0 || slot == $0.member(count:count) }
        }
    }

    let nonce: Data
    let distinctBoots: Int
    private let count: Int
    private let slot: Int
    private let local: String
    private let remotes: [Int:String]
    private(set) var verified = [Phase]()

    // Slot zero is the coordinator. Members see only their own connection.
    init(count: Int, slot: Int, lan: Bool, nonce: Data, local: String, remotes: [Int:String]) throws {
        guard (2...4).contains(count), (0...count).contains(slot), nonce.count == 32,
              Set(remotes.keys) == (slot == 0 ? Set(1...count) : [0])
        else { throw Problem("启动会话核对缺少成员或本轮核对值") }
        let tags = [local] + remotes.values
        guard tags.allSatisfy({ tag in
            guard let bytes = Data(base64Encoded:tag) else { return false }
            return bytes.count == 32 && bytes.base64EncodedString() == tag
        }) else { throw Problem("启动会话核对值格式不符") }
        distinctBoots = Set(tags).count
        guard distinctBoots == (lan ? tags.count : 1) else { throw Problem("启动会话数量不符，请核对演练模式和设备") }
        self.count = count
        self.slot = slot
        self.nonce = nonce
        self.local = local
        self.remotes = remotes
    }

    func confirm(_ phase: Phase, peer: Int, local: String, remote: String?) throws {
        let next = Phase.expected(count:count,slot:slot).dropFirst(verified.count).first
        guard next == phase, peer == (slot == 0 ? phase.member(count:count) : 0),
              local == self.local, let remote, remote == remotes[peer]
        else { throw Problem("重连后启动会话、成员或复核阶段不符") }
        verified.append(phase)
    }
}
