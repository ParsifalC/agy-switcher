import Foundation
import AgyCore
import AgyPlatform

@main
struct AgySwitcherCLI {
    static func main() async {
        LiveEnvironment.configureConsole()
        do {
            // Help and every syntactic validation finish before the live environment is created.
            let command = try CLICommand.parse(Array(CommandLine.arguments.dropFirst()))
            if command == .help {
                print(CLIOutput.help)
                return
            }
            let progress: @Sendable (String) -> Void = { line in
                CLIOutput.writeProgress(line)
            }
            let engine = try LiveEnvironment.makeEngine(onProgress: progress)
            let output = try await CLIExecutor(engine: engine, onProgress: progress).run(command)
            print(output)
        } catch {
            CLIOutput.writeError(error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }
}

enum PassphraseRequest: Equatable, Sendable {
    case exportNew
    case importExisting
}

struct CLIExecutor {
    let engine: SwitcherEngine
    var onProgress: (@Sendable (String) -> Void)?
    var readPassphrase: @Sendable (PassphraseRequest) throws -> String = { request in
        switch request {
        case .exportNew:
            return try PassphraseReader.read(.exportNew)
        case .importExisting:
            return try PassphraseReader.read(.importExisting)
        }
    }
    var preflightExportFile: @Sendable (URL, Bool) throws -> Void = { url, overwrite in
        try ExportFileStore.preflightWrite(to: url, overwrite: overwrite)
    }
    var readExportFile: @Sendable (URL) throws -> Data = { url in
        try ExportFileStore.read(from: url)
    }
    var writeExportFile: @Sendable (Data, URL, Bool) throws -> Void = { data, url, overwrite in
        try ExportFileStore.write(data, to: url, overwrite: overwrite)
    }

    func run(_ command: CLICommand) async throws -> String {
        switch command {
        case .help:
            return CLIOutput.help
        case .list:
            return CLIOutput.accountList(try await engine.status())
        case .add(let name):
            let notify = onProgress
            return try await perform {
                let result = try await engine.addAccount(name: name) { preparation in
                    notify?(CLIOutput.addWaitingNotice(preparation))
                }
                return CLIOutput.addCompletedReceipt(result)
            }
        case .save(let name):
            return try await perform("已保存当前账号。") {
                try await engine.saveCurrent(name: name)
            }
        case .switchAccount(let target):
            return try await perform("账号切换完成。") {
                let status = try await engine.status()
                let account = try AccountSelector.resolve(target, in: status.accounts)
                try await engine.switchAccount(id: account.id)
            }
        case .rename(let target, let newName):
            return try await perform {
                let status = try await engine.status()
                let account = try AccountSelector.resolve(target, in: status.accounts)
                let result = try await engine.renameAccount(id: account.id, to: newName)
                return CLIOutput.renameCompletedReceipt(result)
            }
        case .remove(let target):
            return try await perform {
                let status = try await engine.status()
                let account = try AccountSelector.resolve(target, in: status.accounts)
                let result = try await engine.removeAccount(id: account.id)
                return CLIOutput.removeCompletedReceipt(result)
            }
        case .export(let path, let targets, let force):
            return try await perform {
                let status = try await engine.status()
                guard !status.pendingRecovery else {
                    throw CLIError(CLIOutput.recoveryHint)
                }
                let targetIDs: [UUID]?
                if targets.isEmpty {
                    guard !status.accounts.isEmpty else {
                        throw CLIError("账号库中尚未保存任何账号，无法导出。")
                    }
                    targetIDs = nil
                } else {
                    targetIDs = try targets.map { try AccountSelector.resolve($0, in: status.accounts).id }
                }
                let url = URL(fileURLWithPath: path)
                try preflightExportFile(url, force)
                let passphrase = try readPassphrase(.exportNew)
                let result = try await engine.exportAccounts(ids: targetIDs, passphrase: passphrase)
                try writeExportFile(result.bundleData, url, force)
                return CLIOutput.exportCompletedReceipt(result, path: url.path)
            }
        case .importAccounts(let path, let conflictPolicy):
            return try await perform {
                let url = URL(fileURLWithPath: path)
                let bundleData = try readExportFile(url)
                let status = try await engine.status()
                guard !status.pendingRecovery else {
                    throw CLIError(CLIOutput.recoveryHint)
                }
                let passphrase = try readPassphrase(.importExisting)
                let result = try await engine.importAccounts(
                    from: bundleData,
                    passphrase: passphrase,
                    conflictPolicy: conflictPolicy
                )
                return CLIOutput.importCompletedReceipt(result)
            }
        case .back:
            return try await perform("已回退到上一次切换前的状态。") {
                try await engine.undo()
            }
        case .recover:
            return try await perform("恢复检查完成。") {
                try await engine.recover()
            }
        }
    }

    private func perform(_ receipt: String, action: () async throws -> Void) async throws -> String {
        try await perform {
            try await action()
            return receipt
        }
    }

    private func perform(action: () async throws -> String) async throws -> String {
        let receipt: String
        do {
            receipt = try await action()
        } catch {
            let reason = error.localizedDescription
            // A failed operation can leave a recoverable journal. Preserve the original error.
            if let status = try? await engine.status(), status.pendingRecovery {
                throw CLIError("\(reason)\n\(CLIOutput.recoveryHint)")
            }
            throw CLIError(reason)
        }

        let status: SwitcherStatus
        do {
            status = try await engine.status()
        } catch {
            // The operation succeeded; a status failure must not imply that it should be repeated.
            throw CLIError("\(receipt)但无法读取最新状态：\(error.localizedDescription)\n请运行 agy-switcher list 检查状态。")
        }
        guard !status.pendingRecovery else {
            throw CLIError("\(receipt)\n\(CLIOutput.recoveryHint)")
        }
        return "\(receipt)当前账号：\(CLIOutput.currentAccount(status))"
    }
}
