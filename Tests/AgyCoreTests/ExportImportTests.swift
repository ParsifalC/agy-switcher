import Foundation
import XCTest
@testable import AgyCore
import AgyPlatform

final class ExportImportTests: XCTestCase {
    private let passphrase = "correct-horse-battery-staple"

    func testBundleRoundTripPreservesAccountsAndSnapshotsWithFreshRandomness() throws {
        let sparseSnapshot = try XCTUnwrap(
            CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: Fixtures.alpha).encoded()
        )
        let payload = ExportPayload(
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000),
            accounts: [
                ExportedAccount(name: "个人", savedAt: Date(timeIntervalSince1970: 100), credential: sparseSnapshot),
                ExportedAccount(name: "工作", savedAt: Date(timeIntervalSince1970: 200), credential: Fixtures.beta)
            ]
        )

        let first = try ExportBundle.seal(payload, passphrase: "口令-pass-1234")
        let second = try ExportBundle.seal(payload, passphrase: "口令-pass-1234")
        XCTAssertNotEqual(first, second)

        // Plaintext tokens and emails must never appear in the sealed bundle.
        let bundleText = String(decoding: first, as: UTF8.self)
        XCTAssertFalse(bundleText.contains("test-refresh-a"))
        XCTAssertFalse(bundleText.contains("beta@example.test"))

        let opened = try ExportBundle.open(first, passphrase: "口令-pass-1234")
        XCTAssertEqual(opened, payload)
    }

    func testDeterministicCrossPlatformKnownAnswerVector() throws {
        // Fixed parameters verify macOS (CommonCrypto + CryptoKit) and Windows (BCrypt)
        // produce and accept identical PBKDF2-HMAC-SHA256 + AES-256-GCM ciphertexts.
        let payload = ExportPayload(
            exportedAt: Date(timeIntervalSinceReferenceDate: 700_000_000),
            accounts: [
                ExportedAccount(
                    name: "Alpha",
                    savedAt: Date(timeIntervalSinceReferenceDate: 700_000_000),
                    credential: Fixtures.alpha
                )
            ]
        )
        let salt = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15])
        let nonce = Data([16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27])
        let sealed = try ExportBundle.seal(
            payload,
            passphrase: "cross-platform-kat-pass",
            salt: salt,
            nonce: nonce,
            iterations: ExportBundle.minimumIterations
        )

        let opened = try ExportBundle.open(sealed, passphrase: "cross-platform-kat-pass")
        XCTAssertEqual(opened, payload)

        // Verify deterministic ciphertext + tag across platforms.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: sealed) as? [String: Any])
        XCTAssertEqual(json["format"] as? String, ExportBundle.formatVersion)
        XCTAssertEqual(json["kdf"] as? String, ExportBundle.kdfAlgorithm)
        XCTAssertEqual(json["cipher"] as? String, ExportBundle.cipherAlgorithm)
        XCTAssertEqual(json["iterations"] as? Int, ExportBundle.minimumIterations)
        XCTAssertEqual(json["salt"] as? String, salt.base64EncodedString())
        XCTAssertEqual(json["nonce"] as? String, nonce.base64EncodedString())

        let sealedAgain = try ExportBundle.seal(
            payload,
            passphrase: "cross-platform-kat-pass",
            salt: salt,
            nonce: nonce,
            iterations: ExportBundle.minimumIterations
        )
        XCTAssertEqual(sealed, sealedAgain)

        // Independently verified with Python hashlib.pbkdf2_hmac + cryptography AESGCM.
        XCTAssertEqual(
            json["ciphertext"] as? String,
            "eYfG3cG8px+pT//XjDZ2NB3tal9P8jF5Y3Ux1/y9LWMcP0ITF3NlakrKtQkbzQvyRN+A1dN/ZaBjxnJ4ER44ZMl7c7QZgD0BqwQAFtkABW/Nf9WXyPJskyiVVm2mdlA9NTnzSWXMJag/RpYRmQ66W2vflWOjRFoO9SLBhHayBnlFtz4B2yrtj6kZGtbN9ssx31cqC0WR2trlCo2ssrXxwTDvxpFuV13kR7IkvC2oNe1Q9GSpZWD+WAM6wqTZsKmxcBEVmnuVpACuLVKhJmYPMs8b8AYcfsn6wmXOqS8Kq46EfZZ3vEjnDWsIHl1cTkPyOluu4GtK0H+vPC0qGi1mLazzZVgv4Kgj4QISUOAmldRz28J3j8BMP28al9zajeHUb27gW5UNKNCcj0m9U8XWVoOwoaFSMlulVPI/wr0NxskFYozRH4Ba6g+W9sLPiAXm+TONs+PhktcO1w7GCKA="
        )
        XCTAssertEqual(json["tag"] as? String, "Sz50oZeXBeBQ2lPaySHDMQ==")
    }

    func testWrongPassphraseAndTamperingFailAuthentication() throws {
        let payload = ExportPayload(
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000),
            accounts: [ExportedAccount(name: "Alpha", savedAt: Date(timeIntervalSince1970: 1), credential: Fixtures.alpha)]
        )
        let salt = Data(repeating: 0x11, count: ExportBundle.saltLength)
        let nonce = Data(repeating: 0x22, count: ExportBundle.nonceLength)
        let bundle = try ExportBundle.seal(
            payload,
            passphrase: passphrase,
            salt: salt,
            nonce: nonce,
            iterations: ExportBundle.minimumIterations
        )

        XCTAssertThrowsError(try ExportBundle.open(bundle, passphrase: "wrong-passphrase"))

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bundle) as? [String: Any])

        // Tamper ciphertext byte
        var tamperedCT = object
        var ct = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(object["ciphertext"] as? String)))
        ct[0] ^= 0x01
        tamperedCT["ciphertext"] = ct.base64EncodedString()
        XCTAssertThrowsError(try ExportBundle.open(try JSONSerialization.data(withJSONObject: tamperedCT), passphrase: passphrase))

        // Tamper GCM tag byte
        var tamperedTag = object
        var tag = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(object["tag"] as? String)))
        tag[0] ^= 0x80
        tamperedTag["tag"] = tag.base64EncodedString()
        XCTAssertThrowsError(try ExportBundle.open(try JSONSerialization.data(withJSONObject: tamperedTag), passphrase: passphrase))

        // Tamper authenticated header (iterations)
        var tamperedIter = object
        tamperedIter["iterations"] = ExportBundle.minimumIterations + 1
        XCTAssertThrowsError(try ExportBundle.open(try JSONSerialization.data(withJSONObject: tamperedIter), passphrase: passphrase))

        // Unsupported format / out-of-range iterations
        object["format"] = "agy-switcher-export-v99"
        XCTAssertThrowsError(try ExportBundle.open(try JSONSerialization.data(withJSONObject: object), passphrase: passphrase))

        var lowIter = try XCTUnwrap(JSONSerialization.jsonObject(with: bundle) as? [String: Any])
        lowIter["iterations"] = 1_000
        XCTAssertThrowsError(try ExportBundle.open(try JSONSerialization.data(withJSONObject: lowIter), passphrase: passphrase))
    }

    func testPassphraseAndPayloadValidationRejectInvalidInputs() throws {
        let validPayload = ExportPayload(
            accounts: [ExportedAccount(name: "Alpha", savedAt: Date(), credential: Fixtures.alpha)]
        )
        for badPass in ["", "short", "1234567", "bad\npassphrase", "bad\0passphrase", String(repeating: "a", count: 1025)] {
            XCTAssertThrowsError(try ExportBundle.seal(validPayload, passphrase: badPass))
        }
        XCTAssertThrowsError(try ExportBundle.open(Data("{}".utf8), passphrase: ""))
        XCTAssertThrowsError(try ExportBundle.open(Data("not json".utf8), passphrase: passphrase))

        let emptyAccounts = ExportPayload(accounts: [])
        XCTAssertThrowsError(try ExportBundle.seal(emptyAccounts, passphrase: passphrase))

        let duplicateIdentity = ExportPayload(accounts: [
            ExportedAccount(name: "A1", savedAt: Date(), credential: Fixtures.alpha),
            ExportedAccount(name: "A2", savedAt: Date(), credential: Fixtures.alphaRenewed)
        ])
        XCTAssertThrowsError(try ExportBundle.seal(duplicateIdentity, passphrase: passphrase))

        let badCredential = ExportPayload(accounts: [
            ExportedAccount(name: "Bad", savedAt: Date(), credential: Data("broken".utf8))
        ])
        XCTAssertThrowsError(try ExportBundle.seal(badCredential, passphrase: passphrase))

        let badName = ExportPayload(accounts: [
            ExportedAccount(name: "Bad\nName", savedAt: Date(), credential: Fixtures.alpha)
        ])
        XCTAssertThrowsError(try ExportBundle.seal(badName, passphrase: passphrase))
    }

    func testExportFromDeviceAImportOnDeviceBAndSwitchDirectly() async throws {
        // Device A has two saved accounts.
        let traceA = Trace()
        let engineA = SwitcherEngine(
            credentials: MemoryCredentials(Fixtures.alpha, trace: traceA),
            storage: MemoryVault(Fixtures.twoAccounts(undo: Fixtures.previousUndo), trace: traceA),
            app: MemoryLifecycle(running: true, trace: traceA),
            lock: MemoryOperationLock(trace: traceA)
        )
        let exported = try await engineA.exportAccounts(passphrase: passphrase)
        XCTAssertEqual(exported.accountNames, ["Alpha", "Beta"])

        // Device B starts with an empty vault and signed-out Antigravity.
        let traceB = Trace()
        let credsB = MemoryCredentials(nil, trace: traceB)
        let vaultB = MemoryVault(Vault(), trace: traceB)
        let appB = MemoryLifecycle(running: false, trace: traceB)
        let engineB = SwitcherEngine(credentials: credsB, storage: vaultB, app: appB, lock: MemoryOperationLock(trace: traceB))

        let imported = try await engineB.importAccounts(from: exported.bundleData, passphrase: passphrase)
        XCTAssertEqual(imported.addedCount, 2)
        XCTAssertEqual(imported.replacedCount, 0)
        XCTAssertEqual(imported.skippedCount, 0)
        XCTAssertNil(vaultB.value.undo)
        XCTAssertNil(vaultB.value.pending)
        XCTAssertEqual(vaultB.value.accounts.map(\.name), ["Alpha", "Beta"])

        // Switch directly to imported account "Beta" on Device B.
        let betaOnB = try XCTUnwrap(vaultB.value.accounts.first(where: { $0.name == "Beta" }))
        try await engineB.switchAccount(id: betaOnB.id)
        XCTAssertEqual(credsB.value, Fixtures.beta)
        XCTAssertTrue(appB.running)
    }

    func testExportSubsetAndConflictPoliciesSkipReplaceAndNameDisambiguation() async throws {
        // Export both Alpha (renewed) and Beta from source.
        var sourceVault = Vault()
        sourceVault.accounts = [
            SavedAccount(id: Fixtures.alphaID, name: "个人", savedAt: Date(timeIntervalSince1970: 500), credential: Fixtures.alphaRenewed),
            SavedAccount(id: Fixtures.betaID, name: "本地同名", savedAt: Date(timeIntervalSince1970: 600), credential: Fixtures.beta)
        ]
        let sourceEngine = SwitcherEngine(
            credentials: MemoryCredentials(nil, trace: Trace()),
            storage: MemoryVault(sourceVault, trace: Trace()),
            app: MemoryLifecycle(running: false, trace: Trace()),
            lock: MemoryOperationLock(trace: Trace())
        )

        // Subset export with duplicate ID deduplicates while preserving order.
        let singleExport = try await sourceEngine.exportAccounts(
            ids: [Fixtures.betaID, Fixtures.betaID],
            passphrase: passphrase
        )
        XCTAssertEqual(singleExport.accountNames, ["本地同名"])

        let fullExport = try await sourceEngine.exportAccounts(passphrase: passphrase)

        // Target already has Alpha (under a different local name "主号") and a third account named "本地同名".
        let gamma = Data(#"{"id_token_email":"gamma@example.test","token":{"access_token":"g","refresh_token":"rg"}}"#.utf8)
        let localAlphaID = UUID()
        var targetVault = Vault()
        targetVault.accounts = [
            SavedAccount(id: localAlphaID, name: "主号", savedAt: Date(timeIntervalSince1970: 10), credential: Fixtures.alpha),
            SavedAccount(id: UUID(), name: "本地同名", savedAt: Date(timeIntervalSince1970: 20), credential: gamma)
        ]
        let targetTrace = Trace()
        let targetStore = MemoryVault(targetVault, trace: targetTrace)
        let targetEngine = SwitcherEngine(
            credentials: MemoryCredentials(Fixtures.alpha, trace: targetTrace),
            storage: targetStore,
            app: MemoryLifecycle(running: true, trace: targetTrace),
            lock: MemoryOperationLock(trace: targetTrace)
        )

        // Default policy (.skip): skips existing Alpha, imports Beta with disambiguated name.
        let skipResult = try await targetEngine.importAccounts(from: fullExport.bundleData, passphrase: passphrase)
        XCTAssertEqual(skipResult.addedCount, 1)
        XCTAssertEqual(skipResult.skippedCount, 1)
        XCTAssertEqual(skipResult.changes, [
            ImportedAccountChange(originalName: "个人", savedName: "主号", action: .skipped),
            ImportedAccountChange(originalName: "本地同名", savedName: "本地同名 (2)", action: .added)
        ])
        // Local Alpha kept its original credential.
        XCTAssertEqual(targetStore.value.accounts.first(where: { $0.id == localAlphaID })?.credential, Fixtures.alpha)

        // Re-importing with .skip saves nothing when all accounts already exist.
        let savesBefore = targetStore.saved.count
        let secondSkip = try await targetEngine.importAccounts(from: fullExport.bundleData, passphrase: passphrase)
        XCTAssertEqual(secondSkip.addedCount, 0)
        XCTAssertEqual(secondSkip.skippedCount, 2)
        XCTAssertEqual(targetStore.saved.count, savesBefore)

        // Re-importing with .replace updates credentials in-place while preserving local ID and name.
        let replaceResult = try await targetEngine.importAccounts(
            from: fullExport.bundleData,
            passphrase: passphrase,
            conflictPolicy: .replace
        )
        XCTAssertEqual(replaceResult.addedCount, 0)
        XCTAssertEqual(replaceResult.replacedCount, 2)
        XCTAssertEqual(replaceResult.changes, [
            ImportedAccountChange(originalName: "个人", savedName: "主号", action: .replaced),
            ImportedAccountChange(originalName: "本地同名", savedName: "本地同名 (2)", action: .replaced)
        ])
        XCTAssertEqual(targetStore.value.accounts.first(where: { $0.id == localAlphaID })?.credential, Fixtures.alphaRenewed)
        XCTAssertEqual(targetStore.value.accounts.first(where: { $0.id == localAlphaID })?.name, "主号")
    }

    func testImportRejectsCapacityOverflowAndPendingRecoveryAtomically() async throws {
        let payload = ExportPayload(accounts: [
            ExportedAccount(name: "Extra1", savedAt: Date(), credential: Fixtures.alpha),
            ExportedAccount(name: "Extra2", savedAt: Date(), credential: Fixtures.beta)
        ])
        let bundle = try ExportBundle.seal(payload, passphrase: passphrase)

        var almostFull = Vault()
        for index in 1...49 {
            let cred = Data(#"{"id_token_email":"u\#(index)@example.test","token":{"access_token":"a\#(index)","refresh_token":"r\#(index)"}}"#.utf8)
            almostFull.accounts.append(SavedAccount(name: "User \(index)", credential: cred))
        }
        let store = MemoryVault(almostFull, trace: Trace())
        let engine = SwitcherEngine(
            credentials: MemoryCredentials(nil, trace: Trace()),
            storage: store,
            app: MemoryLifecycle(running: false, trace: Trace()),
            lock: MemoryOperationLock(trace: Trace())
        )
        do {
            _ = try await engine.importAccounts(from: bundle, passphrase: passphrase)
            XCTFail("Expected capacity overflow to fail")
        } catch {}
        // Local vault must remain untouched (still 49 accounts, no partial save).
        XCTAssertEqual(store.value.accounts.count, 49)
        XCTAssertTrue(store.saved.isEmpty)

        // Pending recovery blocks both export and import.
        var pendingVault = Fixtures.twoAccounts()
        pendingVault.pending = PendingTransaction(
            original: RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID),
            wasRunning: true
        )
        let pendingEngine = SwitcherEngine(
            credentials: MemoryCredentials(Fixtures.alpha, trace: Trace()),
            storage: MemoryVault(pendingVault, trace: Trace()),
            app: MemoryLifecycle(running: true, trace: Trace()),
            lock: MemoryOperationLock(trace: Trace())
        )
        do {
            _ = try await pendingEngine.exportAccounts(passphrase: passphrase)
            XCTFail("Expected export to fail when pending recovery exists")
        } catch {}
        do {
            _ = try await pendingEngine.importAccounts(from: bundle, passphrase: passphrase)
            XCTFail("Expected import to fail when pending recovery exists")
        } catch {}
    }

    func testExportFileStoreRoundTripOverwriteProtectionAndSafety() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-export-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("accounts.agy")
        let payload = Data("encrypted-bundle-bytes".utf8)

        try ExportFileStore.preflightWrite(to: fileURL, overwrite: false)
        try ExportFileStore.write(payload, to: fileURL, overwrite: false)
        XCTAssertEqual(try ExportFileStore.read(from: fileURL), payload)

        #if !os(Windows)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        #endif

        // Refuses overwrite without force.
        XCTAssertThrowsError(try ExportFileStore.preflightWrite(to: fileURL, overwrite: false))
        XCTAssertThrowsError(try ExportFileStore.write(Data("new".utf8), to: fileURL, overwrite: false))
        XCTAssertEqual(try ExportFileStore.read(from: fileURL), payload)

        // Succeeds with overwrite == true.
        let updated = Data("updated-bundle-bytes".utf8)
        try ExportFileStore.write(updated, to: fileURL, overwrite: true)
        XCTAssertEqual(try ExportFileStore.read(from: fileURL), updated)

        // Rejects directory as destination or source.
        XCTAssertThrowsError(try ExportFileStore.write(payload, to: dir, overwrite: true))
        XCTAssertThrowsError(try ExportFileStore.read(from: dir))

        // Rejects missing parent directory and missing source file.
        let missingDirFile = dir.appendingPathComponent("missing/accounts.agy")
        XCTAssertThrowsError(try ExportFileStore.preflightWrite(to: missingDirFile, overwrite: false))
        XCTAssertThrowsError(try ExportFileStore.read(from: dir.appendingPathComponent("does-not-exist.agy")))

        #if !os(Windows)
        // Rejects symlink destination on write.
        let symlinkURL = dir.appendingPathComponent("link.agy")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: fileURL)
        XCTAssertThrowsError(try ExportFileStore.preflightWrite(to: symlinkURL, overwrite: true))
        XCTAssertThrowsError(try ExportFileStore.write(Data("bad".utf8), to: symlinkURL, overwrite: true))
        #endif
    }

    func testBundleRoundTripPreservesUnifiedAndLegacySnapshots() throws {
        let unifiedAlpha = Fixtures.wrapped(Data(#"{"token":{"access_token":"ua","refresh_token":"ura"},"auth_method":"consumer","unified":true,"id_token_email":"alpha@example.test","writer_id":"w1"}"#.utf8))
        let unifiedSnapshot = try XCTUnwrap(CredentialSnapshot(
            keychain: nil,
            fallback: nil,
            unifiedKeychain: unifiedAlpha,
            unifiedFallback: nil,
            unifiedSession: Data()
        ).encoded())
        let payload = ExportPayload(
            exportedAt: Date(timeIntervalSince1970: 1_750_000_000),
            accounts: [
                ExportedAccount(name: "统一会话", savedAt: Date(timeIntervalSince1970: 100), credential: unifiedSnapshot),
                ExportedAccount(name: "旧版账号", savedAt: Date(timeIntervalSince1970: 200), credential: Fixtures.beta)
            ]
        )
        let sealed = try ExportBundle.seal(payload, passphrase: passphrase)
        let opened = try ExportBundle.open(sealed, passphrase: passphrase)
        XCTAssertEqual(opened, payload)
        XCTAssertTrue(try CredentialSnapshot(opened.accounts[0].credential).isUnifiedSession)
        XCTAssertFalse(try CredentialSnapshot(opened.accounts[1].credential).isUnifiedSession)
    }
}
