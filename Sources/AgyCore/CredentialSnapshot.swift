import Foundation

/// Losslessly journals both legacy and Unified Session Desktop credential locations,
/// including absent files and the unified session marker.
public struct CredentialSnapshot: Equatable {
    public static let maximumItemSize = 128 * 1024
    private static let prefix = Data("agy-switcher-credential-snapshot-v1\n".utf8)
    private static let keyringPrefix = Data("go-keyring-base64:".utf8)

    public let keychain: Data?
    public let fallback: Data?
    public let unifiedKeychain: Data?
    public let unifiedFallback: Data?
    public let unifiedSession: Data?

    public init(
        keychain: Data?,
        fallback: Data?,
        unifiedKeychain: Data? = nil,
        unifiedFallback: Data? = nil,
        unifiedSession: Data? = nil
    ) {
        self.keychain = keychain
        self.fallback = fallback
        self.unifiedKeychain = unifiedKeychain
        self.unifiedFallback = unifiedFallback
        self.unifiedSession = unifiedSession
    }

    /// Legacy values describe one credential mirrored into both legacy Desktop stores.
    public init(_ data: Data) throws {
        if Self.isSnapshot(data) {
            guard data.count <= 8 * Self.maximumItemSize,
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data.dropFirst(Self.prefix.count)) else {
                throw Self.invalid
            }
            self.init(
                keychain: envelope.keychain,
                fallback: envelope.fallback,
                unifiedKeychain: envelope.unifiedKeychain,
                unifiedFallback: envelope.unifiedFallback,
                unifiedSession: envelope.unifiedSession
            )
            // Reject ambiguous or noncanonical envelopes before any live mutation.
            guard try encoded() == data else { throw Self.invalid }
        } else {
            try Self.checkSize(data)
            self.init(keychain: data, fallback: try Self.keychainJSON(data))
        }
    }

    /// Antigravity Desktop 2.43+ routes slotted token storage to the unified slot
    /// whenever ~/.gemini/antigravity-unified-session is present.
    public var isUnifiedSession: Bool {
        unifiedSession != nil
    }

    public var activeKeychain: Data? {
        isUnifiedSession ? unifiedKeychain : keychain
    }

    public var activeFallback: Data? {
        isUnifiedSession ? unifiedFallback : fallback
    }

    public func encoded() throws -> Data? {
        if let keychain { try Self.checkSize(keychain) }
        if let fallback { try Self.checkSize(fallback) }
        if let unifiedKeychain { try Self.checkSize(unifiedKeychain) }
        if let unifiedFallback { try Self.checkSize(unifiedFallback) }
        if let unifiedSession { try Self.checkSize(unifiedSession) }
        guard keychain != nil || fallback != nil || unifiedKeychain != nil || unifiedFallback != nil || unifiedSession != nil else {
            return nil
        }
        // The compact representation keeps old Vault values byte-for-byte verifiable.
        if unifiedKeychain == nil, unifiedFallback == nil, unifiedSession == nil,
           let keychain, !keychain.starts(with: Self.prefix),
           let json = try? Self.keychainJSON(keychain), fallback == json,
           (try? Self.hasToken(keychain)) == true {
            return keychain
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.prefix + (try encoder.encode(Envelope(
            keychain: keychain,
            fallback: fallback,
            unifiedKeychain: unifiedKeychain,
            unifiedFallback: unifiedFallback,
            unifiedSession: unifiedSession
        )))
    }

    /// Keeps only the active slot when persisting a saved account so stale credentials
    /// from the inactive slot are not carried into future switches or exports.
    public func activeSlotOnly() -> CredentialSnapshot {
        if isUnifiedSession {
            return CredentialSnapshot(
                keychain: nil,
                fallback: nil,
                unifiedKeychain: unifiedKeychain,
                unifiedFallback: unifiedFallback,
                unifiedSession: unifiedSession
            )
        }
        return CredentialSnapshot(keychain: keychain, fallback: fallback)
    }

    public static func normalizedAccountCredential(_ raw: Data) throws -> Data {
        let normalized = try CredentialSnapshot(raw).activeSlotOnly()
        guard let encoded = try normalized.encoded() else { throw invalid }
        return encoded
    }

    /// Desktop 2.37+ can keep metadata in Keychain while the file owns the token.
    /// When the unified session marker exists, Desktop reads the unified slot instead.
    public func activeCredential() throws -> Data? {
        if let primary = activeKeychain, try Self.hasToken(primary) { return primary }
        if let file = activeFallback, try Self.hasToken(file) { return file }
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
        let unifiedKeychain: Data?
        let unifiedFallback: Data?
        let unifiedSession: Data?
    }

    private static let invalid = SwitcherError.message("登录凭据快照损坏或版本不兼容，已停止操作并保留原数据。")
}
