import Foundation
import AgyCore

enum CLIOutput {
    static let help = """
    agy-switcher — 切换本机 Antigravity 账号

    用法：agy-switcher <命令>

      save [名称]                       保存当前已登录账号；省略名称时自动命名
      add [名称]                        保存当前账号，静默清空本机凭据并启动 Antigravity，等待登录新账号后自动保存
      list                              列出账号及当前状态（默认命令）
      switch <名称|序号|UUID>           切换到已保存的账号
      rename <名称|序号|UUID> <新名称>  重命名已保存的账号
      remove <名称|序号|UUID>           从账号库移除已保存的账号（不影响当前登录；别名：rm）
      export [--force] <文件> [账号...] 用口令加密导出全部或指定账号到文件（可跨设备迁移）
      import [--replace] <文件>         从加密导出文件导入账号到本机账号库（默认跳过已有账号）
      back                              回退到上一次切换前的状态（别名：undo）
      recover                           恢复中断的操作
      help                              显示帮助（也支持 --help、-h）

    添加第二个账号：直接运行 agy-switcher add [名称]（不触发客户端登出，避免原账号凭据失效），
    在打开的 Antigravity 中完成登录后会自动保存。

      agy-switcher save "个人"
      agy-switcher add "工作"
      agy-switcher switch "个人"
      agy-switcher rename "个人" "主号"
      agy-switcher remove "工作"
      agy-switcher export ~/agy-accounts.agy
      agy-switcher import ~/agy-accounts.agy

    切换、重命名、移除和导出均优先匹配完整名称，再匹配 UUID，最后匹配从 1 开始的列表序号。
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
            lines.append("首次使用：运行 agy-switcher add [名称] 即可保留当前账号并在登录新账号后自动保存；以后使用 agy-switcher switch 切换。")
        }
        return lines.joined(separator: "\n")
    }

    static func addWaitingNotice(_ result: AddPreparationResult) -> String {
        let prefix: String
        if result.alreadySignedOut {
            prefix = "当前已是未登录状态，已打开 Antigravity。"
        } else if let saved = result.autoSavedAccountName {
            prefix = "已自动保存原账号「\(plainText(saved))」，静默清空本机凭据并启动 Antigravity（未触发服务端登出）。"
        } else if let preserved = result.preservedAccountName {
            prefix = "已保留并更新原账号「\(plainText(preserved))」，静默清空本机凭据并启动 Antigravity（未触发服务端登出）。"
        } else {
            prefix = "已静默清空本机凭据并启动 Antigravity（未触发服务端登出）。"
        }
        return "\(prefix)\n请在 Antigravity 中登录新账号，登录完成后将自动保存（按 Ctrl+C 取消，可运行 agy-switcher back 切回原账号）..."
    }

    static func addCompletedReceipt(_ result: AddAccountResult) -> String {
        let name = plainText(result.savedAccountName)
        if result.refreshedExistingAccount {
            if let ignored = result.ignoredRequestedName {
                return "检测到登录的是已有账号「\(name)」，已刷新其凭据（未更名为「\(plainText(ignored))」）。"
            }
            return "检测到登录的是已有账号「\(name)」，已刷新其凭据。"
        }
        return "已添加并保存新账号「\(name)」。"
    }

    static func renameCompletedReceipt(_ result: RenameAccountResult) -> String {
        let oldName = plainText(result.oldName)
        let newName = plainText(result.newName)
        if oldName == newName {
            return "账号「\(newName)」名称未变化。"
        }
        return "已将账号「\(oldName)」重命名为「\(newName)」。"
    }

    static func removeCompletedReceipt(_ result: RemoveAccountResult) -> String {
        let name = plainText(result.removedName)
        if result.clearedUndo {
            return "已移除账号「\(name)」，并清除指向该账号的回退记录。"
        }
        return "已移除账号「\(name)」。"
    }

    static func exportCompletedReceipt(_ result: ExportAccountsResult, path: String) -> String {
        let names = result.accountNames.map(plainText).joined(separator: "、")
        let safePath = plainText(path)
        return """
        已加密导出 \(result.accountNames.count) 个账号（\(names)）到：\(safePath)
        提示：导出文件包含登录凭据，请妥善保管；在其他设备运行 agy-switcher import <文件> 即可导入使用。
        """ + "\n"
    }

    static func importCompletedReceipt(_ result: ImportAccountsResult) -> String {
        var summaryParts: [String] = []
        if result.addedCount > 0 { summaryParts.append("新增 \(result.addedCount) 个") }
        if result.replacedCount > 0 { summaryParts.append("更新 \(result.replacedCount) 个") }
        if result.skippedCount > 0 { summaryParts.append("跳过 \(result.skippedCount) 个已有账号") }

        let header: String
        if result.addedCount == 0 && result.replacedCount == 0 {
            header = "未导入新账号（\(summaryParts.joined(separator: "，"))）："
        } else {
            header = "导入完成（\(summaryParts.joined(separator: "，"))）："
        }

        var lines = [header]
        for change in result.changes {
            let original = plainText(change.originalName)
            let saved = plainText(change.savedName)
            switch change.action {
            case .added:
                if original == saved {
                    lines.append("  + \(saved)")
                } else {
                    lines.append("  + \(original) → \(saved)（原名称已存在）")
                }
            case .replaced:
                lines.append("  ~ \(saved)（已更新凭据）")
            case .skipped:
                lines.append("  - \(saved)（已存在，已跳过）")
            }
        }
        if result.addedCount > 0 || result.replacedCount > 0 {
            lines.append("提示：运行 agy-switcher switch <名称> 即可切换到导入的账号。")
        } else if result.skippedCount > 0 {
            lines.append("如需用导出文件覆盖已有账号凭据，请添加 --replace 选项。")
        }
        return lines.joined(separator: "\n") + "\n"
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

    static func writeProgress(_ message: String) {
        let readable = message.components(separatedBy: .newlines).map(plainText).joined(separator: "\n")
        FileHandle.standardError.write(Data("\(readable)\n".utf8))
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
