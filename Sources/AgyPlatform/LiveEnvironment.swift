import Foundation
import AgyCore

public enum LiveEnvironment {
    public static func makeEngine() throws -> SwitcherEngine {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [URL(fileURLWithPath: "/Applications/Antigravity.app"),
                          home.appendingPathComponent("Applications/Antigravity.app")]
        guard let app = candidates.map({ DesktopApp(url: $0) }).first(where: { (try? $0.version()) != nil }) else {
            throw SwitcherError.message("请在“应用程序”中安装兼容的 Antigravity Desktop 2.x。")
        }
        let credentials = DesktopCredentials(
            keychain: KeychainItem(service: "gemini", account: "antigravity"),
            fallback: FallbackCredentialFile(url: home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")))
        return SwitcherEngine(credentials: credentials,
                              storage: KeychainVault(), app: app,
                              lock: FileLock(directory: home.appendingPathComponent("Library/Application Support/Agy Switcher")))
    }
}
