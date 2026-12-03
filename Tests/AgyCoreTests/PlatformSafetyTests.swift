import Foundation
import XCTest
@testable import AgyPlatform

final class PlatformSafetyTests: XCTestCase {
    #if os(macOS)
    func testRelatedProcessPathsIncludeCLIAndOtherDesktopInstallations() {
        let app = URL(fileURLWithPath: "/Applications/Antigravity.app")
        for path in ["/Applications/Antigravity.app/Contents/MacOS/Antigravity",
                     "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
                     "/Users/test/Applications/Antigravity.app/Contents/MacOS/Antigravity",
                     "/Users/test/.gemini/bin/agy", "/opt/homebrew/bin/agy"] {
            XCTAssertTrue(DesktopProcessPaths.isRelated(path, installation: app), path)
        }
        for path in ["/Applications/Antigravity.app.backup/Contents/MacOS/Antigravity",
                     "/Users/test/.gemini/bin/agy-switcher", "/usr/bin/security"] {
            XCTAssertFalse(DesktopProcessPaths.isRelated(path, installation: app), path)
        }
    }

    #endif

    func testFileLockExcludesOtherInstancesAndCanBeReacquired() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agy-lock-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = FileLock(directory: directory)
        let second = FileLock(directory: directory)
        try first.acquire()
        XCTAssertThrowsError(try first.acquire())
        XCTAssertThrowsError(try second.acquire())
        first.release()
        try second.acquire()
        XCTAssertThrowsError(try first.acquire())
        second.release()
        try first.acquire()
        first.release()
        first.release()
    }

    #if os(macOS)
    func testFileLockRejectsSymbolicLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-lock-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: directory)
        XCTAssertThrowsError(try FileLock(directory: linked).acquire())
        let target = root.appendingPathComponent("other")
        try Data("unrelated".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("operation.lock"), withDestinationURL: target)
        XCTAssertThrowsError(try FileLock(directory: directory).acquire())
        XCTAssertEqual(try Data(contentsOf: target), Data("unrelated".utf8))
    }
    #endif
}
