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
}
