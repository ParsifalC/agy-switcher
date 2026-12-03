#if os(Windows)
import Foundation
import XCTest
import WinSDK
@testable import AgyCore
@testable import AgyPlatform

final class WindowsStorageTests: XCTestCase {
    private var root: URL!
    private var service: String!
    private var credential: WindowsCredentialItem!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-windows-tests-" + UUID().uuidString)
        service = "com.parsifalc.agy-switcher.test." + UUID().uuidString
        credential = WindowsCredentialItem(service: service, account: "antigravity.test")
    }

    override func tearDownWithError() throws {
        try credential.write(nil)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testCredentialManagerUsesGoKeyringTargetAndPreservesBytesAndMetadata() throws {
        XCTAssertNil(try credential.read())
        for bytes in [Fixtures.alpha, Data([0, 0xff, 0x80, 1, 0]), Data()] {
            try credential.write(bytes)
            XCTAssertEqual(try credential.read(), bytes)
            try withNativeCredential { native in
                XCTAssertEqual(native.pointee.Type, DWORD(CRED_TYPE_GENERIC))
                XCTAssertEqual(String(decodingCString: native.pointee.UserName, as: UTF16.self), "antigravity.test")
                XCTAssertEqual(native.pointee.CredentialBlobSize, DWORD(bytes.count))
                if !bytes.isEmpty {
                    XCTAssertEqual(Data(bytes: native.pointee.CredentialBlob, count: bytes.count), bytes)
                }
            }
        }
        try withNativeCredential { native in
            var comment = Array("synthetic preserved metadata".utf16) + [0]
            try comment.withUnsafeMutableBufferPointer { buffer in
                var updated = native.pointee
                updated.Persist = DWORD(CRED_PERSIST_SESSION)
                updated.Comment = buffer.baseAddress
                guard CredWriteW(&updated, 0) else { throw nativeFailure() }
            }
        }
        try credential.write(Fixtures.beta)
        try withNativeCredential { native in
            XCTAssertEqual(native.pointee.Persist, DWORD(CRED_PERSIST_SESSION))
            XCTAssertEqual(String(decodingCString: native.pointee.Comment, as: UTF16.self), "synthetic preserved metadata")
        }
        XCTAssertThrowsError(try credential.write(Data(repeating: 1, count: Int(CRED_MAX_CREDENTIAL_BLOB_SIZE) + 1)))
        XCTAssertEqual(try credential.read(), Fixtures.beta)
        try credential.write(nil)
        try credential.write(nil)
        XCTAssertNil(try credential.read())
        XCTAssertThrowsError(try WindowsCredentialItem(service: service, account: "invalid\0account").write(Fixtures.alpha))
    }

    func testDesktopSnapshotsRestoreExactNativePrimaryAndFallback() throws {
        let fallback = FallbackCredentialFile(url: root.appendingPathComponent(".gemini/jetski-standalone-oauth-token"))
        let desktop = DesktopCredentials(keychain: credential, fallback: fallback)
        let metadata = Data(#"{ "token":null, "future":42 }"#.utf8)
        let snapshots = [
            CredentialSnapshot(keychain: Fixtures.alpha, fallback: Fixtures.alpha),
            CredentialSnapshot(keychain: Fixtures.alphaRenewed, fallback: nil),
            CredentialSnapshot(keychain: nil, fallback: Fixtures.beta),
            CredentialSnapshot(keychain: metadata, fallback: Fixtures.beta),
            CredentialSnapshot(keychain: Fixtures.alpha, fallback: Data()),
            CredentialSnapshot(keychain: metadata, fallback: metadata),
            CredentialSnapshot(keychain: nil, fallback: nil)
        ]
        for snapshot in snapshots {
            let bytes = try snapshot.encoded()
            try desktop.write(bytes)
            XCTAssertEqual(try desktop.read(), bytes)
            XCTAssertEqual(try credential.read(), snapshot.keychain)
            XCTAssertEqual(try fallback.read(), snapshot.fallback)
        }
    }

    func testDPAPIVaultAcceptsTwoMiBAndKeepsEncryptedDataAfterFailures() throws {
        let url = root.appendingPathComponent("private/vault.dpapi")
        let vault = DPAPICredentialFile(url: url)
        XCTAssertNil(try vault.read())
        try vault.write(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let maximum = Data(repeating: 0x5a, count: 2 * 1024 * 1024)
        try vault.write(maximum)
        XCTAssertEqual(try vault.read(), maximum)
        let ciphertext = try Data(contentsOf: url)
        XCTAssertNotEqual(ciphertext, maximum)
        XCTAssertNil(ciphertext.range(of: Data(repeating: 0x5a, count: 1024)))
        try assertPrivateACL(url)
        try assertPrivateACL(url.deletingLastPathComponent())
        XCTAssertThrowsError(try vault.write(maximum + Data([0])))
        XCTAssertEqual(try Data(contentsOf: url), ciphertext)
        var corrupt = ciphertext
        corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: url)
        XCTAssertThrowsError(try vault.read())
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        try vault.write(Data())
        XCTAssertEqual(try vault.read(), Data())
        try vault.write(nil)
        try vault.write(nil)
        XCTAssertNil(try vault.read())
    }

    func testFallbackBoundsRawBytesAndPrivateAtomicReplacement() throws {
        let url = root.appendingPathComponent("账户/token")
        let file = FallbackCredentialFile(url: url)
        XCTAssertNil(try file.read())
        try file.write(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        for bytes in [Data(), Data([0, 0xff, 0, 0x80]), Fixtures.alpha, Data(repeating: 0x61, count: CredentialSnapshot.maximumItemSize)] {
            try file.write(bytes)
            XCTAssertEqual(try file.read(), bytes)
            try assertPrivateACL(url)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["token"])
        }
        let before = try file.read()
        let oversized = Data(repeating: 0x61, count: CredentialSnapshot.maximumItemSize + 1)
        XCTAssertThrowsError(try file.write(oversized))
        XCTAssertEqual(try file.read(), before)
        try oversized.write(to: url)
        XCTAssertThrowsError(try file.read())
        try file.write(nil)
        XCTAssertNil(try file.read())
    }

    func testFallbackRejectsHardlinksAndReparsePointsAtEveryDepth() throws {
        let target = root.appendingPathComponent("real/nested/token")
        let original = FallbackCredentialFile(url: target)
        try original.write(Fixtures.alpha)
        let hardlink = root.appendingPathComponent("real/nested/hardlink")
        let linked = FallbackCredentialFile(url: hardlink)
        let created = nativePath(hardlink).withCString(encodedAs: UTF16.self) { name in
            nativePath(target).withCString(encodedAs: UTF16.self) { CreateHardLinkW(name, $0, nil) }
        }
        guard created else { throw nativeFailure() }
        XCTAssertThrowsError(try linked.read())
        XCTAssertThrowsError(try linked.write(Fixtures.beta))
        XCTAssertThrowsError(try linked.write(nil))
        XCTAssertEqual(try Data(contentsOf: target), Fixtures.alpha)
        try FileManager.default.removeItem(at: hardlink)
        let junction = root.appendingPathComponent("junction")
        try createJunction(junction, destination: root.appendingPathComponent("real"))
        defer { removeJunction(junction) }
        for path in ["junction", "junction/nested", "junction/nested/token"] {
            let file = FallbackCredentialFile(url: root.appendingPathComponent(path))
            XCTAssertThrowsError(try file.read())
            XCTAssertThrowsError(try file.write(Fixtures.beta))
            XCTAssertThrowsError(try file.write(nil))
        }
        XCTAssertThrowsError(try DPAPICredentialFile(url: junction.appendingPathComponent("nested/vault")).write(Fixtures.beta))
        XCTAssertEqual(try original.read(), Fixtures.alpha)
    }

    func testFileLockIsNonblockingAndReleasedOnDeinit() throws {
        let directory = root.appendingPathComponent("private")
        var first: FileLock? = FileLock(directory: directory)
        let second = FileLock(directory: directory)
        try first!.acquire()
        XCTAssertThrowsError(try first!.acquire())
        let start = Date()
        XCTAssertThrowsError(try second.acquire())
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        first = nil
        try second.acquire()
        second.release()
        second.release()
        try assertPrivateACL(directory.appendingPathComponent("operation.lock"))
        let linked = root.appendingPathComponent("linked")
        try createJunction(linked, destination: directory)
        defer { removeJunction(linked) }
        XCTAssertThrowsError(try FileLock(directory: linked).acquire())
        let hardlink = root.appendingPathComponent("lock-hardlink")
        let created = nativePath(hardlink).withCString(encodedAs: UTF16.self) { name in
            nativePath(directory.appendingPathComponent("operation.lock")).withCString(encodedAs: UTF16.self) {
                CreateHardLinkW(name, $0, nil)
            }
        }
        guard created else { throw nativeFailure() }
        XCTAssertThrowsError(try second.acquire())
    }

    func testFileLockExcludesAnotherProcessAndSurvivesItsCrash() throws {
        let directory = root.appendingPathComponent("child-lock")
        let ready = root.appendingPathComponent("ready")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["AgyCoreTests.WindowsStorageTests/testLockChildProcess"]
        var environment = ProcessInfo.processInfo.environment
        environment["AGY_SWITCHER_NATIVE_LOCK_TEST"] = directory.path
        child.environment = environment
        child.standardOutput = Pipe()
        child.standardError = Pipe()
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(15)
        while child.isRunning && Date() < deadline && !FileManager.default.fileExists(atPath: ready.path) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "The isolated child must acquire its lock")
        guard child.isRunning, FileManager.default.fileExists(atPath: ready.path) else { return }
        let contender = FileLock(directory: directory)
        XCTAssertThrowsError(try contender.acquire())
        child.terminate()
        child.waitUntilExit()
        try contender.acquire()
        contender.release()
    }

    func testLockChildProcess() throws {
        guard let path = ProcessInfo.processInfo.environment["AGY_SWITCHER_NATIVE_LOCK_TEST"] else { return }
        let directory = URL(fileURLWithPath: path)
        let lock = FileLock(directory: directory)
        try lock.acquire()
        defer { lock.release() }
        try Data([1]).write(to: directory.deletingLastPathComponent().appendingPathComponent("ready"))
        Sleep(30_000)
    }

    private func withNativeCredential(_ body: (UnsafeMutablePointer<CREDENTIALW>) throws -> Void) throws {
        var pointer: UnsafeMutablePointer<CREDENTIALW>?
        let target = service + ":antigravity.test"
        let found = target.withCString(encodedAs: UTF16.self) { CredReadW($0, DWORD(CRED_TYPE_GENERIC), 0, &pointer) }
        guard found, let pointer else { throw nativeFailure() }
        defer { CredFree(pointer) }
        try body(pointer)
    }

    private func assertPrivateACL(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let handle = nativePath(url).withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(READ_CONTROL), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                        DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { throw nativeFailure() }
        defer { CloseHandle(handle) }
        var owner: PSID?
        var dacl: PACL?
        var descriptor: PSECURITY_DESCRIPTOR?
        let status = GetSecurityInfo(handle, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION),
                                     &owner, nil, &dacl, nil, &descriptor)
        guard status == ERROR_SUCCESS, let descriptor, let dacl, let owner else { throw nativeFailure() }
        defer { LocalFree(descriptor) }
        var control: SECURITY_DESCRIPTOR_CONTROL = 0
        var revision: DWORD = 0
        guard GetSecurityDescriptorControl(descriptor, &control, &revision) else { throw nativeFailure() }
        XCTAssertNotEqual(control & SECURITY_DESCRIPTOR_CONTROL(SE_DACL_PROTECTED), 0, file: file, line: line)
        XCTAssertEqual(dacl.pointee.AceCount, 1, file: file, line: line)
        var rawACE: LPVOID?
        guard GetAce(dacl, 0, &rawACE), let rawACE,
              let offset = MemoryLayout<ACCESS_ALLOWED_ACE>.offset(of: \.SidStart) else { throw nativeFailure() }
        let ace = rawACE.load(as: ACCESS_ALLOWED_ACE.self)
        XCTAssertEqual(ace.Header.AceType, BYTE(ACCESS_ALLOWED_ACE_TYPE), file: file, line: line)
        let fullFileAccess = DWORD(STANDARD_RIGHTS_REQUIRED) | DWORD(SYNCHRONIZE) | 0x1ff
        XCTAssertEqual(ace.Mask, fullFileAccess, file: file, line: line)
        XCTAssertTrue(EqualSid(owner, rawACE.advanced(by: offset)), file: file, line: line)
    }

    private func createJunction(_ url: URL, destination: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let handle = nativePath(url).withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(GENERIC_WRITE), 0, nil, DWORD(OPEN_EXISTING),
                        DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { throw nativeFailure() }
        defer { CloseHandle(handle) }
        let substitute = Array(("\\??\\" + nativePath(destination)).utf16)
        let printable = Array(nativePath(destination).utf16)
        let pathBytes = (substitute.count + printable.count + 2) * 2
        // REPARSE_DATA_BUFFER's mount-point payload contains four WORD offsets.
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        append(UInt32(0xa0000003))
        append(UInt16(8 + pathBytes))
        append(UInt16(0))
        append(UInt16(0))
        append(UInt16(substitute.count * 2))
        append(UInt16((substitute.count + 1) * 2))
        append(UInt16(printable.count * 2))
        for unit in substitute + [0] + printable + [0] { append(unit) }
        var returned: DWORD = 0
        let succeeded = data.withUnsafeMutableBytes {
            DeviceIoControl(handle, FSCTL_SET_REPARSE_POINT, $0.baseAddress, DWORD($0.count), nil, 0, &returned, nil)
        }
        guard succeeded else { throw nativeFailure() }
    }

    private func removeJunction(_ url: URL) {
        _ = nativePath(url).withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
    }

    private func nativePath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { String(cString: $0!) }.replacingOccurrences(of: "/", with: "\\")
    }

    private func nativeFailure() -> NSError {
        NSError(domain: "Win32", code: Int(GetLastError()))
    }
}
#endif
