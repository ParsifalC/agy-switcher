import Foundation
import CryptoKit

/// Keep the original bytes, including Go keyring's prefix and unknown JSON fields.
/// Access-token expiry is intentional: Desktop renews it with the saved refresh token.
public struct Credential {
    public let identity: String
    public let email: String?

    /// A signed-out snapshot may still contain Desktop metadata needed for rollback.
    public static func inspect(_ raw: Data?) throws -> Credential? {
        guard let raw else { return nil }
        if CredentialSnapshot.isSnapshot(raw), try CredentialSnapshot(raw).activeCredential() == nil {
            return nil
        }
        return try Credential(raw)
    }

    public init(_ raw: Data) throws {
        let snapshot = try CredentialSnapshot(raw)
        guard let active = try snapshot.activeCredential(), !active.isEmpty else { throw Self.invalid }
        let json = try CredentialSnapshot.keychainJSON(active)
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let token = root["token"] as? [String: Any],
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty,
              let access = token["access_token"] as? String, !access.isEmpty else { throw Self.invalid }
        let address = (root["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        email = address.flatMap { $0.isEmpty ? nil : $0 }
        if let email { identity = "email:" + email.lowercased() }
        else {
            identity = "refresh:" + SHA256.hash(data: Data(refresh.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if snapshot.keychain != nil, let fallback = snapshot.fallback, fallback != active,
           let other = try? Credential(fallback), other.identity != identity {
            throw SwitcherError.message("Antigravity 的钥匙串与回退文件包含不同账号，无法确定当前登录身份。请在 App 中确认账号后重试。")
        }
    }

    private static let invalid = SwitcherError.message("未找到可恢复的 Desktop 登录凭据。请先在 Antigravity 中登录，再保存当前账号。")
}

extension Vault {
    public func validated() throws -> Vault {
        guard version == 1, accounts.count <= 50,
              Set(accounts.map(\.id)).count == accounts.count else {
            throw SwitcherError.message("账号库版本不兼容或数据损坏，已停止操作并保留原数据。")
        }
        var identities = Set<String>()
        for account in accounts {
            let credential = try Credential(account.credential)
            guard identities.insert(credential.identity).inserted else {
                throw SwitcherError.message("账号库存在重复身份，已停止操作并保留原数据。")
            }
        }
        _ = try Credential.inspect(undo?.credential)
        _ = try Credential.inspect(pending?.original.credential)
        return self
    }
}
