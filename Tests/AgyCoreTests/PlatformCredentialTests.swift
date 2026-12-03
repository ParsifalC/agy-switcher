import Foundation
import XCTest
@testable import AgyCore
@testable import AgyPlatform

final class PlatformCredentialTests: XCTestCase {
    private var directory: URL!
    private var file: FallbackCredentialFile!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("agy-platform-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = FallbackCredentialFile(url: directory.appendingPathComponent(".gemini/jetski-standalone-oauth-token"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testFileCreationReplacementAndDeletionUsePrivateAtomicFiles() throws {
        XCTAssertNil(try file.read())
        try file.write(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.deletingLastPathComponent().path))
        try file.write(Fixtures.alpha)
        XCTAssertEqual(try file.read(), Fixtures.alpha)
        #if os(macOS)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        #endif
        try file.write(Fixtures.beta)
        XCTAssertEqual(try file.read(), Fixtures.beta)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.url.deletingLastPathComponent().path), [file.url.lastPathComponent])
        try file.write(nil)
        try file.write(nil)
        XCTAssertNil(try file.read())
    }

    func testLegacyWritesAndSparseSnapshotsPassExactReadback() throws {
        let keychain = MemoryCredentials(nil, trace: Trace())
        let store = DesktopCredentials(keychain: keychain, fallback: file)
        for raw in [Fixtures.alpha, Fixtures.alphaRenewed] {
            try store.write(raw)
            XCTAssertEqual(try store.read(), raw)
            XCTAssertEqual(keychain.value, raw)
            XCTAssertEqual(try file.read(), try CredentialSnapshot.keychainJSON(raw))
        }
        for snapshot in [CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: nil),
                         CredentialSnapshot(keychain: nil, fallback: Fixtures.beta),
                         CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: Fixtures.alpha)] {
            let raw = try XCTUnwrap(snapshot.encoded())
            try store.write(raw)
            XCTAssertEqual(try store.read(), raw)
            XCTAssertEqual(keychain.value, snapshot.keychain)
            XCTAssertEqual(try file.read(), snapshot.fallback)
        }
        try store.write(nil)
        XCTAssertNil(try store.read())
        XCTAssertNil(keychain.value)
        XCTAssertNil(try file.read())
    }

    func testDeniedKeychainReadPropagatesWithAUsableFallback() throws {
        let keychain = MemoryCredentials(nil, trace: Trace())
        keychain.state.withValue { $0.failingReads = [1] }
        try file.write(Fixtures.alpha)
        XCTAssertThrowsError(try DesktopCredentials(keychain: keychain, fallback: file).read())
        XCTAssertEqual(try file.read(), Fixtures.alpha)
        XCTAssertTrue(keychain.writes.isEmpty)
    }

    func testPartialWritePropagatesAndSnapshotRestoresBothLocations() throws {
        let keychain = MemoryCredentials(Fixtures.alphaRenewed, trace: Trace())
        let store = DesktopCredentials(keychain: keychain, fallback: file)
        let original = try store.read()
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.write(Fixtures.beta))
        XCTAssertEqual(keychain.value, Fixtures.beta)
        try FileManager.default.removeItem(at: file.url)
        try store.write(original)
        XCTAssertEqual(try store.read(), original)
        XCTAssertNil(try file.read())
    }

    func testMetadataOnlySwitchAndUndoRestoreExactSignedOutState() async throws {
        let primaryMetadata = Fixtures.wrapped(Data(#"{ "token": null, "project_id":"test-project", "future":42 }"#.utf8))
        let fileMetadata = Data(#"{"region":"test-region","future":[1,2]}"#.utf8)
        for fallback in [nil, fileMetadata] as [Data?] {
            let trace = Trace()
            let keychain = MemoryCredentials(primaryMetadata, trace: trace)
            try file.write(fallback)
            let store = DesktopCredentials(keychain: keychain, fallback: file)
            let original = try store.read()
            let vault = MemoryVault(Fixtures.twoAccounts(), trace: trace)
            let app = MemoryLifecycle(running: false, trace: trace)
            let engine = SwitcherEngine(credentials: store, storage: vault, app: app, lock: MemoryOperationLock(trace: trace))
            let before = try await engine.status()
            XCTAssertNil(before.currentAccountID)
            try await engine.switchAccount(id: Fixtures.alphaID)
            XCTAssertEqual(try Credential.inspect(store.read())?.identity, "email:alpha@example.test")
            XCTAssertEqual(vault.value.undo?.credential, original)
            try await engine.undo()
            XCTAssertNil(try Credential.inspect(store.read()))
            XCTAssertEqual(try store.read(), original)
            XCTAssertEqual(keychain.value, primaryMetadata)
            XCTAssertEqual(try file.read(), fallback)
            XCTAssertNil(vault.value.pending)
        }
    }

    func testEngineRollsBackAfterOnlyKeychainWasWritten() async throws {
        let trace = Trace()
        let keychain = MemoryCredentials(Fixtures.alphaRenewed, trace: trace)
        let store = DesktopCredentials(keychain: keychain, fallback: file)
        let original = try store.read()
        let vault = MemoryVault(Fixtures.twoAccounts(), trace: trace)
        let app = MemoryLifecycle(running: true, trace: trace)
        let fallbackURL = file.url
        keychain.state.withValue { state in
            state.beforeWrite = { requested in
                XCTAssertNotNil(vault.value.pending)
                XCTAssertFalse(app.running)
                if requested == Fixtures.beta {
                    do {
                        try FileManager.default.createDirectory(at: fallbackURL, withIntermediateDirectories: true)
                    } catch { XCTFail("Unable to create synthetic write failure: \(error)") }
                }
            }
        }
        app.state.withValue { state in
            state.afterStop = { count in
                if count == 2 {
                    do { try FileManager.default.removeItem(at: fallbackURL) }
                    catch { XCTFail("Unable to clear synthetic write failure: \(error)") }
                }
            }
        }
        let engine = SwitcherEngine(credentials: store, storage: vault, app: app, lock: MemoryOperationLock(trace: trace))
        await expectFailure { try await engine.switchAccount(id: Fixtures.betaID) }
        XCTAssertEqual(keychain.writes, [Fixtures.beta, Fixtures.alphaRenewed])
        XCTAssertEqual(try store.read(), original)
        XCTAssertNil(try file.read())
        XCTAssertNil(vault.value.pending)
        XCTAssertTrue(app.running)
    }

    func testStartupFailureRollsBackSparseSnapshotThroughEngine() async throws {
        let trace = Trace()
        let keychain = MemoryCredentials(Fixtures.alphaRenewed, trace: trace)
        let store = DesktopCredentials(keychain: keychain, fallback: file)
        let original = try store.read()
        let vault = MemoryVault(Fixtures.twoAccounts(), trace: trace)
        let app = MemoryLifecycle(running: true, trace: trace)
        app.state.withValue { $0.startFaults[1] = .afterStarting }
        let engine = SwitcherEngine(credentials: store, storage: vault, app: app, lock: MemoryOperationLock(trace: trace))
        await expectFailure { try await engine.switchAccount(id: Fixtures.betaID) }
        XCTAssertEqual(try store.read(), original)
        XCTAssertNil(try file.read())
        XCTAssertNil(vault.value.pending)
        XCTAssertTrue(app.running)
    }

    #if os(macOS)
    func testSymlinkTargetsAndDirectoriesAreRejected() throws {
        let outside = directory.appendingPathComponent("unrelated")
        try Fixtures.beta.write(to: outside)
        try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: outside)
        XCTAssertThrowsError(try file.read())
        XCTAssertThrowsError(try file.write(Fixtures.alpha))
        XCTAssertThrowsError(try file.write(nil))
        XCTAssertEqual(try Data(contentsOf: outside), Fixtures.beta)
        let linkedDirectory = directory.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: file.url.deletingLastPathComponent())
        let linked = FallbackCredentialFile(url: linkedDirectory.appendingPathComponent("other"))
        XCTAssertThrowsError(try linked.read())
        XCTAssertThrowsError(try linked.write(Fixtures.alpha))
    }

    #endif

    func testOversizedFileIsRejectedBeforeReadingOrWriting() throws {
        let oversized = Data(repeating: 0x61, count: CredentialSnapshot.maximumItemSize + 1)
        XCTAssertThrowsError(try file.write(oversized))
        try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try oversized.write(to: file.url)
        XCTAssertThrowsError(try file.read())
    }
}
