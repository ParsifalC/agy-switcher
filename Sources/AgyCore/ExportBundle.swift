import Foundation
#if os(Windows)
import WinSDK
#else
import CommonCrypto
import CryptoKit
import Security
#endif

/// Cross-platform encrypted account export bundle (PBKDF2-HMAC-SHA256 + AES-256-GCM).
public enum ExportBundle {
    public static let formatVersion = "agy-switcher-export-v1"
    public static let kdfAlgorithm = "pbkdf2-hmac-sha256"
    public static let cipherAlgorithm = "aes-256-gcm"
    public static let defaultIterations = 600_000
    public static let minimumIterations = 100_000
    public static let maximumIterations = 5_000_000
    public static let minimumPassphraseLength = 8
    public static let maximumPassphraseLength = 1024
    public static let maximumBundleSize = 4 * 1024 * 1024
    public static let saltLength = 16
    public static let nonceLength = 12
    public static let tagLength = 16
    public static let keyLength = 32

    public static func validateExportPassphrase(_ passphrase: String) throws {
        guard !passphrase.contains(where: { $0.isNewline }),
              !passphrase.utf8.contains(0),
              passphrase.count >= minimumPassphraseLength,
              passphrase.count <= maximumPassphraseLength else {
            throw SwitcherError.message("加密口令长度须在 \(minimumPassphraseLength) 至 \(maximumPassphraseLength) 个字符之间，且不能包含换行符。")
        }
    }

    public static func validateImportPassphrase(_ passphrase: String) throws {
        guard !passphrase.isEmpty,
              !passphrase.contains(where: { $0.isNewline }),
              !passphrase.utf8.contains(0),
              passphrase.count <= maximumPassphraseLength else {
            throw SwitcherError.message("解密口令不能为空，长度不能超过 \(maximumPassphraseLength) 个字符，且不能包含换行符。")
        }
    }

    public static func seal(_ payload: ExportPayload, passphrase: String) throws -> Data {
        try validateExportPassphrase(passphrase)
        let salt = try randomBytes(count: saltLength)
        let nonce = try randomBytes(count: nonceLength)
        return try seal(payload, passphrase: passphrase, salt: salt, nonce: nonce, iterations: defaultIterations)
    }

    static func seal(
        _ payload: ExportPayload,
        passphrase: String,
        salt: Data,
        nonce: Data,
        iterations: Int
    ) throws -> Data {
        try validateExportPassphrase(passphrase)
        try validatePayload(payload)
        guard salt.count == saltLength, nonce.count == nonceLength,
              iterations >= minimumIterations, iterations <= maximumIterations else {
            throw SwitcherError.message("导出加密参数无效，已取消导出。")
        }

        let payloadEncoder = JSONEncoder()
        payloadEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var plaintext = Array(try payloadEncoder.encode(payload))
        defer { wipe(&plaintext) }
        guard !plaintext.isEmpty else {
            throw SwitcherError.message("导出内容为空，已取消导出。")
        }

        var key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        defer { wipe(&key) }

        let aad = additionalAuthenticatedData(iterations: iterations, salt: salt, nonce: nonce)
        let sealed = try encryptAESGCM(plaintext: plaintext, key: key, nonce: nonce, aad: aad)

        let envelope = Envelope(
            format: formatVersion,
            kdf: kdfAlgorithm,
            iterations: iterations,
            salt: salt,
            cipher: cipherAlgorithm,
            nonce: nonce,
            ciphertext: sealed.ciphertext,
            tag: sealed.tag
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(envelope)
        encoded.append(0x0a)
        guard encoded.count <= maximumBundleSize else {
            throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
        }
        return encoded
    }

    public static func open(_ data: Data, passphrase: String) throws -> ExportPayload {
        try validateImportPassphrase(passphrase)
        guard !data.isEmpty, data.count <= maximumBundleSize else {
            throw invalidFormat
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw invalidFormat
        }
        guard envelope.format == formatVersion,
              envelope.kdf == kdfAlgorithm,
              envelope.cipher == cipherAlgorithm,
              envelope.iterations >= minimumIterations,
              envelope.iterations <= maximumIterations,
              envelope.salt.count == saltLength,
              envelope.nonce.count == nonceLength,
              envelope.tag.count == tagLength,
              !envelope.ciphertext.isEmpty else {
            throw invalidFormat
        }

        var key = try deriveKey(passphrase: passphrase, salt: envelope.salt, iterations: envelope.iterations)
        defer { wipe(&key) }

        let aad = additionalAuthenticatedData(iterations: envelope.iterations, salt: envelope.salt, nonce: envelope.nonce)
        var plaintext = try decryptAESGCM(
            ciphertext: envelope.ciphertext,
            tag: envelope.tag,
            key: key,
            nonce: envelope.nonce,
            aad: aad
        )
        defer { wipe(&plaintext) }

        guard let payload = try? JSONDecoder().decode(ExportPayload.self, from: Data(plaintext)) else {
            throw invalidPayload
        }
        try validatePayload(payload)
        return payload
    }

    static func validatePayload(_ payload: ExportPayload) throws {
        guard payload.version == 1, !payload.accounts.isEmpty, payload.accounts.count <= 50 else {
            throw invalidPayload
        }
        var identities = Set<String>()
        for account in payload.accounts {
            let trimmed = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == account.name, trimmed.count <= 80,
                  !account.name.contains(where: { $0.isNewline }),
                  account.name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw invalidPayload
            }
            let credential: Credential
            do {
                credential = try Credential(account.credential)
            } catch {
                throw invalidPayload
            }
            guard identities.insert(credential.identity).inserted else {
                throw invalidPayload
            }
        }
    }

