import Foundation
#if os(macOS)
import Security
#endif
import AgyCore

#if os(macOS)
/// Uses Security.framework directly: credentials never appear in argv, logs or files.
public final class KeychainItem: CredentialStore {
    private let service: String
    private let account: String
    public init(service: String, account: String) { self.service = service; self.account = account }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    public func read() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data else { throw SwitcherError.message("钥匙串返回了无法识别的登录数据。") }
        return data
    }

    public func write(_ value: Data?) throws {
        guard let value else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try Self.check(status) }
            return
        }
        // Data updates reset the partition ACL to this process's signing identity.
        // Shared Antigravity credentials use SystemKeychainItem instead.
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = value
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(attributes as CFDictionary, nil)
            if added == errSecDuplicateItem {
                try Self.check(SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary))
            } else { try Self.check(added) }
        } else { try Self.check(status) }
    }

    static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        switch status {
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            throw SwitcherError.message("无法访问系统钥匙串。请解锁钥匙串，并允许 agy-switcher 或系统工具 security 访问对应条目。（\(status)）")
        default:
            throw SwitcherError.message("钥匙串操作失败（\(status)），原始数据与恢复点会予以保留。")
        }
    }
}
#endif

public final class KeychainVault: VaultStore {
    private let item: CredentialStore
    public init(item: CredentialStore) {
        self.item = item
    }
    #if os(macOS)
    public convenience init() {
        self.init(item: KeychainItem(service: "com.parsifalc.agy-switcher", account: "vault-v1"))
    }
    #endif
    public func load() throws -> Vault {
        guard let bytes = try item.read() else { return Vault() }
        guard let vault = try? JSONDecoder().decode(Vault.self, from: bytes) else {
            throw SwitcherError.message("无法读取账号库。已保留原数据，请勿删除本机账号库中的恢复点。")
        }
        return try vault.validated()
    }
    public func save(_ vault: Vault) throws {
        _ = try vault.validated()
        let bytes = try JSONEncoder().encode(vault)
        guard bytes.count <= 2 * 1024 * 1024 else { throw SwitcherError.message("账号库过大，已取消保存。") }
        try item.write(bytes)
    }
}
