import Foundation
import XCTest
@testable import AgyCore

final class SnapshotTests: XCTestCase {
    func testLegacyValuesKeepExactBytesAndProducePlainJSONFallback() throws {
        for raw in [Fixtures.alpha, Fixtures.alphaRenewed] {
            let snapshot = try CredentialSnapshot(raw)
            XCTAssertEqual(snapshot.keychain, raw)
            XCTAssertEqual(snapshot.fallback, try CredentialSnapshot.keychainJSON(raw))
            XCTAssertEqual(try snapshot.encoded(), raw)
            XCTAssertEqual(try Credential(raw).identity, "email:alpha@example.test")
        }
    }

    func testSparseAndUnequalSnapshotsAreDeterministicAndLossless() throws {
        let snapshots = [
            CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: nil),
            CredentialSnapshot(keychain: nil, fallback: Fixtures.alpha),
            CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: Fixtures.alpha),
            CredentialSnapshot(keychain: Data(), fallback: Fixtures.alpha)
        ]
        for snapshot in snapshots {
            let bytes = try XCTUnwrap(snapshot.encoded())
            XCTAssertTrue(CredentialSnapshot.isSnapshot(bytes))
            XCTAssertEqual(try CredentialSnapshot(bytes), snapshot)
            for _ in 0..<20 { XCTAssertEqual(try snapshot.encoded(), bytes) }
        }
        XCTAssertNil(try CredentialSnapshot(keychain: nil, fallback: nil).encoded())
    }

    func testTokenlessKeychainUsesFallbackIdentity() throws {
        let metadata = Fixtures.wrapped(Data(#"{"token":null,"project_id":"synthetic-project","future":{"keep":true}}"#.utf8))
        let raw = try XCTUnwrap(CredentialSnapshot(keychain: metadata, fallback: Fixtures.alpha).encoded())
        XCTAssertEqual(try Credential(raw).identity, try Credential(Fixtures.alpha).identity)
        XCTAssertEqual(try CredentialSnapshot(raw).keychain, metadata)
    }

    func testSignedOutMetadataIsInspectableAndCannotBeSavedAsAnAccount() throws {
        let metadata = Data(#"{"token":null,"project_id":"synthetic-project"}"#.utf8)
        let withoutToken = Data(#"{"future":{"keep":true}}"#.utf8)
        for snapshot in [CredentialSnapshot(keychain: metadata, fallback: nil),
                         CredentialSnapshot(keychain: nil, fallback: withoutToken),
                         CredentialSnapshot(keychain: metadata, fallback: metadata),
                         CredentialSnapshot(keychain: metadata, fallback: withoutToken)] {
            let raw = try XCTUnwrap(snapshot.encoded())
            XCTAssertTrue(CredentialSnapshot.isSnapshot(raw))
            XCTAssertNil(try Credential.inspect(raw))
            XCTAssertThrowsError(try Credential(raw))
            XCTAssertEqual(try CredentialSnapshot(raw), snapshot)
        }
        XCTAssertNil(try Credential.inspect(nil))
    }

    func testMalformedValuesRemainErrorsDuringInspection() throws {
        let corruptSnapshot = try XCTUnwrap(CredentialSnapshot(keychain: Data("broken".utf8), fallback: nil).encoded())
        let brokenToken = try XCTUnwrap(CredentialSnapshot(keychain: Data(#"{"token":{}}"#.utf8), fallback: nil).encoded())
        for raw in [Data(), Data("[]".utf8), Data("{}".utf8), Data("go-keyring-base64:%%%".utf8),
                    Data("agy-switcher-credential-snapshot-v1\n{}".utf8),
                    Data("agy-switcher-credential-snapshot-v2\n{}".utf8), corruptSnapshot, brokenToken] {
            XCTAssertThrowsError(try Credential.inspect(raw))
        }
    }

    func testConflictingIdentitiesAreRejectedButRawStoresRemainRecoverable() throws {
        let snapshot = CredentialSnapshot(keychain: Fixtures.alpha, fallback: Fixtures.beta)
        let raw = try XCTUnwrap(snapshot.encoded())
        XCTAssertThrowsError(try Credential(raw))
        XCTAssertEqual(try CredentialSnapshot(raw), snapshot)
    }

    func testVaultChecksBothRestorePointsAndAcceptsSignedOutMetadata() throws {
        let metadata = try XCTUnwrap(CredentialSnapshot(keychain: Data(#"{"token":null}"#.utf8), fallback: nil).encoded())
        var vault = Fixtures.twoAccounts()
        vault.undo = RestorePoint(credential: Data("broken".utf8), accountID: nil)
        XCTAssertThrowsError(try vault.validated())
        vault.undo = RestorePoint(credential: metadata, accountID: nil)
        XCTAssertNoThrow(try vault.validated())
        vault.pending = PendingTransaction(original: RestorePoint(credential: Data("broken".utf8), accountID: nil), wasRunning: false)
        XCTAssertThrowsError(try vault.validated())
        vault.pending?.original.credential = metadata
        XCTAssertNoThrow(try vault.validated())
    }

    func testUnifiedSessionSnapshotsAreDeterministicLosslessAndSelectUnifiedSlot() throws {
        let unifiedAlpha = Fixtures.wrapped(Data(#"{"token":{"access_token":"ya29.u-a","refresh_token":"1//u-a"},"auth_method":"consumer","unified":true,"id_token_email":"alpha@example.test","writer_id":"w1"}"#.utf8))
        let unifiedAlphaJSON = try CredentialSnapshot.keychainJSON(unifiedAlpha)
        let snapshots = [
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: unifiedAlpha, unifiedFallback: nil, unifiedSession: Data()),
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: nil, unifiedFallback: unifiedAlphaJSON, unifiedSession: Data()),
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: unifiedAlpha, unifiedFallback: unifiedAlphaJSON, unifiedSession: Data("v1".utf8))
        ]
        for snapshot in snapshots {
            let bytes = try XCTUnwrap(snapshot.encoded())
            XCTAssertTrue(CredentialSnapshot.isSnapshot(bytes))
            let decoded = try CredentialSnapshot(bytes)
            XCTAssertEqual(decoded, snapshot)
            XCTAssertTrue(decoded.isUnifiedSession)
            XCTAssertEqual(try Credential(bytes).identity, "email:alpha@example.test")
            XCTAssertEqual(try Credential(bytes).email, "alpha@example.test")
            for _ in 0..<10 { XCTAssertEqual(try snapshot.encoded(), bytes) }
        }
    }

    func testActiveSlotWinsOverStaleOtherSlotAndNormalizesForAccountStorage() throws {
        let unifiedBeta = Fixtures.wrapped(Data(#"{"token":{"access_token":"ya29.u-b","refresh_token":"1//u-b"},"auth_method":"consumer","unified":true,"id_token_email":"beta@example.test"}"#.utf8))

        // Unified session active while stale legacy Alpha remains on disk.
        let mixedUnified = CredentialSnapshot(
            keychain: Fixtures.alpha,
            fallback: Fixtures.alpha,
            unifiedKeychain: unifiedBeta,
            unifiedFallback: nil,
            unifiedSession: Data()
        )
        let mixedUnifiedBytes = try XCTUnwrap(mixedUnified.encoded())
        XCTAssertEqual(try Credential(mixedUnifiedBytes).identity, "email:beta@example.test")
        let normalizedUnified = try CredentialSnapshot.normalizedAccountCredential(mixedUnifiedBytes)
        XCTAssertEqual(
            try CredentialSnapshot(normalizedUnified),
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: unifiedBeta, unifiedFallback: nil, unifiedSession: Data())
        )

        // Legacy session active (no unifiedSession flag) while orphan unified Beta remains in keychain.
        let mixedLegacy = CredentialSnapshot(
            keychain: Fixtures.alpha,
            fallback: Fixtures.alpha,
            unifiedKeychain: unifiedBeta,
            unifiedFallback: nil,
            unifiedSession: nil
        )
        let mixedLegacyBytes = try XCTUnwrap(mixedLegacy.encoded())
        XCTAssertEqual(try Credential(mixedLegacyBytes).identity, "email:alpha@example.test")
        let normalizedLegacy = try CredentialSnapshot.normalizedAccountCredential(mixedLegacyBytes)
        XCTAssertEqual(normalizedLegacy, Fixtures.alpha)
    }

    func testUnifiedSlotKeychainFallbackConflictIsRejected() throws {
        let unifiedAlpha = Fixtures.wrapped(Data(#"{"token":{"access_token":"a","refresh_token":"ra"},"unified":true,"id_token_email":"alpha@example.test"}"#.utf8))
        let unifiedBetaJSON = Data(#"{"token":{"access_token":"b","refresh_token":"rb"},"unified":true,"id_token_email":"beta@example.test"}"#.utf8)
        let conflict = CredentialSnapshot(
            keychain: nil,
            fallback: nil,
            unifiedKeychain: unifiedAlpha,
            unifiedFallback: unifiedBetaJSON,
            unifiedSession: Data()
        )
        let bytes = try XCTUnwrap(conflict.encoded())
        XCTAssertThrowsError(try Credential(bytes))
        XCTAssertEqual(try CredentialSnapshot(bytes), conflict)
    }

    func testUnifiedSignedOutOrphanAndMalformedStates() throws {
        let unifiedAlpha = Fixtures.wrapped(Data(#"{"token":{"access_token":"a","refresh_token":"ra"},"unified":true,"id_token_email":"alpha@example.test"}"#.utf8))
        let tokenless = Fixtures.wrapped(Data(#"{"token":null,"unified":true}"#.utf8))

        // Flag-only, tokenless unified metadata, and orphan unified token without flag all inspect as signed out.
        for snapshot in [
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: nil, unifiedFallback: nil, unifiedSession: Data()),
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: tokenless, unifiedFallback: nil, unifiedSession: Data()),
            CredentialSnapshot(keychain: nil, fallback: nil, unifiedKeychain: unifiedAlpha, unifiedFallback: nil, unifiedSession: nil)
        ] {
            let bytes = try XCTUnwrap(snapshot.encoded())
            XCTAssertNil(try Credential.inspect(bytes))
            XCTAssertThrowsError(try Credential(bytes))
            XCTAssertEqual(try CredentialSnapshot(bytes), snapshot)
            var vault = Fixtures.twoAccounts()
            vault.undo = RestorePoint(credential: bytes, accountID: nil)
            XCTAssertNoThrow(try vault.validated())
        }

        // Malformed active unified token must remain an error.
        let corruptUnified = try XCTUnwrap(CredentialSnapshot(
            keychain: nil, fallback: nil,
            unifiedKeychain: Data("broken".utf8), unifiedFallback: nil, unifiedSession: Data()
        ).encoded())
        let brokenUnifiedToken = try XCTUnwrap(CredentialSnapshot(
            keychain: nil, fallback: nil,
            unifiedKeychain: Data(#"{"token":{}}"#.utf8), unifiedFallback: nil, unifiedSession: Data()
        ).encoded())
        XCTAssertThrowsError(try Credential.inspect(corruptUnified))
        XCTAssertThrowsError(try Credential.inspect(brokenUnifiedToken))
    }
}
