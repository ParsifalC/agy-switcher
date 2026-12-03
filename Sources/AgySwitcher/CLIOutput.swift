import Foundation
import AgyCore

enum CLIOutput {
    static let help = """
    agy-switcher — 切换本机 Antigravity 账号

    用法：agy-switcher <命令>

      save [名称]               保存当前已登录账号；省略名称时自动命名
      list                      列出账号及当前状态（默认命令）
      switch <名称|序号|UUID>    切换到已保存的账号
      back                      回退到上一次切换前的状态（别名：undo）
      recover                   恢复中断的操作
      help                      显示帮助（也支持 --help、-h）

    首次使用：先在 Antigravity 中登录第一个账号并保存，再登录第二个账号并保存。
    以后使用已保存的有效登录凭据直接切换。

      agy-switcher save "工作账号"
      agy-switcher list
      agy-switcher switch "工作账号"

    切换优先匹配完整名称，再匹配 UUID，最后匹配从 1 开始的列表序号。
    例如，存在名为“2”的账号时，switch 2 会选择该账号；其他账号可使用 UUID。
    名称含空格请加引号；以 - 开头请使用 --，例如：save -- "-工作"。
    macOS 读取或保存账号时，系统可能请求钥匙串访问权限。
    Windows 使用凭据管理器及当前用户的 DPAPI 加密账号库。
    """

    static let recoveryHint = "存在中断的操作，请先运行 agy-switcher recover。"

    static func accountList(_ status: SwitcherStatus) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"

        var lines = ["当前账号：\(currentAccount(status))", ""]
        if status.accounts.isEmpty {
            lines.append("尚未保存账号。")
        } else {
            for (index, account) in status.accounts.enumerated() {
                let marker = account.id == status.currentAccountID ? "  [当前]" : ""
                lines.append("\(index + 1). \(plainText(account.name))\(marker)")
                lines.append("   保存时间：\(formatter.string(from: account.savedAt))")
                lines.append("   UUID：\(account.id.uuidString)")
            }
        }
        lines.append("")
        if status.canUndo {
            lines.append(status.pendingRecovery ? "回退记录：有（请先恢复中断操作）" : "回退记录：有（agy-switcher back）")
        } else {
            lines.append("回退记录：无")
        }
        lines.append(status.pendingRecovery ? "中断操作：有（agy-switcher recover）" : "中断操作：无")
        if status.accounts.count < 2 {
            lines.append("")
            lines.append("首次使用：先登录第一个账号并运行 agy-switcher save，再登录第二个账号并保存；以后使用 agy-switcher switch 切换。")
        }
        return lines.joined(separator: "\n")
    }

    static func currentAccount(_ status: SwitcherStatus) -> String {
        if let account = status.accounts.first(where: { $0.id == status.currentAccountID }) {
            return plainText(account.name)
        }
        if let label = status.currentLabel, !label.isEmpty {
            return "\(plainText(label))（未保存）"
        }
        return status.pendingRecovery ? "等待恢复" : "未登录"
    }

    static func writeError(_ message: String) {
        // Keep localized multi-line errors readable without emitting terminal control sequences.
        let readable = message.components(separatedBy: .newlines).map(plainText).joined(separator: "\n")
        FileHandle.standardError.write(Data("错误：\(readable)\n".utf8))
    }

    private static func plainText(_ value: String) -> String {
        value.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " " )
    }
}
