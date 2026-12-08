import Foundation

enum CLIProcessPlatform: Equatable, Sendable {
    case macOS
    case windows
}

enum BlockingMessageMode: Equatable, Sendable {
    case abort
    case waiting
}

enum BlockingProcessKind: Equatable, Hashable, Sendable {
    case cli
    case otherInstallation
    case desktop
}

enum CLIProcessOrigin: Equatable, Hashable, Sendable {
    case hostApp(String)
    case shellInApp(shell: String, app: String)
    case shell(String)
    case parent(String)
    case background
}

struct CLIProcessInfo: Equatable, Hashable, Sendable {
    let pid: UInt64
    let path: String
    let origin: CLIProcessOrigin?

    init(pid: UInt64, path: String, origin: CLIProcessOrigin? = nil) {
        self.pid = pid
        self.path = path
        self.origin = origin
    }
}

struct DesktopStopWaitPolicy: Equatable, Sendable {
    let waitForBlockers: Bool
    let stopTimeout: Duration?
    let desktopNoticeDelay: Duration
    let updateThrottle: Duration

    static func failOnTimeout(
        timeout: Duration = .seconds(25)
    ) -> DesktopStopWaitPolicy {
        DesktopStopWaitPolicy(
            waitForBlockers: false,
            stopTimeout: timeout,
            desktopNoticeDelay: .seconds(5),
            updateThrottle: .seconds(2)
        )
    }

    static func waitUntilCleared(
        desktopNoticeDelay: Duration = .seconds(5),
        updateThrottle: Duration = .seconds(2)
    ) -> DesktopStopWaitPolicy {
        DesktopStopWaitPolicy(
            waitForBlockers: true,
            stopTimeout: nil,
            desktopNoticeDelay: desktopNoticeDelay,
            updateThrottle: updateThrottle
        )
    }
}

struct StopWaitTracker {
    let updateThrottle: Duration
    private var lastKind: BlockingProcessKind?
    private var lastPIDs: [UInt64] = []
    private var lastReportedAt: Duration?
    private var lastExternalKind: BlockingProcessKind?
    private var reportedDesktopWait = false

    init(updateThrottle: Duration = .seconds(2)) {
        self.updateThrottle = updateThrottle
    }

    mutating func update(
        kind: BlockingProcessKind,
        processes: [CLIProcessInfo],
        elapsed: Duration,
        platform: CLIProcessPlatform
    ) -> String? {
        let sorted = CLIProcessConflictFormatter.deduplicatedSorted(processes)
        let pids = sorted.map(\.pid)
        if lastKind == kind {
            if lastPIDs == pids { return nil }
            if let lastReportedAt, elapsed - lastReportedAt < updateThrottle {
                return nil
            }
        }

        lastKind = kind
        lastPIDs = pids
        lastReportedAt = elapsed
        switch kind {
        case .cli, .otherInstallation:
            lastExternalKind = kind
        case .desktop:
            reportedDesktopWait = true
        }

        switch kind {
        case .cli:
            return CLIProcessConflictFormatter.message(for: sorted, platform: platform, mode: .waiting)
        case .otherInstallation:
            return CLIProcessConflictFormatter.otherInstallationMessage(for: sorted, platform: platform, mode: .waiting)
        case .desktop:
            return CLIProcessConflictFormatter.desktopWaitingMessage(for: sorted, platform: platform)
        }
    }

    mutating func notifyExternalBlockerCleared() -> String? {
        guard let external = lastExternalKind else { return nil }
        lastExternalKind = nil
        if lastKind == .cli || lastKind == .otherInstallation {
            lastKind = nil
            lastPIDs = []
            lastReportedAt = nil
        }
        switch external {
        case .cli:
            return "agy 进程已退出，正在继续操作..."
        case .otherInstallation:
            return "另一位置的 Antigravity 已退出，正在继续操作..."
        case .desktop:
            return nil
        }
    }

