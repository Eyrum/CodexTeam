import Foundation
import Security
import CryptoKit

protocol DeviceKeyStore: Sendable {
    func load() async throws -> Data
    func save(_ key: Data) async throws
    func remove() async throws
}

actor DeviceKeychain: DeviceKeyStore {
    let account: String

    init(member: Int = 1) {
        // Member 1 keeps the original account, including on upgrade.
        account = member == 1 ? "paired-mac" : "paired-mac-\(member)"
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.codexteam.mac.device-trust.v1",
         kSecAttrAccount as String: account]
    }

    func load() throws -> Data {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw Problem("尚未保存可信设备，请先通过邀请配对") }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw Problem("无法读取本机钥匙串中的设备密钥")
        }
        return data
    }

    func save(_ key: Data) throws {
        guard key.count == 32 else { throw Problem("设备密钥无效") }
        var entry = query
        entry[kSecValueData as String] = key
        entry[kSecAttrLabel as String] = "Codex Team 可信设备"
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem { throw Problem("本机已保存可信设备。更换前请先撤销原信任") }
        guard status == errSecSuccess else { throw Problem("无法写入本机钥匙串") }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Problem("钥匙串删除失败，信任尚未撤销")
        }
    }
}

struct TrustCandidate {
    let key: Data
    let code: String

    init(local: Curve25519.KeyAgreement.PrivateKey, remote: Data, salt: Data) throws {
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
        let secret = try local.sharedSecretFromKeyAgreement(with: other)
        let derived = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("CodexTeam/device-trust/v1".utf8), outputByteCount: 32)
        key = derived.withUnsafeBytes { Data($0) }
        code = SHA256.hash(data: key).prefix(8).map { String(format: "%02X", $0) }.joined()
    }
}
