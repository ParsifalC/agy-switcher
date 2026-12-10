import Foundation
import XCTest
@testable import AgyPlatform
#if os(Windows)
import WinSDK
#endif

final class WindowsDesktopLifecycleTests: XCTestCase {
    func testDefaultCandidatesHandleCaseInsensitiveEnvironmentAndDeduplicate() {
        let candidates = WindowsDesktopPaths.candidatePaths(environment: [
            "LocalAppData": #"C:\Users\Example User\AppData\Local"#,
            "ProgramW6432": #"C:\Program Files"#,
            "PROGRAMFILES": "c:/program files/",
            "ProgramFiles(x86)": #"C:\Program Files (x86)"#
        ])
        XCTAssertEqual(candidates.map(WindowsDesktopPaths.normalized), [
            "c:/users/example user/appdata/local/programs/antigravity",
            "c:/program files/antigravity",
            "c:/program files (x86)/antigravity"
        ])
        XCTAssertEqual(WindowsDesktopPaths.candidatePaths(environment: [:]), [])
    }

    func testOverrideIsExclusiveAndAcceptsExecutableDirectoryAndUNCPaths() {
        for path in [#"D:\Apps\Antigravity"#, #"D:\Apps\Antigravity\Antigravity.exe"#,
                     #"\\server\share\Antigravity"#, #"\\?\D:\Apps\Antigravity"#] {
            XCTAssertEqual(WindowsDesktopPaths.candidatePaths(environment: [
                "agy_desktop_path": path, "LOCALAPPDATA": #"C:\Users\test\AppData\Local"#
            ]), [path])
        }
        XCTAssertEqual(WindowsDesktopPaths.candidatePaths(environment: [
            "AGY_DESKTOP_PATH": #" "D:\My Apps\Antigravity.exe" "#
        ]), [#"D:\My Apps\Antigravity.exe"#])
    }

    func testInvalidOverrideDoesNotSilentlySelectDefaultInstallation() {
        for path in ["Antigravity", #"C:Antigravity"#, #"\Antigravity"#, #"\\server"#,
                     #"\\.\pipe\Antigravity"#, "C:/Apps\0/Antigravity", #"C:\Apps\"bad"#] {
            XCTAssertEqual(WindowsDesktopPaths.candidatePaths(environment: [
                "AGY_DESKTOP_PATH": path, "ProgramFiles": #"C:\Program Files"#
            ]), [], path)
        }
        XCTAssertEqual(WindowsDesktopPaths.candidatePaths(environment: [
            "AGY_DESKTOP_PATH": "  ", "LOCALAPPDATA": "relative", "ProgramFiles": #"C:\Program Files"#
        ]).map(WindowsDesktopPaths.normalized), ["c:/program files/antigravity"])
    }

    func testProcessPathsNormalizeSeparatorsCaseExtendedPathsAndComponents() {
        let root = #"C:\Users\Example User\AppData\Local\Programs\Antigravity"#
        for path in [root + #"\Antigravity.exe"#,
                     root.uppercased() + #"\RESOURCES\BIN\LANGUAGE_SERVER.EXE"#,
                     #"\\?\"# + root + #"\resources\helper.exe"#,
                     root + "/resources/./bin/../helper.exe"] {
            XCTAssertTrue(WindowsDesktopPaths.isWithin(path, root: root), path)
        }
        XCTAssertTrue(WindowsDesktopPaths.equal(#"\\?\UNC\Server\Share\App"#, "//server/share/app/"))
        XCTAssertTrue(WindowsDesktopPaths.equal(#"\??\C:\Apps\Antigravity"#, "c:/apps/antigravity"))
        for path in [root + ".backup/helper.exe", root + "-preview/helper.exe",
                     root + "/../Other/helper.exe", "C:/Apps/Unrelated/helper.exe"] {
            XCTAssertFalse(WindowsDesktopPaths.isWithin(path, root: root), path)
        }
    }

    func testRelatedPathsIncludeCLIAndOtherInstallationsWithoutMatchingUnrelatedServers() {
        let root = #"C:\Apps\Antigravity"#
        for path in [#"D:\Custom\Antigravity.exe"#, #"D:\Antigravity\resources\bin\language_server.exe"#,
                     #"C:\Users\test\.gemini\bin\AGY.EXE"#, #"D:\bin\agy"#,
                     root + #"\resources\helper.exe"#] {
            XCTAssertTrue(WindowsDesktopPaths.isRelated(path, installation: root), path)
        }
        for path in [#"C:\Apps\Other\language_server.exe"#, #"C:\bin\agy-switcher.exe"#,
                     #"C:\bin\agy.exe.backup"#, root + #".backup\resources\helper.exe"#,
                     #"C:\Apps\Antigravity IDE\resources\bin\language_server.exe"#] {
            XCTAssertFalse(WindowsDesktopPaths.isRelated(path, installation: root), path)
        }
        XCTAssertTrue(WindowsDesktopPaths.isRelated(#"D:\Portable\resources\helper.exe"#,
                                                   installation: root, otherInstallations: [#"D:\Portable"#]))
        XCTAssertFalse(WindowsDesktopPaths.isCLI(#"C:\bin\agy-switcher.exe"#))
    }

    func testInaccessibleProcessOnlyFailsForUnknownOrAntigravityWriterNames() {
        for name in [nil, "", "   ", "Antigravity.exe", "antigravity.exe", "language_server.exe", "AGY.EXE", "agy"] {
            XCTAssertTrue(WindowsDesktopPaths.shouldFailOnInaccessibleProcess(name: name), "\(String(describing: name))")
        }
        for name in ["powershell.exe", "Taskmgr.exe", "Code.exe", "MsMpEng.exe", "agy-switcher.exe"] {
            XCTAssertFalse(WindowsDesktopPaths.shouldFailOnInaccessibleProcess(name: name), name)
        }
    }

    func testVersionReadsRootPackageAtArchiveOffsetAndRereadsAfterUpdate() throws {
        let fixture = try WindowsDesktopFixture()
        try fixture.writeArchive(version: "2.35.2")
        XCTAssertEqual(try WindowsDesktopInstallation.version(at: fixture.root), "2.35.2")
        XCTAssertEqual(try WindowsDesktopInstallation.version(at: fixture.main), "2.35.2")
        try fixture.writeArchive(version: "2.36.0-beta.1+fixture")
        XCTAssertEqual(try WindowsDesktopInstallation.version(at: fixture.root), "2.36.0-beta.1+fixture")
    }

    func testVersionRejectsMissingFilesAndDirectoriesMasqueradingAsFiles() throws {
        for relative in ["Antigravity.exe", "resources/app.asar", "resources/bin/language_server.exe"] {
            let fixture = try WindowsDesktopFixture()
            let file = fixture.root.appendingPathComponent(relative)
            try FileManager.default.removeItem(at: file)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root), relative)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root), relative)
        }
    }

    func testVersionRejectsIncompatibleOrMalformedPackageVersions() throws {
        let fixture = try WindowsDesktopFixture()
        for version in ["1.99.0", "3.0.0", "20.1.0", "2.", "2.1", "2.bad.0", "2.0.0\n", " 2.0.0", "2.0.0 extra"] {
            try fixture.writeArchive(version: version)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root), version)
        }
        for package in [Data("{}".utf8), Data("[]".utf8), Data("not json".utf8)] {
            try fixture.writeArchive(package: package)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root))
        }
    }

    func testArchiveRejectsTruncationAndInvalidPickleLengths() throws {
        let fixture = try WindowsDesktopFixture()
        let valid = try Data(contentsOf: fixture.archive)
        for count in [0, 8, 15, valid.count - 1] {
            try valid.prefix(count).write(to: fixture.archive)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root))
        }
        for (offset, value) in [(0, UInt32(0)), (4, 4_194_305), (8, 0), (12, 0), (12, UInt32.max)] {
            var bytes = valid
            bytes.replaceSubrange(offset..<(offset + 4), with: WindowsDesktopFixture.word(value))
            try bytes.write(to: fixture.archive)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root))
        }
    }

    func testArchiveRejectsInvalidOffsetsUnpackedLinksAndMissingRootPackage() throws {
        let fixture = try WindowsDesktopFixture()
        let package = Data(#"{"version":"2.35.2"}"#.utf8)
        for entry: [String: Any] in [
            ["offset": "18446744073709551615", "size": package.count],
            ["offset": "18446744073709551616", "size": package.count],
            ["offset": "-1", "size": package.count],
            ["offset": "+10", "size": package.count],
            ["offset": "999999", "size": package.count],
            ["offset": "10", "size": 65_537],
            ["offset": "10", "size": -1],
            ["offset": "10", "size": 0],
            ["offset": "10", "size": package.count, "unpacked": true],
            ["offset": "10", "size": package.count, "link": "other/package.json"]
        ] {
            try fixture.writeArchive(package: package, entry: entry)
            XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root), "\(entry)")
        }
        try fixture.writeArchive(package: package, packageName: "nested/package.json")
        XCTAssertThrowsError(try WindowsDesktopInstallation.version(at: fixture.root))
    }

    func testReadinessRequiresMainAndServerForThreeContinuousSeconds() {
        var readiness = WindowsDesktopReadiness()
        let main: Set = [WindowsDesktopProcessIdentity(pid: 10, created: 1)]
        let server: Set = [WindowsDesktopProcessIdentity(pid: 11, created: 1)]
        XCTAssertFalse(readiness.update(main: main, servers: [], elapsed: .seconds(0)))
        XCTAssertFalse(readiness.update(main: [], servers: server, elapsed: .seconds(10)))
        XCTAssertFalse(readiness.update(main: main, servers: server, elapsed: .seconds(11)))
        XCTAssertFalse(readiness.update(main: main, servers: server, elapsed: .milliseconds(13_999)))
        XCTAssertTrue(readiness.update(main: main, servers: server, elapsed: .seconds(14)))
        XCTAssertFalse(readiness.update(main: [], servers: server, elapsed: .seconds(15)))
        XCTAssertFalse(readiness.update(main: main, servers: server, elapsed: .seconds(16)))
        XCTAssertTrue(readiness.update(main: main, servers: server, elapsed: .seconds(19)))
    }

    func testReadinessResetsWhenMainOrServerRestartsIncludingPIDReuse() {
        let first = WindowsDesktopProcessIdentity(pid: 10, created: 1)
        let reused = WindowsDesktopProcessIdentity(pid: 10, created: 2)
        let server = WindowsDesktopProcessIdentity(pid: 11, created: 1)
        let restarted = WindowsDesktopProcessIdentity(pid: 12, created: 2)
        var readiness = WindowsDesktopReadiness()
        XCTAssertFalse(readiness.update(main: [first], servers: [server], elapsed: .seconds(0)))
        XCTAssertFalse(readiness.update(main: [reused], servers: [server], elapsed: .seconds(3)))
        XCTAssertFalse(readiness.update(main: [reused], servers: [restarted], elapsed: .seconds(6)))
        XCTAssertFalse(readiness.update(main: [reused], servers: [restarted], elapsed: .seconds(8)))
        XCTAssertTrue(readiness.update(main: [reused], servers: [restarted], elapsed: .seconds(9)))
    }

    func testReadinessTracksContinuousIdentityRatherThanOverlappingRestartChains() {
        let main = WindowsDesktopProcessIdentity(pid: 10, created: 1)
        let first = WindowsDesktopProcessIdentity(pid: 11, created: 1)
        let second = WindowsDesktopProcessIdentity(pid: 12, created: 1)
        let third = WindowsDesktopProcessIdentity(pid: 13, created: 1)
        var readiness = WindowsDesktopReadiness()
        XCTAssertFalse(readiness.update(main: [main], servers: [first], elapsed: .seconds(0)))
        XCTAssertFalse(readiness.update(main: [main], servers: [first, second], elapsed: .seconds(1)))
        XCTAssertFalse(readiness.update(main: [main], servers: [second, third], elapsed: .seconds(2)))
        XCTAssertFalse(readiness.update(main: [main], servers: [third], elapsed: .seconds(3)))
        XCTAssertFalse(readiness.update(main: [main], servers: [third], elapsed: .seconds(4)))
        XCTAssertTrue(readiness.update(main: [main], servers: [third], elapsed: .seconds(5)))
    }

    #if os(Windows)
    func testWindowsPublicConstructorAndCandidatesAcceptExecutableOverride() throws {
        let fixture = try WindowsDesktopFixture()
        let app = DesktopApp(url: fixture.main)
        XCTAssertTrue(WindowsDesktopPaths.equal(app.url.path, fixture.root.resolvingSymlinksInPath().path))
        XCTAssertEqual(try app.version(), "2.35.2")
        let candidates = DesktopApp.installationCandidates(environment: ["AGY_DESKTOP_PATH": fixture.main.path])
        XCTAssertEqual(candidates, [app.url])
    }

    func testWindowsNativeSnapshotCanIdentifyCurrentProcessWithoutCommandLine() throws {
        let snapshot = try WindowsDesktopNative.processes()
        let current = try XCTUnwrap(snapshot.first { $0.identity.pid == GetCurrentProcessId() })
        XCTAssertTrue(try current.isAlive())
        XCTAssertFalse(current.path.isEmpty)
        XCTAssertGreaterThan(current.identity.created, 0)
    }
    #endif
}

