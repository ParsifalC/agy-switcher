#if os(macOS)
import AppKit
import Foundation
import Darwin
import AgyCore

public final class DesktopApp: AppLifecycle {
    public let url: URL
    private let bundleID = "com.google.antigravity"
    private let waitPolicy: DesktopStopWaitPolicy
    private let onProgress: (@Sendable (String) -> Void)?

    public convenience init(url: URL) {
        self.init(url: url, waitPolicy: .failOnTimeout(), onProgress: nil)
    }

    init(
        url: URL,
        waitPolicy: DesktopStopWaitPolicy,
        onProgress: (@Sendable (String) -> Void)?
    ) {
        self.url = url.resolvingSymlinksInPath()
        self.waitPolicy = waitPolicy
        self.onProgress = onProgress
    }

    public func version() throws -> String {
        guard let bundle = Bundle(url: url), bundle.bundleIdentifier == bundleID,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              version.hasPrefix("2."),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Resources/bin/language_server").path),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Resources/app.asar").path) else {
            throw SwitcherError.message("未找到兼容的 Antigravity Desktop 2.x。请将新版 Desktop 安装在“应用程序”中。")
        }
        return version
    }

    public func isRunning() async throws -> Bool {
        try processes().contains { !DesktopProcessPaths.isCLI($0.path) }
    }

    public func assertStopped() async throws {
        let running = try processes()
        try assertNoCLI(running)
        let others = await otherInstallationProcesses(in: running)
        guard others.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.otherInstallationMessage(for: others, platform: .macOS, mode: .abort)
            )
        }
        guard running.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.desktopStillRunningMessage(for: desktopDetails(for: running), platform: .macOS)
            )
        }
    }

    public func stop() async throws {
        _ = try version()
        let clock = ContinuousClock()
        let loopStart = clock.now
        var requestedTermination = false
        var desktopWaitStartedAt: ContinuousClock.Instant?
        var quietSince: ContinuousClock.Instant?
        var tracker = StopWaitTracker(updateThrottle: waitPolicy.updateThrottle)

        while true {
            try Task.checkCancellation()
            let now = clock.now
            let loopElapsed = loopStart.duration(to: now)
            let running = try processes()

            let cliProcesses = running.filter { DesktopProcessPaths.isCLI($0.path) }
            if !cliProcesses.isEmpty {
                quietSince = nil
                let details = cliDetails(for: cliProcesses)
                guard waitPolicy.waitForBlockers else {
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.message(for: details, platform: .macOS, mode: .abort)
                    )
                }
                if let notice = tracker.update(kind: .cli, processes: details, elapsed: loopElapsed, platform: .macOS) {
                    onProgress?(notice)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            let otherProcesses = await otherInstallationProcesses(in: running)
            if !otherProcesses.isEmpty {
                quietSince = nil
                guard waitPolicy.waitForBlockers else {
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.otherInstallationMessage(for: otherProcesses, platform: .macOS, mode: .abort)
                    )
                }
                if let notice = tracker.update(kind: .otherInstallation, processes: otherProcesses, elapsed: loopElapsed, platform: .macOS) {
                    onProgress?(notice)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            if let resumed = tracker.notifyExternalBlockerCleared() {
                onProgress?(resumed)
            }

            if !requestedTermination {
                let terminated = try await terminateTargetApplications()
                if !terminated {
                    if waitPolicy.waitForBlockers {
                        try await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    let discovered = await otherInstallationProcesses(in: running)
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.otherInstallationMessage(for: discovered, platform: .macOS, mode: .abort)
                    )
                }
                requestedTermination = true
                desktopWaitStartedAt = clock.now
            }

            if running.isEmpty {
                if let quietSince, quietSince.duration(to: now) >= .milliseconds(600) {
                    if let cleared = tracker.notifyAllCleared() {
                        onProgress?(cleared)
                    }
                    return
                }
                if quietSince == nil { quietSince = now }
            } else {
                quietSince = nil
                let waitStart = desktopWaitStartedAt ?? now
                let desktopElapsed = waitStart.duration(to: now)
                if let timeout = waitPolicy.stopTimeout, desktopElapsed >= timeout {
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.desktopTimeoutMessage(for: desktopDetails(for: running), platform: .macOS)
                    )
                }
                if waitPolicy.waitForBlockers, desktopElapsed >= waitPolicy.desktopNoticeDelay {
                    let details = desktopDetails(for: running)
                    if let notice = tracker.update(kind: .desktop, processes: details, elapsed: loopElapsed, platform: .macOS) {
                        onProgress?(notice)
                    }
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    public func start() async throws {
        _ = try version()
        guard let main = Bundle(url: url)?.executableURL?.resolvingSymlinksInPath().path else {
            throw SwitcherError.message("无法定位 Antigravity 的主程序。")
        }
        try assertNoCLI(processes())
        let request = await MainActor.run { () -> LaunchRequest in
            let request = LaunchRequest()
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: self.url, configuration: config) { app, error in
                Task { @MainActor in
                    request.completed = true
                    request.succeeded = app != nil && error == nil
                }
            }
            return request
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        var healthySince: ContinuousClock.Instant?
        while clock.now < deadline {
            let result = await MainActor.run { (request.completed, request.succeeded) }
            if result.0 && !result.1 { throw SwitcherError.message("无法启动 Antigravity。") }
            let running = try processes()
            try assertNoCLI(running)
            let paths = Set(running.map(\.path))
            let server = url.appendingPathComponent("Contents/Resources/bin/language_server").path
            if result.1 && paths.contains(main) && paths.contains(server) {
                if let healthySince, healthySince.duration(to: clock.now) >= .seconds(3) { return }
                if healthySince == nil { healthySince = clock.now }
            } else { healthySince = nil }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw SwitcherError.message("Antigravity 或登录后台服务未能正常启动。")
    }

    // Query executable paths only. Never parse ps arguments, which may contain secrets.
    private func processes() throws -> [RunningProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { throw processScanFailure }
        var pids = [pid_t](repeating: 0, count: Int(count) + 256)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard found > 0, Int(found) < pids.count else { throw processScanFailure }
        var matches: [RunningProcess] = []
        for pid in pids.prefix(min(Int(found), pids.count)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            if read == size, info.pbi_uid != getuid() { continue }
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            if length > 0 {
                let path = String(cString: buffer)
                if DesktopProcessPaths.isRelated(path, installation: url) {
                    guard read == size else { throw processScanFailure }
                    let parentPID = info.pbi_ppid <= UInt32(Int32.max) ? pid_t(info.pbi_ppid) : 0
                    matches.append(RunningProcess(pid: pid, parentPID: parentPID, path: path))
                }
            } else if errno != ESRCH && errno != ENOENT {
                // Other users may have inaccessible processes, but this user can own
                // credential writers. A failed lookup of our own process must stop a switch.
                if read == size, info.pbi_uid == getuid(), info.pbi_status != SZOMB {
                    throw processScanFailure
                }
            }
        }
        return matches
    }

    private func assertNoCLI(_ running: [RunningProcess]) throws {
        let cliProcesses = running.filter { DesktopProcessPaths.isCLI($0.path) }
        guard cliProcesses.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.message(for: cliDetails(for: cliProcesses), platform: .macOS, mode: .abort)
            )
        }
    }

    private func cliDetails(for cliProcesses: [RunningProcess]) -> [CLIProcessInfo] {
        cliProcesses.map { process in
            CLIProcessInfo(
                pid: UInt64(process.pid),
                path: process.path,
                origin: resolveOrigin(for: process)
            )
        }
    }

    private func desktopDetails(for running: [RunningProcess]) -> [CLIProcessInfo] {
        let mainPath = Bundle(url: url)?.executableURL?.resolvingSymlinksInPath().path
        return running.map { process in
            let isOrphan = process.parentPID == 1 && process.path != mainPath
            return CLIProcessInfo(
                pid: UInt64(process.pid),
                path: process.path,
                origin: isOrphan ? .background : nil
            )
        }
    }

    private func otherInstallationProcesses(in running: [RunningProcess]) async -> [CLIProcessInfo] {
        let prefix = url.path + "/Contents/"
        var results = running
            .filter { !DesktopProcessPaths.isCLI($0.path) && !$0.path.hasPrefix(prefix) }
            .map { CLIProcessInfo(pid: UInt64($0.pid), path: $0.path) }

        let otherApps: [CLIProcessInfo] = await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: self.bundleID).compactMap { app in
                guard app.bundleURL?.resolvingSymlinksInPath() != self.url, app.processIdentifier > 0 else {
                    return nil
                }
                let path = app.executableURL?.resolvingSymlinksInPath().path
                    ?? app.bundleURL?.resolvingSymlinksInPath().path
                    ?? "Antigravity.app"
                return CLIProcessInfo(pid: UInt64(app.processIdentifier), path: path)
            }
        }
        results.append(contentsOf: otherApps)
        return CLIProcessConflictFormatter.deduplicatedSorted(results)
    }

    private func terminateTargetApplications() async throws -> Bool {
        try await MainActor.run {
            let applications = NSRunningApplication.runningApplications(withBundleIdentifier: self.bundleID)
            for app in applications {
                guard app.bundleURL?.resolvingSymlinksInPath() == self.url else {
                    return false
                }
                guard app.terminate() else {
                    throw SwitcherError.message("Antigravity 拒绝退出，账号未被修改。请先结束任务并退出 App。")
                }
            }
            return true
        }
    }

    private func resolveOrigin(for process: RunningProcess) -> CLIProcessOrigin? {
        let initialParent = process.parentPID
        if initialParent <= 0 { return nil }
        if initialParent == 1 { return .background }

        let currentUID = getuid()
        var currentPID = initialParent
        var visited: Set<pid_t> = [process.pid]
        var ancestorPaths: [String] = []
        var reachedInit = false

        for _ in 0..<16 {
            if currentPID <= 1 {
                reachedInit = currentPID == 1
                break
            }
            guard visited.insert(currentPID).inserted else { break }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(currentPID, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == currentUID else {
                break
            }
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath(currentPID, &buffer, UInt32(buffer.count))
            if length > 0 {
                ancestorPaths.append(String(cString: buffer))
            }
            guard info.pbi_ppid <= UInt32(Int32.max) else { break }
            currentPID = pid_t(info.pbi_ppid)
        }

        return CLIProcessConflictFormatter.resolveOrigin(
            initialParentPID: UInt64(initialParent),
            ancestorPaths: ancestorPaths,
            reachedInit: reachedInit
        )
    }

    private struct RunningProcess: Hashable {
        let pid: pid_t
        let parentPID: pid_t
        let path: String
    }

    private var processScanFailure: SwitcherError {
        .message("无法确认 Antigravity 后台进程是否已退出，已停止修改账号。请检查本机进程访问权限后重试。")
    }
}

enum DesktopProcessPaths {
    static func isCLI(_ path: String) -> Bool {
        URL(fileURLWithPath: path).lastPathComponent == "agy"
    }

    static func isRelated(_ path: String, installation: URL) -> Bool {
        isCLI(path) || path.hasPrefix(installation.path + "/Contents/") ||
            path.contains("/Antigravity.app/Contents/")
    }
}

@MainActor private final class LaunchRequest {
    var completed = false
    var succeeded = false
}
#endif
