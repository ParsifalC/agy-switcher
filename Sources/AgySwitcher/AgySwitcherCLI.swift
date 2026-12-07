import Foundation
import AgyCore
import AgyPlatform

@main
struct AgySwitcherCLI {
    static func main() async {
        do {
            // Help and every syntactic validation finish before the live environment is created.
            let command = try CLICommand.parse(Array(CommandLine.arguments.dropFirst()))
            if command == .help {
                print(CLIOutput.help)
                return
            }
            let engine = try LiveEnvironment.makeEngine()
            let output = try await CLIExecutor(engine: engine, onProgress: { line in
                CLIOutput.writeProgress(line)
            }).run(command)
            print(output)
        } catch {
            CLIOutput.writeError(error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }
}

struct CLIExecutor {
    let engine: SwitcherEngine
    var onProgress: (@Sendable (String) -> Void)?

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
