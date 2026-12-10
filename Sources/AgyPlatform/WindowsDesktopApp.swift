import Foundation
import AgyCore

#if os(Windows)
import WinSDK

public final class DesktopApp: AppLifecycle {
    /// The installation directory, including when initialized with Antigravity.exe.
    public let url: URL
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
        self.url = WindowsDesktopInstallation.rootURL(url)
        self.waitPolicy = waitPolicy
        self.onProgress = onProgress
    }

    /// A nonempty override is exclusive. Invalid overrides produce no candidates.
    public static func installationCandidates(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var paths = WindowsDesktopPaths.candidatePaths(environment: environment)
        let hasOverride = environment.first { $0.key.uppercased() == "AGY_DESKTOP_PATH" }?.value
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if !hasOverride, let running = try? WindowsDesktopNative.processes() {
            var seen = Set(paths.map(WindowsDesktopPaths.normalized))
            for process in running where WindowsDesktopPaths.filename(process.path) == "antigravity.exe" {
                let dir = URL(fileURLWithPath: process.path).deletingLastPathComponent().path
                if seen.insert(WindowsDesktopPaths.normalized(dir)).inserted {
                    paths.append(dir)
                }
            }
        }
        return paths.map {
            WindowsDesktopInstallation.rootURL(URL(fileURLWithPath: $0))
        }
    }

    public func version() throws -> String {
        try WindowsDesktopInstallation.version(at: url)
    }

    public func isRunning() async throws -> Bool {
        try processes().contains { !WindowsDesktopPaths.isCLI($0.path) }
    }

    public func assertStopped() async throws {
        let running = try processes()
        try assertSelectedInstallation(running)
        guard running.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.desktopStillRunningMessage(for: processDetails(for: running), platform: .windows)
            )
        }
    }

    public func stop() async throws {
        _ = try version()
        let clock = ContinuousClock()
        let loopStart = clock.now
        var requestedClose = false
        var desktopWaitStartedAt: ContinuousClock.Instant?
        var quietSince: ContinuousClock.Instant?
        var tracker = StopWaitTracker(updateThrottle: waitPolicy.updateThrottle)

        while true {
            try Task.checkCancellation()
            let now = clock.now
            let loopElapsed = loopStart.duration(to: now)
            let running = try processes()

            let cliProcesses = running.filter { WindowsDesktopPaths.isCLI($0.path) }
            if !cliProcesses.isEmpty {
                quietSince = nil
                let details = processDetails(for: cliProcesses)
                guard waitPolicy.waitForBlockers else {
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.message(for: details, platform: .windows, mode: .abort)
                    )
                }
                if let notice = tracker.update(kind: .cli, processes: details, elapsed: loopElapsed, platform: .windows) {
                    onProgress?(notice)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            let otherProcesses = running.filter { !WindowsDesktopPaths.isWithin($0.path, root: url.path) }
            if !otherProcesses.isEmpty {
                quietSince = nil
                let details = processDetails(for: otherProcesses)
                guard waitPolicy.waitForBlockers else {
                    throw SwitcherError.message(
                        CLIProcessConflictFormatter.otherInstallationMessage(for: details, platform: .windows, mode: .abort)
                    )
                }
                if let notice = tracker.update(kind: .otherInstallation, processes: details, elapsed: loopElapsed, platform: .windows) {
                    onProgress?(notice)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            if let resumed = tracker.notifyExternalBlockerCleared() {
                onProgress?(resumed)
            }

            if !requestedClose {
                let main = running.filter { WindowsDesktopPaths.equal($0.path, mainURL.path) }
                try WindowsDesktopNative.closeWindows(of: main)
                requestedClose = true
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
                        CLIProcessConflictFormatter.desktopTimeoutMessage(for: processDetails(for: running), platform: .windows)
                    )
                }
                if waitPolicy.waitForBlockers, desktopElapsed >= waitPolicy.desktopNoticeDelay {
                    let details = processDetails(for: running)
                    if let notice = tracker.update(kind: .desktop, processes: details, elapsed: loopElapsed, platform: .windows) {
                        onProgress?(notice)
                    }
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    public func start() async throws {
        _ = try version()
        let running = try processes()
        try assertSelectedInstallation(running)
        let existingMain = running.filter { WindowsDesktopPaths.equal($0.path, mainURL.path) }
        let windows = try WindowsDesktopNative.windows(of: existingMain)
        var mainIdentities = Set(existingMain.filter { process in
            windows.contains { $0.processID == process.identity.pid }
        }.map(\.identity))
        // Electron helpers share the executable name. A launch handle or a
        // pre-existing top-level window identifies the actual main process.
        var launched: WindowsDesktopProcess?
        if mainIdentities.isEmpty {
            let process = try WindowsDesktopNative.launch(executable: mainURL, directory: url)
            launched = process
            mainIdentities.insert(process.identity)
        }

        let clock = ContinuousClock()
        let began = clock.now
        let deadline = began.advanced(by: .seconds(45))
        var readiness = WindowsDesktopReadiness()
        while clock.now < deadline {
            try Task.checkCancellation()
            if let launched, try !launched.isAlive() { throw WindowsDesktopNative.launchFailure }
            let current = try processes()
            try assertSelectedInstallation(current)
            let mains = Set(current.filter {
                WindowsDesktopPaths.equal($0.path, mainURL.path) && mainIdentities.contains($0.identity)
            }.map(\.identity))
            let servers = Set(current.filter {
                WindowsDesktopPaths.equal($0.path, serverURL.path)
            }.map(\.identity))
            if readiness.update(main: mains, servers: servers, elapsed: began.duration(to: clock.now)) { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw SwitcherError.message("Antigravity 或登录后台服务未能正常启动。")
    }

    private var mainURL: URL { url.appendingPathComponent("Antigravity.exe") }
    private var serverURL: URL { url.appendingPathComponent("resources/bin/language_server.exe") }

    private func processes() throws -> [WindowsDesktopProcess] {
        let all = try WindowsDesktopNative.processes()
        // Scan default roots even when an override selected a different copy.
        let environment = ProcessInfo.processInfo.environment.filter { $0.key.uppercased() != "AGY_DESKTOP_PATH" }
        var roots = Self.installationCandidates(environment: environment).map(\.path)
        for process in all {
            if WindowsDesktopPaths.filename(process.path) == "antigravity.exe" {
                roots.append(URL(fileURLWithPath: process.path).deletingLastPathComponent().path)
            } else if WindowsDesktopPaths.normalized(process.path).hasSuffix("/resources/bin/language_server.exe") {
                let root = URL(fileURLWithPath: process.path)
                    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                if WindowsDesktopInstallation.hasLayout(at: root) { roots.append(root.path) }
            }
        }
        return all.filter { WindowsDesktopPaths.isRelated($0.path, installation: url.path, otherInstallations: roots) }
    }

    private func processDetails(for processes: [WindowsDesktopProcess]) -> [CLIProcessInfo] {
        processes.map { CLIProcessInfo(pid: UInt64($0.identity.pid), path: $0.path) }
    }

    private func assertNoCLI(_ processes: [WindowsDesktopProcess]) throws {
        let cliProcesses = processes.filter { WindowsDesktopPaths.isCLI($0.path) }
        guard cliProcesses.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.message(for: processDetails(for: cliProcesses), platform: .windows, mode: .abort)
            )
        }
    }

    private func assertSelectedInstallation(_ processes: [WindowsDesktopProcess]) throws {
        try assertNoCLI(processes)
        let others = processes.filter { !WindowsDesktopPaths.isWithin($0.path, root: url.path) }
        guard others.isEmpty else {
            throw SwitcherError.message(
                CLIProcessConflictFormatter.otherInstallationMessage(for: processDetails(for: others), platform: .windows, mode: .abort)
            )
        }
    }
}

final class WindowsDesktopProcess {
    let handle: HANDLE
    let identity: WindowsDesktopProcessIdentity
    let path: String

    init(handle: HANDLE, pid: DWORD, path: String) throws {
        var created = FILETIME()
        var exited = FILETIME()
        var kernel = FILETIME()
        var user = FILETIME()
        guard GetProcessTimes(handle, &created, &exited, &kernel, &user) else {
            throw WindowsDesktopNative.scanFailure
        }
        self.handle = handle
        self.path = path
        self.identity = WindowsDesktopProcessIdentity(
            pid: pid, created: UInt64(created.dwHighDateTime) << 32 | UInt64(created.dwLowDateTime))
    }

    deinit { CloseHandle(handle) }

    func isAlive() throws -> Bool {
        switch WaitForSingleObject(handle, 0) {
        case DWORD(WAIT_TIMEOUT): return true
        case DWORD(WAIT_OBJECT_0): return false
        default: throw WindowsDesktopNative.scanFailure
        }
    }
}

enum WindowsDesktopNative {
    static var scanFailure: SwitcherError {
        .message("无法确认 Antigravity 后台进程是否已退出，已停止修改账号。请检查本机进程访问权限后重试。")
    }
    static var launchFailure: SwitcherError { .message("无法启动 Antigravity。") }

    // Swift 6.2.3's WinSDK module map omits wtsapi32.h. Resolve these two
    // documented exports from System32. Windows x64/ARM64 use the C ABI.
    private typealias EnumerateProcesses = @convention(c) (
        HANDLE?, DWORD, DWORD, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<DWORD>?
    ) -> Int32
    private typealias FreeMemory = @convention(c) (UnsafeMutableRawPointer?) -> Void

    static func processes() throws -> [WindowsDesktopProcess] {
        let owner = try userSID(of: GetCurrentProcess())
        let library = "wtsapi32.dll".withCString(encodedAs: UTF16.self) {
            LoadLibraryExW($0, nil, DWORD(LOAD_LIBRARY_SEARCH_SYSTEM32))
        }
        guard let library else { throw scanFailure }
        defer { FreeLibrary(library) }
        guard let enumerateAddress = GetProcAddress(library, "WTSEnumerateProcessesW"),
              let freeAddress = GetProcAddress(library, "WTSFreeMemory") else { throw scanFailure }
        let enumerate = unsafeBitCast(enumerateAddress, to: EnumerateProcesses.self)
        let free = unsafeBitCast(freeAddress, to: FreeMemory.self)
        var buffer: UnsafeMutableRawPointer?
        var count: DWORD = 0
        guard enumerate(nil, 0, 1, &buffer, &count) != 0, let buffer else { throw scanFailure }
        defer { free(buffer) }
        guard count > 0 else { throw scanFailure }

        // WTS_PROCESS_INFOW is two DWORDs followed by LPWSTR and PSID.
        // Read the documented C layout directly, without a Swift struct ABI.
        let pointerSize = MemoryLayout<UnsafeRawPointer?>.stride
        let stride = 8 + 2 * pointerSize
        var result: [WindowsDesktopProcess] = []
        var foundSelf = false
        for index in 0..<Int(count) {
            let entry = buffer.advanced(by: index * stride)
            let pid = entry.load(fromByteOffset: 4, as: DWORD.self)
            if pid == 0 { continue }
            let processName = entry.load(fromByteOffset: 8, as: UnsafePointer<WCHAR>?.self)
                .map { String(decodingCString: $0, as: UTF16.self) }
            let sid = entry.load(fromByteOffset: 8 + pointerSize, as: UnsafeMutableRawPointer?.self)
            guard let sid, IsValidSid(sid) else {
                if let processName, WindowsDesktopPaths.isWriterName(processName) {
                    throw scanFailure
                }
                continue
            }
            let sameOwner = owner.withUnsafeBytes { EqualSid(UnsafeMutableRawPointer(mutating: $0.baseAddress), sid) }
            guard sameOwner else { continue }
            let access = DWORD(PROCESS_QUERY_LIMITED_INFORMATION) | DWORD(SYNCHRONIZE)
            guard let handle = OpenProcess(access, false, pid) else {
                let error = GetLastError()
                if error == DWORD(ERROR_INVALID_PARAMETER) { continue }
                if error == DWORD(ERROR_ACCESS_DENIED),
                   !WindowsDesktopPaths.shouldFailOnInaccessibleProcess(name: processName) {
                    continue
                }
                throw scanFailure
            }
            var keepHandle = false
            defer { if !keepHandle { CloseHandle(handle) } }
            do {
                // Recheck ownership on the opened handle in case the PID was reused.
                guard try userSID(of: handle) == owner else { continue }
                var path = [WCHAR](repeating: 0, count: 32_768)
                var length = DWORD(path.count)
                guard QueryFullProcessImageNameW(handle, 0, &path, &length), length > 0 else {
                    if GetLastError() == DWORD(ERROR_ACCESS_DENIED),
                       !WindowsDesktopPaths.shouldFailOnInaccessibleProcess(name: processName) {
                        continue
                    }
                    throw scanFailure
                }
                let executable = String(decoding: path.prefix(Int(length)), as: UTF16.self)
                let canonical = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
                let state = WaitForSingleObject(handle, 0)
                if state == DWORD(WAIT_OBJECT_0) { continue }
                guard state == DWORD(WAIT_TIMEOUT) else { throw scanFailure }
                let process = try WindowsDesktopProcess(handle: handle, pid: pid, path: canonical)
                keepHandle = true
                result.append(process)
                if pid == GetCurrentProcessId() { foundSelf = true }
            } catch {
                if WaitForSingleObject(handle, 0) == DWORD(WAIT_OBJECT_0) { continue }
                if !WindowsDesktopPaths.shouldFailOnInaccessibleProcess(name: processName),
                   GetLastError() == DWORD(ERROR_ACCESS_DENIED) {
                    continue
                }
                throw scanFailure
            }
        }
        guard foundSelf else { throw scanFailure }
        return result
    }

    private static func userSID(of process: HANDLE?) throws -> Data {
        var token: HANDLE?
        guard OpenProcessToken(process, DWORD(TOKEN_QUERY), &token), let token else { throw scanFailure }
        defer { CloseHandle(token) }
        var size: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &size)
        guard size >= MemoryLayout<TOKEN_USER>.size, size <= 65_536 else { throw scanFailure }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<TOKEN_USER>.alignment)
        defer { buffer.deallocate() }
        guard GetTokenInformation(token, TokenUser, buffer, size, &size),
              let sid = buffer.load(as: TOKEN_USER.self).User.Sid, IsValidSid(sid) else { throw scanFailure }
        return Data(bytes: sid, count: Int(GetLengthSid(sid)))
    }

    struct Window {
        let handle: HWND
        let processID: DWORD
    }

    private final class WindowQuery {
        let processes: [WindowsDesktopProcess]
        var result: [Window] = []
        init(_ processes: [WindowsDesktopProcess]) { self.processes = processes }
    }

    static func windows(of processes: [WindowsDesktopProcess]) throws -> [Window] {
        if processes.isEmpty { return [] }
        let query = WindowQuery(processes)
        let context = Unmanaged.passUnretained(query).toOpaque()
        let success = EnumWindows({ window, parameter in
            guard let window, let context = UnsafeRawPointer(bitPattern: Int(parameter)) else { return true }
            let query = Unmanaged<WindowQuery>.fromOpaque(context).takeUnretainedValue()
            var pid: DWORD = 0
            _ = GetWindowThreadProcessId(window, &pid)
            if GetWindow(window, UINT(GW_OWNER)) == nil, query.processes.contains(where: { $0.identity.pid == pid }) {
                query.result.append(Window(handle: window, processID: pid))
            }
            return true
        }, LPARAM(Int(bitPattern: context)))
        guard success else { throw scanFailure }
        return query.result
    }

    static func closeWindows(of processes: [WindowsDesktopProcess]) throws {
        for window in try windows(of: processes) {
            guard let process = processes.first(where: { $0.identity.pid == window.processID }),
                  try process.isAlive() else { continue }
            var pid: DWORD = 0
            guard GetWindowThreadProcessId(window.handle, &pid) != 0, pid == process.identity.pid else { continue }
            // Only exact-installation, current-user main windows reach this call.
            // Held process handles prevent PID reuse during the close request.
            guard PostMessageW(window.handle, UINT(WM_CLOSE), 0, 0) else {
                if !IsWindow(window.handle) { continue }
                if try !process.isAlive() { continue }
                throw SwitcherError.message("Antigravity 拒绝退出，账号未被修改。请先结束任务并退出 App。")
            }
        }
    }

    static func launch(executable: URL, directory: URL) throws -> WindowsDesktopProcess {
        let path = executable.path.replacingOccurrences(of: "/", with: "\\")
        guard !path.contains("\""), !path.contains("\0") else { throw launchFailure }
        var command = Array(("\"" + path + "\"").utf16) + [0]
        var startup = STARTUPINFOW()
        startup.cb = DWORD(MemoryLayout<STARTUPINFOW>.size)
        var info = PROCESS_INFORMATION()
        let created = path.withCString(encodedAs: UTF16.self) { application in
            directory.path.withCString(encodedAs: UTF16.self) { workingDirectory in
                CreateProcessW(application, &command, nil, nil, false,
                               DWORD(CREATE_NEW_PROCESS_GROUP) | DWORD(DETACHED_PROCESS),
                               nil, workingDirectory, &startup, &info)
            }
        }
        guard created, let handle = info.hProcess else { throw launchFailure }
        CloseHandle(info.hThread)
        do {
            return try WindowsDesktopProcess(handle: handle, pid: info.dwProcessId, path: executable.path)
        } catch {
            CloseHandle(handle)
            throw launchFailure
        }
    }
}
#endif

// These pure Windows layout rules also run in isolated fixtures on other hosts.
enum WindowsDesktopPaths {
    static func normalized(_ path: String) -> String {
        var path = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        if path.hasPrefix("//?/unc/") {
            path = "//" + path.dropFirst(8)
        } else if path.hasPrefix("//?/") || path.hasPrefix("/??/") {
            path = String(path.dropFirst(4))
        }
        let prefix = path.hasPrefix("//") ? "//" : (path.hasPrefix("/") ? "/" : "")
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == "..", let last = parts.last, last != "..", !last.hasSuffix(":") {
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        return prefix + parts.joined(separator: "/")
    }

    static func equal(_ first: String, _ second: String) -> Bool { normalized(first) == normalized(second) }
    static func filename(_ path: String) -> String { String(normalized(path).split(separator: "/").last ?? "") }
    static func isCLI(_ path: String) -> Bool { ["agy", "agy.exe"].contains(filename(path)) }
    static func isWriterName(_ path: String) -> Bool {
        isCLI(path) || ["antigravity.exe", "language_server.exe"].contains(filename(path))
    }
    static func shouldFailOnInaccessibleProcess(name: String?) -> Bool {
        guard let name else { return true }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return isWriterName(trimmed)
    }
    static func isWithin(_ path: String, root: String) -> Bool {
        let root = normalized(root)
        return !root.isEmpty && normalized(path).hasPrefix(root + "/")
    }

    static func isRelated(_ path: String, installation: String, otherInstallations: [String] = []) -> Bool {
        isCLI(path) || filename(path) == "antigravity.exe" ||
            normalized(path).hasSuffix("/antigravity/resources/bin/language_server.exe") ||
            ([installation] + otherInstallations).contains { isWithin(path, root: $0) }
    }

    static func candidatePaths(environment: [String: String]) -> [String] {
        func value(_ name: String) -> String? {
            environment.first { $0.key.uppercased() == name.uppercased() }?.value
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let override = value("AGY_DESKTOP_PATH"), !override.isEmpty {
            let path = override.hasPrefix("\"") && override.hasSuffix("\"") ? String(override.dropFirst().dropLast()) : override
            return isAbsolute(path) ? [path] : []
        }
        var candidates: [String] = []
        if let local = value("LOCALAPPDATA"), isAbsolute(local) { candidates.append(local + "/Programs/Antigravity") }
        for name in ["ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"] {
            if let root = value(name), isAbsolute(root) { candidates.append(root + "/Antigravity") }
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert(normalized($0)).inserted }
    }

    private static func isAbsolute(_ path: String) -> Bool {
        guard !path.contains("\0"), !path.contains("\"") else { return false }
        guard !path.replacingOccurrences(of: "\\", with: "/").hasPrefix("//./") else { return false }
        let path = normalized(path)
        if path.hasPrefix("//") {
            let parts = path.dropFirst(2).split(separator: "/")
            return parts.count >= 2 && parts[0] != "." && parts[0] != "?"
        }
        let bytes = Array(path.utf8.prefix(3))
        return bytes.count == 3 && (97...122).contains(bytes[0]) && bytes[1] == 58 && bytes[2] == 47
    }
}

enum WindowsDesktopInstallation {
    static func rootURL(_ url: URL) -> URL {
        let root = url.lastPathComponent.lowercased() == "antigravity.exe" ? url.deletingLastPathComponent() : url
        return root.standardizedFileURL.resolvingSymlinksInPath()
    }

    // Layout and archive version verified against shengyy/orbitswitch
    // 832ae20c5f515d35890788d9267e24d4a1ce2608, antigravity/{install,version}.rs.
    // Desktop executable identity also agrees with ismaelsoilet/antigravity-account-switcher
    // f71a30bf3aa3a05a92d05f6eeb3aceae0f058209, tests/test_switch_cli.py.
    static func hasLayout(at root: URL) -> Bool {
        ["Antigravity.exe", "resources/app.asar", "resources/bin/language_server.exe"].allSatisfy { relative in
            let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative).path)
            return attributes?[.type] as? FileAttributeType == .typeRegular
        }
    }

    static func version(at url: URL) throws -> String {
        let root = rootURL(url)
        guard hasLayout(at: root) else { throw invalid }
        do {
            return try archiveVersion(at: root.appendingPathComponent("resources/app.asar"))
        } catch {
            throw invalid
        }
    }

    private struct Archive: Decodable { let files: [String: Entry] }
    private struct Entry: Decodable {
        let offset: String?
        let size: UInt64?
        let unpacked: Bool?
        let link: String?
    }
    private struct Package: Decodable { let version: String }

    private static func archiveVersion(at url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        try file.seek(toOffset: 0)
        guard let prefix = try file.read(upToCount: 16), prefix.count == 16 else { throw invalid }
        func word(_ offset: Int) -> UInt64 {
            (0..<4).reduce(0) { $0 | UInt64(prefix[offset + $1]) << ($1 * 8) }
        }
        // Electron ASAR stores two little-endian pickles before the file data.
        let headerSize = word(4)
        let jsonSize = word(12)
        guard word(0) == 4, (8...4_194_304).contains(headerSize),
              word(8) == headerSize - 4, jsonSize > 0, jsonSize <= headerSize - 8,
              8 + headerSize <= length,
              let json = try file.read(upToCount: Int(jsonSize)), json.count == Int(jsonSize) else { throw invalid }
        let archive = try JSONDecoder().decode(Archive.self, from: json)
        guard let entry = archive.files["package.json"], entry.unpacked != true, entry.link == nil,
              let size = entry.size, (1...65_536).contains(size),
              let offsetText = entry.offset, !offsetText.isEmpty,
              offsetText.utf8.allSatisfy({ (48...57).contains($0) }),
              let offset = UInt64(offsetText) else { throw invalid }
        let dataStart = 8 + headerSize
        guard offset <= length - dataStart, size <= length - dataStart - offset else { throw invalid }
        try file.seek(toOffset: dataStart + offset)
        guard let contents = try file.read(upToCount: Int(size)), contents.count == Int(size) else { throw invalid }
        let version = try JSONDecoder().decode(Package.self, from: contents).version
        guard version.range(of: #"^2\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#,
                            options: .regularExpression) == version.startIndex..<version.endIndex else { throw invalid }
        return version
    }

    private static var invalid: SwitcherError {
        .message("未找到兼容的 Antigravity Desktop 2.x。请安装新版 Desktop，或用 AGY_DESKTOP_PATH 指定安装目录或 Antigravity.exe。")
    }
}

struct WindowsDesktopProcessIdentity: Hashable {
    let pid: UInt32
    let created: UInt64
}

struct WindowsDesktopReadiness {
    private var main: Set<WindowsDesktopProcessIdentity> = []
    private var servers: Set<WindowsDesktopProcessIdentity> = []
    private var healthySince: Duration?

    mutating func update(main: Set<WindowsDesktopProcessIdentity>, servers: Set<WindowsDesktopProcessIdentity>,
                         elapsed: Duration) -> Bool {
        guard !main.isEmpty, !servers.isEmpty else {
            healthySince = nil
            self.main = []
            self.servers = []
            return false
        }
        let continuingMain = self.main.intersection(main)
        let continuingServers = self.servers.intersection(servers)
        if healthySince == nil || continuingMain.isEmpty || continuingServers.isEmpty {
            healthySince = elapsed
            self.main = main
            self.servers = servers
        } else {
            self.main = continuingMain
            self.servers = continuingServers
        }
        return healthySince.map { elapsed - $0 >= .seconds(3) } ?? false
    }
}