    mutating func notifyAllCleared() -> String? {
        guard reportedDesktopWait else { return nil }
        reportedDesktopWait = false
        lastKind = nil
        lastPIDs = []
        lastReportedAt = nil
        return "Antigravity 及相关后台进程已退出，正在继续执行..."
    }
}

enum CLIProcessConflictFormatter {
    static let maxListedProcesses = 5
    private static let waitFooter = "等待上述进程退出后将自动继续（按 Ctrl+C 取消）..."
    private static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu", "pwsh", "tmux", "screen"
    ]

    static func outermostAppBundleName(in path: String) -> String? {
        let components = path.split(separator: "/")
        for (index, component) in components.enumerated() {
            if component.hasSuffix(".app"),
               component.count > 4,
               index + 1 < components.count,
               components[index + 1] == "Contents" {
                return String(component)
            }
        }
        return nil
    }

    static func resolveOrigin(
        initialParentPID: UInt64,
        ancestorPaths: [String],
        reachedInit: Bool
    ) -> CLIProcessOrigin? {
        if initialParentPID == 0 { return nil }
        if initialParentPID == 1 { return .background }

        var directParent: String?
        var shell: String?
        var hostApp: String?

        for rawPath in ancestorPaths {
            let executable = executableName(in: rawPath)
            if executable == "launchd" {
                if directParent == nil && shell == nil && hostApp == nil {
                    return .background
                }
                break
            }
            if directParent == nil && !executable.isEmpty {
                directParent = executable
            }
            if shell == nil && shellNames.contains(executable.lowercased()) {
                shell = executable
            }
            if hostApp == nil, let bundle = outermostAppBundleName(in: rawPath) {
                hostApp = bundle
            }
        }

        if let hostApp {
            if let shell {
                return .shellInApp(shell: shell, app: hostApp)
            }
            return .hostApp(hostApp)
        }
        if let shell {
            return .shell(shell)
        }
        if let directParent {
            return .parent(directParent)
        }
        return reachedInit ? .background : nil
    }

    static func message(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform,
        mode: BlockingMessageMode = .abort
    ) -> String {
        let sorted = deduplicatedSorted(processes)
        let retrySuffix = mode == .waiting ? "。" : "，再重试。"
        guard !sorted.isEmpty else {
            switch mode {
            case .abort:
                return """
                检测到 agy 后台进程仍在运行，为避免操作期间并发刷新登录凭据，已中止本次操作。
                请先退出正在运行 agy 的终端或关联应用（如 Antigravity IDE 及编辑器插件）后重试。
                """
            case .waiting:
                return """
                检测到 agy 后台进程仍在运行，为避免操作期间并发刷新登录凭据，正在等待其退出。
                请先退出正在运行 agy 的终端或关联应用（如 Antigravity IDE 及编辑器插件）。
                \(waitFooter)
                """
            }
        }

        let header = mode == .waiting
            ? "检测到 agy 后台进程仍在运行，为避免操作期间并发刷新登录凭据，正在等待其退出："
            : "检测到 agy 后台进程仍在运行，为避免操作期间并发刷新登录凭据，已中止本次操作："
        var lines = [header]
        appendProcessList(sorted, to: &lines)

        var hostApps: [String] = []
        var seenApps = Set<String>()
        var hasNonHostProcess = false
        var hasShellProcess = false

        for process in sorted {
            switch process.origin {
            case .hostApp(let app):
                let safeApp = sanitize(app)
                if seenApps.insert(safeApp).inserted {
                    hostApps.append(safeApp)
                }
            case .shell, .shellInApp:
                hasShellProcess = true
                hasNonHostProcess = true
            case .parent, .background, nil:
                hasNonHostProcess = true
            }
        }
        hostApps.sort()

        lines.append("处理建议：")
        if !hostApps.isEmpty {
            let appList = hostApps.joined(separator: "、")
            if hasShellProcess {
                lines.append("  1. 请先退出 \(appList)（编辑器/插件可能会在后台自动运行 agy），并关闭正在运行 agy 的终端\(mode == .waiting ? "。" : "后重试。")")
            } else if hasNonHostProcess {
                lines.append("  1. 请先退出 \(appList)（编辑器/插件可能会在后台自动运行 agy），并结束其余 agy 进程\(mode == .waiting ? "。" : "后重试。")")
            } else {
                lines.append("  1. 请先退出 \(appList)（编辑器/插件可能会在后台自动运行 agy）\(retrySuffix)")
            }
            lines.append("  2. \(killHint(for: sorted, platform: platform, lead: "若退出后仍提示占用，", processLabel: platform == .windows ? "agy.exe" : "agy", mode: mode))")
        } else if hasShellProcess {
            lines.append("  1. 请先在对应终端中退出 agy（例如按 Ctrl+C 或关闭会话）\(retrySuffix)")
            lines.append("  2. \(killHint(for: sorted, platform: platform, lead: "若确认不再需要，", processLabel: platform == .windows ? "agy.exe" : "agy", mode: mode))")
        } else {
            lines.append("  1. 请先退出正在运行 agy 的终端或关联应用（如 Antigravity IDE 及编辑器插件）\(retrySuffix)")
            lines.append("  2. \(killHint(for: sorted, platform: platform, lead: "若为残留后台进程，", processLabel: platform == .windows ? "agy.exe" : "agy", mode: mode))")
        }

        if mode == .waiting {
            lines.append(waitFooter)
        }
        return lines.joined(separator: "\n")
    }

    static func otherInstallationMessage(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform,
        mode: BlockingMessageMode = .abort
    ) -> String {
        let sorted = deduplicatedSorted(processes)
        guard !sorted.isEmpty else {
            switch mode {
            case .abort:
                return "发现另一位置的 Antigravity 正在运行，请先退出后重试。"
            case .waiting:
                return """
                发现另一位置的 Antigravity 正在运行，正在等待其退出。
                \(waitFooter)
                """
            }
        }

        let header = mode == .waiting
            ? "发现另一位置的 Antigravity 正在运行，为避免并发刷新登录凭据，正在等待其退出："
            : "发现另一位置的 Antigravity 正在运行，已中止本次操作："
        var lines = [header]
        appendProcessList(sorted, to: &lines)
        lines.append("处理建议：")
        switch platform {
        case .macOS:
            lines.append("  1. 请先退出该位置的 Antigravity\(mode == .waiting ? "。" : "后重试。")")
        case .windows:
            lines.append("  1. 请先退出该位置的 Antigravity（若开启后台运行，请通过托盘菜单 Quit 退出）\(mode == .waiting ? "。" : "后重试。")")
        }
        lines.append("  2. \(killHint(for: sorted, platform: platform, lead: "若退出后仍提示占用，", processLabel: "Antigravity", mode: mode))")
        if mode == .waiting {
            lines.append(waitFooter)
        }
        return lines.joined(separator: "\n")
    }

    static func desktopWaitingMessage(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform
    ) -> String {
        let sorted = deduplicatedSorted(processes)
        guard !sorted.isEmpty else {
            return """
            Antigravity 或其后台进程尚未完全退出，正在等待其退出。
            \(waitFooter)
            """
        }
        var lines = ["Antigravity 或其后台进程尚未完全退出，正在等待其退出："]
        appendProcessList(sorted, to: &lines)
        appendDesktopHints(sorted, platform: platform, mode: .waiting, to: &lines)
        lines.append(waitFooter)
        return lines.joined(separator: "\n")
    }

    static func desktopTimeoutMessage(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform
    ) -> String {
        let sorted = deduplicatedSorted(processes)
        guard !sorted.isEmpty else {
            switch platform {
            case .macOS:
                return "等待 Antigravity 退出超时，账号未被修改。请结束正在进行的任务并退出 App 后重试。"
            case .windows:
                return "等待 Antigravity 退出超时，账号未被修改。请结束正在进行的任务，通过托盘菜单 Quit 退出 App 后重试。"
            }
        }
        var lines = ["等待 Antigravity 退出超时，账号未被修改。以下进程仍在运行："]
        appendProcessList(sorted, to: &lines)
        appendDesktopHints(sorted, platform: platform, mode: .abort, to: &lines)
        return lines.joined(separator: "\n")
    }

    static func desktopStillRunningMessage(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform
    ) -> String {
        let sorted = deduplicatedSorted(processes)
        guard !sorted.isEmpty else {
            return "Antigravity 或其后台服务仍在运行，已停止修改账号。请先退出 App 后重试。"
        }
        var lines = ["Antigravity 或其后台服务仍在运行，已停止修改账号："]
        appendProcessList(sorted, to: &lines)
        appendDesktopHints(sorted, platform: platform, mode: .abort, to: &lines)
        return lines.joined(separator: "\n")
    }

    static func deduplicatedSorted(_ processes: [CLIProcessInfo]) -> [CLIProcessInfo] {
        let ordered = processes.sorted {
            if $0.pid != $1.pid { return $0.pid < $1.pid }
            return $0.path < $1.path
        }
        var seen = Set<UInt64>()
        return ordered.filter { seen.insert($0.pid).inserted }
    }

    private static func appendProcessList(_ processes: [CLIProcessInfo], to lines: inout [String]) {
        for process in processes.prefix(maxListedProcesses) {
            let safePath = sanitize(process.path)
            let suffix = originSuffix(process.origin)
            lines.append("  - PID \(process.pid): \(safePath)\(suffix)")
        }
        if processes.count > maxListedProcesses {
            lines.append("  - ... 等共 \(processes.count) 个进程")
        }
    }

    private static func appendDesktopHints(
        _ processes: [CLIProcessInfo],
        platform: CLIProcessPlatform,
        mode: BlockingMessageMode,
        to lines: inout [String]
    ) {
        lines.append("处理建议：")
        switch platform {
        case .macOS:
            lines.append("  1. 请结束正在进行的任务并退出 Antigravity\(mode == .waiting ? "。" : "，再重试。")")
        case .windows:
            lines.append("  1. 请结束正在进行的任务，并通过系统托盘菜单的 Quit 退出 Antigravity\(mode == .waiting ? "。" : "后重试。")")
        }
        lines.append("  2. \(killHint(for: processes, platform: platform, lead: "若确认 App 已退出且为残留进程，", processLabel: "Antigravity", mode: mode))")
    }

    private static func originSuffix(_ origin: CLIProcessOrigin?) -> String {
        switch origin {
        case .hostApp(let app):
            return "（由 \(sanitize(app)) 启动）"
        case .shellInApp(let shell, let app):
            return "（由 \(sanitize(app)) 中的 \(sanitize(shell)) 启动）"
        case .shell(let shell):
            return "（由 \(sanitize(shell)) 启动）"
        case .parent(let parent):
            return "（父进程：\(sanitize(parent))）"
        case .background:
            return "（独立后台进程）"
        case nil:
            return ""
        }
    }

    private static func killHint(
        for processes: [CLIProcessInfo],
        platform: CLIProcessPlatform,
        lead: String,
        processLabel: String,
        mode: BlockingMessageMode
    ) -> String {
        guard processes.count <= maxListedProcesses else {
            let suffix = mode == .waiting ? "。" : "后重试。"
            switch platform {
            case .macOS:
                return "\(lead)请在「活动监视器」中结束 \(processLabel) 进程\(suffix)"
            case .windows:
                return "\(lead)请在「任务管理器」中结束 \(processLabel) 进程\(suffix)"
            }
        }
        switch platform {
        case .macOS:
            let pids = processes.map { String($0.pid) }.joined(separator: " ")
            return "\(lead)可手动结束进程：kill \(pids)"
        case .windows:
            let pids = processes.map { "/PID \($0.pid)" }.joined(separator: " ")
            return "\(lead)可在任务管理器中结束或运行：taskkill \(pids)"
        }
    }

    private static func executableName(in path: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        return String(normalized.split(separator: "/").last ?? "")
    }

    private static func sanitize(_ value: String) -> String {
        value.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
    }
}