private final class WindowsDesktopFixture {
    let root: URL
    var main: URL { root.appendingPathComponent("Antigravity.exe") }
    var archive: URL { root.appendingPathComponent("resources/app.asar") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-windows-desktop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("resources/bin"), withIntermediateDirectories: true)
        try Data("fixture executable".utf8).write(to: main)
        try Data("fixture server".utf8).write(to: root.appendingPathComponent("resources/bin/language_server.exe"))
        try writeArchive(version: "2.35.2")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func writeArchive(version: String) throws {
        try writeArchive(package: JSONSerialization.data(withJSONObject: ["version": version]))
    }

    func writeArchive(package: Data, entry: [String: Any]? = nil, packageName: String = "package.json") throws {
        let entry = entry ?? ["offset": "10", "size": package.count]
        let header = try JSONSerialization.data(withJSONObject: ["files": [packageName: entry]], options: .sortedKeys)
        let paddedSize = (header.count + 3) & ~3
        let headerSize = UInt32(8 + paddedSize)
        var bytes = Data()
        for value in [4, headerSize, headerSize - 4, UInt32(header.count)] { bytes.append(Self.word(value)) }
        bytes.append(header)
        bytes.append(Data(repeating: 0, count: paddedSize - header.count))
        bytes.append(Data("other file".utf8))
        bytes.append(package)
        try bytes.write(to: archive)
    }

    static func word(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
