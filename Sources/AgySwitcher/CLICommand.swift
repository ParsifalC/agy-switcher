import Foundation
import AgyCore

enum CLICommand: Equatable {
    case help
    case list
    case add(name: String)
    case save(name: String)
    case switchAccount(target: String)
    case rename(target: String, newName: String)
    case remove(target: String)
    case export(path: String, targets: [String], force: Bool)
    case importAccounts(path: String, conflictPolicy: ImportConflictPolicy)
    case back
    case recover

    static func parse(_ arguments: [String]) throws -> CLICommand {
        guard let verb = arguments.first else { return .list }
        let rest = Array(arguments.dropFirst())

        if ["help", "--help", "-h"].contains(verb) {
            guard rest.isEmpty else { throw CLIError("用法：agy-switcher help") }
            return .help
        }

        guard ["add", "save", "list", "switch", "rename", "remove", "rm", "export", "import", "back", "undo", "recover"].contains(verb) else {
            throw CLIError("未知命令。运行 agy-switcher help 查看用法。")
        }
        if rest == ["--help"] || rest == ["-h"] { return .help }

        switch verb {
        case "save":
            let values = try operands(rest)
            guard values.count <= 1 else {
                throw CLIError("用法：agy-switcher save [名称]。名称含空格时请加引号。")
            }
            return .save(name: try values.first.map { try validatedName($0) } ?? "")
        case "add":
            let values = try operands(rest)
            guard values.count <= 1 else {
                throw CLIError("用法：agy-switcher add [名称]。名称含空格时请加引号。")
            }
            return .add(name: try values.first.map { try validatedName($0) } ?? "")
        case "switch":
            let values = try operands(rest)
            guard values.count == 1 else {
                throw CLIError("用法：agy-switcher switch <名称|序号|UUID>。名称含空格时请加引号。")
            }
            return .switchAccount(target: try validatedName(values[0]))
        case "rename":
            let values = try operands(rest)
            guard values.count == 2 else {
                throw CLIError("用法：agy-switcher rename <名称|序号|UUID> <新名称>。名称含空格时请加引号。")
            }
            return .rename(target: try validatedName(values[0]), newName: try validatedName(values[1]))
        case "remove", "rm":
            let values = try operands(rest)
            guard values.count == 1 else {
                throw CLIError("用法：agy-switcher remove <名称|序号|UUID>。名称含空格时请加引号。")
            }
            return .remove(target: try validatedName(values[0]))
        case "export":
            let parsed = try operandsWithFlags(rest, allowedFlags: ["-f", "--force"])
            guard let rawPath = parsed.operands.first else {
                throw CLIError("用法：agy-switcher export [--force] <文件路径> [名称|序号|UUID ...]。")
            }
            let path = try validatedPath(rawPath)
            let rawTargets = Array(parsed.operands.dropFirst())
            guard rawTargets.count <= 50 else {
                throw CLIError("一次最多指定 50 个要导出的账号。")
            }
            let targets = try rawTargets.map { try validatedName($0) }
            let force = parsed.flags.contains("-f") || parsed.flags.contains("--force")
            return .export(path: path, targets: targets, force: force)
        case "import":
            let parsed = try operandsWithFlags(rest, allowedFlags: ["--replace"])
            guard parsed.operands.count == 1 else {
                throw CLIError("用法：agy-switcher import [--replace] <文件路径>。")
            }
            let path = try validatedPath(parsed.operands[0])
            let policy: ImportConflictPolicy = parsed.flags.contains("--replace") ? .replace : .skip
            return .importAccounts(path: path, conflictPolicy: policy)
        default:
            guard rest.isEmpty else { throw CLIError("此命令不接受额外参数。运行 agy-switcher help 查看用法。") }
            switch verb {
            case "list": return .list
            case "back", "undo": return .back
            default: return .recover
            }
        }
    }

    private static func operands(_ arguments: [String]) throws -> [String] {
        try operandsWithFlags(arguments, allowedFlags: []).operands
    }

    private static func operandsWithFlags(
        _ arguments: [String],
        allowedFlags: Set<String>
    ) throws -> (flags: Set<String>, operands: [String]) {
        var flags = Set<String>()
        var result: [String] = []
        var literalOnly = false
        for argument in arguments {
            if !literalOnly && argument == "--" {
                literalOnly = true
                continue
            }
            if !literalOnly && argument.hasPrefix("-") {
                if allowedFlags.contains(argument) {
                    flags.insert(argument)
                    continue
                }
                throw CLIError("不支持此选项。名称或路径以 - 开头时，请在其前添加 --；运行 agy-switcher help 查看用法。")
            }
            result.append(argument)
        }
        return (flags, result)
    }

    private static func validatedPath(_ raw: String) throws -> String {
        guard !raw.contains(where: { $0.isNewline }),
              !raw.utf8.contains(0),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CLIError("文件路径不能包含换行、制表符等控制字符。")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError("请提供有效的文件路径。")
        }
        return raw
    }

    private static func validatedName(_ raw: String) throws -> String {
        guard !raw.contains(where: { $0.isNewline }),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CLIError("名称或目标不能包含换行、制表符等控制字符。")
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80 else {
            throw CLIError("名称或目标须为 1 至 80 个字符；自动命名请直接运行 agy-switcher save。")
        }
        return value
    }
}

enum AccountSelector {
    static func resolve(_ target: String, in accounts: [AccountSummary]) throws -> AccountSummary {
        // Exact names always win, including names that look like a UUID or an index.
        let named = accounts.filter { $0.name == target }
        if named.count > 1 {
            throw CLIError("存在多个同名账号。请运行 agy-switcher list，并使用 UUID 指定账号。")
        }
        if let account = named.first { return account }

        if let id = UUID(uuidString: target) {
            let matches = accounts.filter { $0.id == id }
            guard matches.count == 1, let account = matches.first else {
                throw CLIError("该 UUID 未能唯一匹配账号。请运行 agy-switcher list 查看账号。")
            }
            return account
        }

        let isIndex = !target.isEmpty && target.unicodeScalars.allSatisfy { (48...57).contains($0.value) }
        if isIndex {
            guard let number = Int(target), number > 0, number <= accounts.count else {
                throw CLIError("账号序号超出范围。请运行 agy-switcher list 查看从 1 开始的序号。")
            }
            return accounts[number - 1]
        }

        throw CLIError("找不到该账号。请使用完整名称、列表序号或 UUID；不支持模糊匹配。")
    }
}

struct CLIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
