import Foundation

/// Losslessly journals both Desktop credential locations, including absent files.
public struct CredentialSnapshot: Equatable {
    public static let maximumItemSize = 128 * 1024
    private static let prefix = Data("agy-switcher-credential-snapshot-v1\n".utf8)
    private static let keyringPrefix = Data("go-keyring-base64:".utf8)

    public let keychain: Data?
    public let fallback: Data?

    public init(keychain: Data?, fallback: Data?) {
        self.keychain = keychain
        self.fallback = fallback
    }

    /// Legacy values describe one credential mirrored into both Desktop stores.
    public init(_ data: Data) throws {
        if Self.isSnapshot(data) {
            guard data.count <= 4 * Self.maximumItemSize,
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data.dropFirst(Self.prefix.count)) else {
                throw Self.invalid
            }
            self.init(keychain: envelope.keychain, fallback: envelope.fallback)
            // Reject ambiguous or noncanonical envelopes before any live mutation.
            guard try encoded() == data else { throw Self.invalid }
        } else {
            try Self.checkSize(data)
            self.init(keychain: data, fallback: try Self.keychainJSON(data))
        }
    }

    public func encoded() throws -> Data? {
        if let keychain { try Self.checkSize(keychain) }
        if let fallback { try Self.checkSize(fallback) }
        guard keychain != nil || fallback != nil else { return nil }
        // The compact representation keeps old Vault values byte-for-byte verifiable.
        if let keychain, !keychain.starts(with: Self.prefix),
           let json = try? Self.keychainJSON(keychain), fallback == json,
           (try? Self.hasToken(keychain)) == true {
            return keychain
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.prefix + (try encoder.encode(Envelope(keychain: keychain, fallback: fallback)))
    }

    /// Desktop 2.37 can keep metadata in Keychain while the file owns the token.
    public func activeCredential() throws -> Data? {
        if let keychain, try Self.hasToken(keychain) { return keychain }
        if let fallback, try Self.hasToken(fallback) { return fallback }
        return nil
    }

    public static func isSnapshot(_ data: Data) -> Bool {
        data.starts(with: prefix)
    }

    public static func keychainJSON(_ data: Data) throws -> Data {
        try checkSize(data)
        guard data.starts(with: keyringPrefix) else { return data }
        guard let json = Data(base64Encoded: data.dropFirst(keyringPrefix.count)) else {
            throw invalid
        }
        return json
    }

    private static func checkSize(_ data: Data) throws {
        guard data.count <= maximumItemSize else { throw invalid }
    }

    private static func hasToken(_ data: Data) throws -> Bool {
        let json = try keychainJSON(data)
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw invalid
        }
        return root["token"] != nil && !(root["token"] is NSNull)
    }

    private struct Envelope: Codable {
        let keychain: Data?
        let fallback: Data?
    }

    private static let invalid = SwitcherError.message("登录凭据快照损坏或版本不兼容，已停止操作并保留原数据。")
}
