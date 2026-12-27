import Foundation
#if os(Windows)
import WinSDK
#else
import Darwin
#endif
import AgyCore

public enum LiveEnvironment {
    public static func configureConsole() {
        #if os(Windows)
        _ = SetConsoleOutputCP(UINT(CP_UTF8))
        _ = SetConsoleCP(UINT(CP_UTF8))
        #endif
    }

    public static func makeEngine(
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> SwitcherEngine {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let waitPolicy: DesktopStopWaitPolicy = (onProgress != nil && isInteractiveTerminal())
            ? .waitUntilCleared()
            : .failOnTimeout()
        #if os(Windows)
        let candidates = DesktopApp.installationCandidates()
        guard let app = candidates
            .map({ DesktopApp(url: $0, waitPolicy: waitPolicy, onProgress: onProgress) })
            .first(where: { (try? $0.version()) != nil }) else {
            throw SwitcherError.message("请安装兼容的 Antigravity Desktop 2.x。自定义安装路径可通过 AGY_DESKTOP_PATH 指定。")
        }
        guard let localPath = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !localPath.isEmpty else {
            throw SwitcherError.message("无法定位当前 Windows 用户的 LocalAppData 目录。")
        }
        let directory = URL(fileURLWithPath: localPath).appendingPathComponent("Agy Switcher")
        let credentials = DesktopCredentials(
            keychain: WindowsCredentialItem(service: "gemini", account: "antigravity"),
            fallback: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")),
            unifiedKeychain: WindowsCredentialItem(service: "gemini", account: "antigravity-unified"),
            unifiedFallback: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/jetski-standalone-oauth-token-unified")),
            unifiedSession: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/antigravity-unified-session")))
        return SwitcherEngine(credentials: credentials,
                              storage: KeychainVault(item: DPAPICredentialFile(url: directory.appendingPathComponent("vault-v1.dpapi"))),
                              app: app, lock: FileLock(directory: directory))
        #else
        let candidates = [URL(fileURLWithPath: "/Applications/Antigravity.app"),
                          home.appendingPathComponent("Applications/Antigravity.app")]
        guard let app = candidates
            .map({ DesktopApp(url: $0, waitPolicy: waitPolicy, onProgress: onProgress) })
            .first(where: { (try? $0.version()) != nil }) else {
            throw SwitcherError.message("请在“应用程序”中安装兼容的 Antigravity Desktop 2.x。")
        }
        let credentials = DesktopCredentials(
            keychain: SystemKeychainItem(service: "gemini", account: "antigravity"),
            fallback: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")),
            unifiedKeychain: SystemKeychainItem(service: "gemini", account: "antigravity-unified"),
            unifiedFallback: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/jetski-standalone-oauth-token-unified")),
            unifiedSession: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/antigravity-unified-session")))
        return SwitcherEngine(credentials: credentials,
                              storage: KeychainVault(), app: app,
                              lock: FileLock(directory: home.appendingPathComponent("Library/Application Support/Agy Switcher")))
        #endif
    }

    private static func isInteractiveTerminal() -> Bool {
        #if os(Windows)
        for stdHandle in [DWORD(bitPattern: -10), DWORD(bitPattern: -12)] {
            if let handle = GetStdHandle(stdHandle), handle != INVALID_HANDLE_VALUE {
                var mode: DWORD = 0
                if GetConsoleMode(handle, &mode) { return true }
            }
        }
        return false
        #else
        return isatty(STDIN_FILENO) != 0 || isatty(STDERR_FILENO) != 0
        #endif
    }
}
