import Foundation

// In-memory trust for tests only. Never open the user's Keychain.
actor TestKeyStore: DeviceKeyStore {
    private var key: Data?
    init(key: Data? = nil) { self.key = key }
    func load() throws -> Data {
        guard let key else { throw Problem("missing") }
        return key
    }
    func save(_ value: Data) throws {
        guard key == nil else { throw Problem("duplicate") }
        key = value
    }
    func remove() { key = nil }
}
