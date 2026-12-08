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

    func testOutermostAppBundleNameExtractsTopLevelApp() {
        XCTAssertEqual(
            CLIProcessConflictFormatter.outermostAppBundleName(
                in: "/Applications/Antigravity IDE.app/Contents/Frameworks/Antigravity IDE Helper (Plugin).app/Contents/MacOS/Antigravity IDE Helper (Plugin)"
            ),
            "Antigravity IDE.app"
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.outermostAppBundleName(in: "/Applications/iTerm.app/Contents/MacOS/iTerm2"),
            "iTerm.app"
        )
        XCTAssertNil(CLIProcessConflictFormatter.outermostAppBundleName(in: "/Users/test/.gemini/bin/agy"))
        XCTAssertNil(CLIProcessConflictFormatter.outermostAppBundleName(in: "/.app/Contents/MacOS/x"))
        XCTAssertNil(CLIProcessConflictFormatter.outermostAppBundleName(in: "/tmp/fake.app/bin/x"))
    }

    func testResolveOriginClassifiesHostAppShellAndBackground() {
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(
                initialParentPID: 31552,
                ancestorPaths: [
                    "/Applications/Antigravity IDE.app/Contents/Frameworks/Antigravity IDE Helper (Plugin).app/Contents/MacOS/Antigravity IDE Helper (Plugin)",
                    "/Applications/Antigravity IDE.app/Contents/MacOS/Electron"
                ],
                reachedInit: true
            ),
            .hostApp("Antigravity IDE.app")
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(
                initialParentPID: 200,
                ancestorPaths: [
                    "/usr/local/bin/node",
                    "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"
                ],
                reachedInit: true
            ),
            .hostApp("Visual Studio Code.app")
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(
                initialParentPID: 300,
                ancestorPaths: [
                    "/bin/zsh",
                    "/Applications/Antigravity IDE.app/Contents/Frameworks/Antigravity IDE Helper.app/Contents/MacOS/Antigravity IDE Helper"
                ],
                reachedInit: true
            ),
            .shellInApp(shell: "zsh", app: "Antigravity IDE.app")
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(
                initialParentPID: 400,
                ancestorPaths: ["/bin/zsh"],
                reachedInit: false
            ),
            .shell("zsh")
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(
                initialParentPID: 500,
                ancestorPaths: ["/usr/local/bin/node"],
                reachedInit: false
            ),
            .parent("node")
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(initialParentPID: 1, ancestorPaths: [], reachedInit: true),
            .background
        )
        XCTAssertEqual(
            CLIProcessConflictFormatter.resolveOrigin(initialParentPID: 42, ancestorPaths: ["/sbin/launchd"], reachedInit: true),
            .background
        )
        XCTAssertNil(
            CLIProcessConflictFormatter.resolveOrigin(initialParentPID: 0, ancestorPaths: [], reachedInit: false)
        )
    }

    func testCLIConflictMessageFormatsHostAppTerminalTruncationAndWindows() {
        let hostMessage = CLIProcessConflictFormatter.message(
            for: [CLIProcessInfo(pid: 31591, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app"))],
            platform: .macOS
        )
        XCTAssertTrue(hostMessage.contains("PID 31591: /Users/test/.gemini/bin/agy（由 Antigravity IDE.app 启动）"))
        XCTAssertTrue(hostMessage.contains("请先退出 Antigravity IDE.app"))
        XCTAssertTrue(hostMessage.contains("kill 31591"))

        let shellMessage = CLIProcessConflictFormatter.message(
            for: [CLIProcessInfo(pid: 1234, path: "/Users/test/.gemini/bin/agy", origin: .shellInApp(shell: "zsh", app: "iTerm.app"))],
            platform: .macOS
        )
        XCTAssertTrue(shellMessage.contains("（由 iTerm.app 中的 zsh 启动）"))
        XCTAssertTrue(shellMessage.contains("对应终端中退出 agy"))
        XCTAssertFalse(shellMessage.contains("请先退出 iTerm.app"))

        let mixedMessage = CLIProcessConflictFormatter.message(
            for: [
                CLIProcessInfo(pid: 20, path: "/opt/bin/agy", origin: .shell("zsh")),
                CLIProcessInfo(pid: 10, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app")),
                CLIProcessInfo(pid: 10, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app"))
            ],
            platform: .macOS
        )
        XCTAssertTrue(mixedMessage.contains("请先退出 Antigravity IDE.app"))
        XCTAssertTrue(mixedMessage.contains("并关闭正在运行 agy 的终端后重试"))
        XCTAssertTrue(mixedMessage.contains("kill 10 20"))

        let many = (1...6).map { CLIProcessInfo(pid: UInt64($0 * 100), path: "/Users/test/.gemini/bin/agy", origin: .background) }
        let truncatedMac = CLIProcessConflictFormatter.message(for: many, platform: .macOS)
        XCTAssertTrue(truncatedMac.contains("等共 6 个进程"))
        XCTAssertTrue(truncatedMac.contains("活动监视器"))
        XCTAssertFalse(truncatedMac.contains("PID 600:"))

        let windowsSingle = CLIProcessConflictFormatter.message(
            for: [CLIProcessInfo(pid: 4200, path: #"C:\Users\test\.gemini\bin\agy.exe"#)],
            platform: .windows
        )
        XCTAssertTrue(windowsSingle.contains(#"PID 4200: C:\Users\test\.gemini\bin\agy.exe"#))
        XCTAssertTrue(windowsSingle.contains("taskkill /PID 4200"))

        let windowsMany = CLIProcessConflictFormatter.message(for: many, platform: .windows)
        XCTAssertTrue(windowsMany.contains("任务管理器"))

        let sanitized = CLIProcessConflictFormatter.message(
            for: [CLIProcessInfo(pid: 77, path: "/tmp/bad\nline/agy", origin: .parent("sh\u{1b}x"))],
            platform: .macOS
        )
        XCTAssertTrue(sanitized.contains("PID 77: /tmp/bad line/agy（父进程：sh x）"))

        let mixedBgMessage = CLIProcessConflictFormatter.message(
            for: [
                CLIProcessInfo(pid: 20, path: "/opt/bin/agy", origin: .background),
                CLIProcessInfo(pid: 10, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app"))
            ],
            platform: .macOS
        )
        XCTAssertTrue(mixedBgMessage.contains("并结束其余 agy 进程后重试"))

        let waitingMessage = CLIProcessConflictFormatter.message(
            for: [CLIProcessInfo(pid: 31591, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app"))],
            platform: .macOS,
            mode: .waiting
        )
        XCTAssertTrue(waitingMessage.contains("正在等待其退出"))
        XCTAssertTrue(waitingMessage.contains("按 Ctrl+C 取消"))
        XCTAssertFalse(waitingMessage.contains("已中止本次操作"))

        let fallback = CLIProcessConflictFormatter.message(for: [], platform: .macOS)
        XCTAssertTrue(fallback.contains("Antigravity IDE"))
    }

    func testDesktopTimeoutStillRunningAndOtherInstallationMessages() {
        let orphan = CLIProcessInfo(
            pid: 7362,
            path: "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper",
            origin: .background
        )
        let macTimeout = CLIProcessConflictFormatter.desktopTimeoutMessage(for: [orphan], platform: .macOS)
        XCTAssertTrue(macTimeout.contains("等待 Antigravity 退出超时"))
        XCTAssertTrue(macTimeout.contains("PID 7362:"))
        XCTAssertTrue(macTimeout.contains("独立后台进程"))
        XCTAssertTrue(macTimeout.contains("kill 7362"))

        let macStillRunning = CLIProcessConflictFormatter.desktopStillRunningMessage(for: [orphan], platform: .macOS)
        XCTAssertTrue(macStillRunning.contains("Antigravity 或其后台服务仍在运行"))
        XCTAssertTrue(macStillRunning.contains("PID 7362:"))

        let macWaiting = CLIProcessConflictFormatter.desktopWaitingMessage(for: [orphan], platform: .macOS)
        XCTAssertTrue(macWaiting.contains("尚未完全退出"))
        XCTAssertTrue(macWaiting.contains("PID 7362:"))
        XCTAssertTrue(macWaiting.contains("按 Ctrl+C 取消"))

        let winTimeout = CLIProcessConflictFormatter.desktopTimeoutMessage(
            for: [CLIProcessInfo(pid: 4200, path: #"C:\Apps\Antigravity\Antigravity.exe"#)],
            platform: .windows
        )
        XCTAssertTrue(winTimeout.contains("PID 4200:"))
        XCTAssertTrue(winTimeout.contains("Quit"))
        XCTAssertTrue(winTimeout.contains("taskkill /PID 4200"))

        let otherWaiting = CLIProcessConflictFormatter.otherInstallationMessage(
            for: [CLIProcessInfo(pid: 8888, path: "/Users/test/Applications/Antigravity.app/Contents/MacOS/Antigravity")],
            platform: .macOS,
            mode: .waiting
        )
        XCTAssertTrue(otherWaiting.contains("另一位置的 Antigravity"))
        XCTAssertTrue(otherWaiting.contains("PID 8888:"))
        XCTAssertTrue(otherWaiting.contains("按 Ctrl+C 取消"))

        let many = (1...6).map { CLIProcessInfo(pid: UInt64($0), path: "/Applications/Antigravity.app/Contents/Helper") }
        let truncatedTimeout = CLIProcessConflictFormatter.desktopTimeoutMessage(for: many, platform: .macOS)
        XCTAssertTrue(truncatedTimeout.contains("等共 6 个进程"))
        XCTAssertTrue(truncatedTimeout.contains("活动监视器"))
        XCTAssertTrue(CLIProcessConflictFormatter.desktopTimeoutMessage(for: [], platform: .windows).contains("Quit"))
    }

    func testStopWaitTrackerDeduplicatesThrottlesAndReportsRecovery() {
        var tracker = StopWaitTracker(updateThrottle: .seconds(2))
        let cli1 = CLIProcessInfo(pid: 100, path: "/Users/test/.gemini/bin/agy", origin: .hostApp("Antigravity IDE.app"))
        let cli2 = CLIProcessInfo(pid: 200, path: "/Users/test/.gemini/bin/agy", origin: .shell("zsh"))
        let helper1 = CLIProcessInfo(pid: 7001, path: "/Applications/Antigravity.app/Contents/MacOS/Antigravity")
        let helper2 = CLIProcessInfo(pid: 7362, path: "/Applications/Antigravity.app/Contents/Helper", origin: .background)

        // First CLI notice emits immediately; identical PIDs are deduplicated.
        XCTAssertNotNil(tracker.update(kind: .cli, processes: [cli1, cli2], elapsed: .seconds(0), platform: .macOS))
        XCTAssertNil(tracker.update(kind: .cli, processes: [cli2, cli1], elapsed: .seconds(5), platform: .macOS))

        // Recovery fires once after external blocker clears.
        let cliCleared = tracker.notifyExternalBlockerCleared()
        XCTAssertEqual(cliCleared, "agy 进程已退出，正在继续操作...")
        XCTAssertNil(tracker.notifyExternalBlockerCleared())
        // Desktop never printed a wait notice, so all-cleared stays silent.
        XCTAssertNil(tracker.notifyAllCleared())

        // Desktop wait notice throttles rapid PID churn and emits settled list after throttle window.
        let firstDesktop = tracker.update(kind: .desktop, processes: [helper1, helper2], elapsed: .seconds(10), platform: .macOS)
        XCTAssertTrue(firstDesktop?.contains("PID 7001:") == true)
        XCTAssertNil(tracker.update(kind: .desktop, processes: [helper2], elapsed: .seconds(11), platform: .macOS))
        let updatedDesktop = tracker.update(kind: .desktop, processes: [helper2], elapsed: .seconds(12), platform: .macOS)
        XCTAssertTrue(updatedDesktop?.contains("PID 7362:") == true)
        XCTAssertFalse(updatedDesktop?.contains("PID 7001:") == true)

        // Switching blocker kind bypasses throttle immediately.
        let reenteredCLI = tracker.update(kind: .cli, processes: [cli1], elapsed: .milliseconds(12_200), platform: .macOS)
        XCTAssertTrue(reenteredCLI?.contains("PID 100:") == true)
        XCTAssertEqual(tracker.notifyExternalBlockerCleared(), "agy 进程已退出，正在继续操作...")

        // Final desktop recovery fires once.
        XCTAssertEqual(tracker.notifyAllCleared(), "Antigravity 及相关后台进程已退出，正在继续执行...")
        XCTAssertNil(tracker.notifyAllCleared())
    }
}
