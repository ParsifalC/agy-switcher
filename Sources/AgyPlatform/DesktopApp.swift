#if os(macOS)
import AppKit
import Foundation
import Darwin
import AgyCore

public final class DesktopApp: AppLifecycle {
    public let url: URL
    private let bundleID = "com.google.antigravity"
    public init(url: URL) { self.url = url.resolvingSymlinksInPath() }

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
        try processes().contains { !DesktopProcessPaths.isCLI($0) }
    }

    public func assertStopped() async throws {
        let paths = try processes()
        try assertNoCLI(paths)
        guard paths.isEmpty else {
            throw SwitcherError.message("Antigravity 或其后台服务仍在运行，已停止修改账号。请先退出 App 后重试。")
        }
    }

    public func stop() async throws {
        _ = try version()
        try assertNoCLI(processes())
        try await MainActor.run {
            let applications = NSRunningApplication.runningApplications(withBundleIdentifier: self.bundleID)
            for app in applications {
                guard app.bundleURL?.resolvingSymlinksInPath() == self.url else {
                    throw SwitcherError.message("发现另一位置的 Antigravity 正在运行，请先退出后重试。")
                }
                guard app.terminate() else {
                    throw SwitcherError.message("Antigravity 拒绝退出，账号未被修改。请先结束任务并退出 App。")
                }
            }
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(25))
        var quietSince: ContinuousClock.Instant?
        while clock.now < deadline {
            let paths = try processes()
            try assertNoCLI(paths)
            if paths.isEmpty {
                if let quietSince, quietSince.duration(to: clock.now) >= .milliseconds(600) { return }
                if quietSince == nil { quietSince = clock.now }
            } else { quietSince = nil }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw SwitcherError.message("等待 Antigravity 退出超时，账号未被修改。请结束正在进行的任务并退出 App 后重试。")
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
            let paths = try processes()
            try assertNoCLI(paths)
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
    private func processes() throws -> Set<String> {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { throw processScanFailure }
        var pids = [pid_t](repeating: 0, count: Int(count) + 256)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard found > 0, Int(found) < pids.count else { throw processScanFailure }
        var matches = Set<String>()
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
                    matches.insert(path)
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

    private func assertNoCLI(_ paths: Set<String>) throws {
        guard !paths.contains(where: DesktopProcessPaths.isCLI) else {
            throw SwitcherError.message("agy CLI 仍在运行并可能刷新登录凭据，请先退出 agy CLI 后重试。")
        }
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