    private static func additionalAuthenticatedData(iterations: Int, salt: Data, nonce: Data) -> Data {
        var aad = Data("\(formatVersion)|\(kdfAlgorithm)|\(iterations)|\(cipherAlgorithm)|".utf8)
        aad.append(salt)
        aad.append(nonce)
        return aad
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            base.initializeMemory(as: UInt8.self, repeating: 0, count: buffer.count)
        }
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        #if os(Windows)
        let status = bytes.withUnsafeMutableBytes { buffer in
            BCryptGenRandom(
                nil,
                buffer.bindMemory(to: UCHAR.self).baseAddress,
                ULONG(count),
                ULONG(BCRYPT_USE_SYSTEM_PREFERRED_RNG)
            )
        }
        guard status >= 0 else { throw cryptoFailure }
        #else
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw cryptoFailure }
        #endif
        return Data(bytes)
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> [UInt8] {
        var passwordBytes = Array(passphrase.utf8)
        defer { wipe(&passwordBytes) }
        var derived = [UInt8](repeating: 0, count: keyLength)

        #if os(Windows)
        var algorithm: BCRYPT_ALG_HANDLE?
        let opened = "SHA256".withCString(encodedAs: UTF16.self) {
            BCryptOpenAlgorithmProvider(&algorithm, $0, nil, ULONG(BCRYPT_ALG_HANDLE_HMAC_FLAG))
        }
        guard opened >= 0, let algorithm else { throw cryptoFailure }
        defer { BCryptCloseAlgorithmProvider(algorithm, 0) }

        let saltBytes = Array(salt)
        let status = passwordBytes.withUnsafeBufferPointer { pw in
            saltBytes.withUnsafeBufferPointer { saltBuf in
                derived.withUnsafeMutableBufferPointer { out in
                    BCryptDeriveKeyPBKDF2(
                        algorithm,
                        UnsafeMutablePointer(mutating: pw.baseAddress),
                        ULONG(pw.count),
                        UnsafeMutablePointer(mutating: saltBuf.baseAddress),
                        ULONG(saltBuf.count),
                        UInt64(iterations),
                        out.baseAddress,
                        ULONG(out.count),
                        0
                    )
                }
            }
        }
        guard status >= 0 else {
            wipe(&derived)
            throw cryptoFailure
        }
        #else
        let saltBytes = Array(salt)
        let status = passwordBytes.withUnsafeBytes { pw in
            saltBytes.withUnsafeBufferPointer { saltBuf in
                derived.withUnsafeMutableBufferPointer { out in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pw.bindMemory(to: CChar.self).baseAddress,
                        pw.count,
                        saltBuf.baseAddress,
                        saltBuf.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        out.baseAddress,
                        out.count
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            wipe(&derived)
            throw cryptoFailure
        }
        #endif

        return derived
    }

    private static func encryptAESGCM(
        plaintext: [UInt8],
        key: [UInt8],
        nonce: Data,
        aad: Data
    ) throws -> (ciphertext: Data, tag: Data) {
        #if os(Windows)
        let (algorithm, keyHandle) = try openAESGCMKey(key)
        defer {
            BCryptDestroyKey(keyHandle)
            BCryptCloseAlgorithmProvider(algorithm, 0)
        }
        var nonceBytes = Array(nonce)
        var aadBytes = Array(aad)
        var tagBytes = [UInt8](repeating: 0, count: tagLength)
        var ciphertext = [UInt8](repeating: 0, count: plaintext.count)
        var written: ULONG = 0

        let status: NTSTATUS = plaintext.withUnsafeBufferPointer { pt in
            nonceBytes.withUnsafeMutableBufferPointer { nonceBuf in
                aadBytes.withUnsafeMutableBufferPointer { aadBuf in
                    tagBytes.withUnsafeMutableBufferPointer { tagBuf in
                        ciphertext.withUnsafeMutableBufferPointer { ct in
                            var authInfo = BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO()
                            authInfo.cbSize = DWORD(MemoryLayout<BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO>.size)
                            authInfo.dwInfoVersion = 1 // BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO_VERSION
                            authInfo.pbNonce = nonceBuf.baseAddress
                            authInfo.cbNonce = ULONG(nonceBuf.count)
                            authInfo.pbAuthData = aadBuf.baseAddress
                            authInfo.cbAuthData = ULONG(aadBuf.count)
                            authInfo.pbTag = tagBuf.baseAddress
                            authInfo.cbTag = ULONG(tagBuf.count)
                            return BCryptEncrypt(
                                keyHandle,
                                UnsafeMutablePointer(mutating: pt.baseAddress),
                                ULONG(pt.count),
                                &authInfo,
                                nil,
                                0,
                                ct.baseAddress,
                                ULONG(ct.count),
                                &written,
                                0
                            )
                        }
                    }
                }
            }
        }
        guard status >= 0, Int(written) == plaintext.count else { throw cryptoFailure }
        return (Data(ciphertext), Data(tagBytes))
        #else
        do {
            let symmetricKey = SymmetricKey(data: key)
            let gcmNonce = try AES.GCM.Nonce(data: nonce)
            let sealed = try AES.GCM.seal(plaintext, using: symmetricKey, nonce: gcmNonce, authenticating: aad)
            return (sealed.ciphertext, sealed.tag)
        } catch {
            throw cryptoFailure
        }
        #endif
    }

    private static func decryptAESGCM(
        ciphertext: Data,
        tag: Data,
        key: [UInt8],
        nonce: Data,
        aad: Data
    ) throws -> [UInt8] {
        #if os(Windows)
        let (algorithm, keyHandle) = try openAESGCMKey(key)
        defer {
            BCryptDestroyKey(keyHandle)
            BCryptCloseAlgorithmProvider(algorithm, 0)
        }
        let cipherBytes = Array(ciphertext)
        var nonceBytes = Array(nonce)
        var aadBytes = Array(aad)
        var tagBytes = Array(tag)
        var plaintext = [UInt8](repeating: 0, count: cipherBytes.count)
        var written: ULONG = 0

        let status: NTSTATUS = cipherBytes.withUnsafeBufferPointer { ct in
            nonceBytes.withUnsafeMutableBufferPointer { nonceBuf in
                aadBytes.withUnsafeMutableBufferPointer { aadBuf in
                    tagBytes.withUnsafeMutableBufferPointer { tagBuf in
                        plaintext.withUnsafeMutableBufferPointer { pt in
                            var authInfo = BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO()
                            authInfo.cbSize = DWORD(MemoryLayout<BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO>.size)
                            authInfo.dwInfoVersion = 1 // BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO_VERSION
                            authInfo.pbNonce = nonceBuf.baseAddress
                            authInfo.cbNonce = ULONG(nonceBuf.count)
                            authInfo.pbAuthData = aadBuf.baseAddress
                            authInfo.cbAuthData = ULONG(aadBuf.count)
                            authInfo.pbTag = tagBuf.baseAddress
                            authInfo.cbTag = ULONG(tagBuf.count)
                            return BCryptDecrypt(
                                keyHandle,
                                UnsafeMutablePointer(mutating: ct.baseAddress),
                                ULONG(ct.count),
                                &authInfo,
                                nil,
                                0,
                                pt.baseAddress,
                                ULONG(pt.count),
                                &written,
                                0
                            )
                        }
                    }
                }
            }
        }
        guard status >= 0, Int(written) == cipherBytes.count else {
            wipe(&plaintext)
            throw authenticationFailure
        }
        return plaintext
        #else
        do {
            let symmetricKey = SymmetricKey(data: key)
            let gcmNonce = try AES.GCM.Nonce(data: nonce)
            let box = try AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: ciphertext, tag: tag)
            let opened = try AES.GCM.open(box, using: symmetricKey, authenticating: aad)
            return Array(opened)
        } catch {
            throw authenticationFailure
        }
        #endif
    }

    #if os(Windows)
    private static func openAESGCMKey(_ key: [UInt8]) throws -> (BCRYPT_ALG_HANDLE, BCRYPT_KEY_HANDLE) {
        var algorithm: BCRYPT_ALG_HANDLE?
        let opened = "AES".withCString(encodedAs: UTF16.self) {
            BCryptOpenAlgorithmProvider(&algorithm, $0, nil, 0)
        }
        guard opened >= 0, let algorithm else { throw cryptoFailure }

        var modeUTF16 = Array("ChainingModeGCM".utf16) + [0]
        let modeStatus = "ChainingMode".withCString(encodedAs: UTF16.self) { prop in
            modeUTF16.withUnsafeMutableBytes { buf in
                BCryptSetProperty(
                    algorithm,
                    prop,
                    buf.bindMemory(to: UCHAR.self).baseAddress,
                    ULONG(buf.count),
                    0
                )
            }
        }
        guard modeStatus >= 0 else {
            BCryptCloseAlgorithmProvider(algorithm, 0)
            throw cryptoFailure
        }

        var keyHandle: BCRYPT_KEY_HANDLE?
        let keyStatus = key.withUnsafeBufferPointer { keyBuf in
            BCryptGenerateSymmetricKey(
                algorithm,
                &keyHandle,
                nil,
                0,
                UnsafeMutablePointer(mutating: keyBuf.baseAddress),
                ULONG(keyBuf.count),
                0
            )
        }
        guard keyStatus >= 0, let keyHandle else {
            BCryptCloseAlgorithmProvider(algorithm, 0)
            throw cryptoFailure
        }
        return (algorithm, keyHandle)
    }
    #endif

    private struct Envelope: Codable {
        let format: String
        let kdf: String
        let iterations: Int
        let salt: Data
        let cipher: String
        let nonce: Data
        let ciphertext: Data
        let tag: Data
    }

    private static let invalidFormat = SwitcherError.message("导出文件格式不受支持或已损坏。")
    private static let authenticationFailure = SwitcherError.message("解密失败：口令错误或导出文件已被篡改。")
    private static let invalidPayload = SwitcherError.message("导出文件内容损坏或版本不兼容，已停止导入并保留本机数据。")
    private static let cryptoFailure = SwitcherError.message("系统加密服务调用失败，请稍后重试。")
}
