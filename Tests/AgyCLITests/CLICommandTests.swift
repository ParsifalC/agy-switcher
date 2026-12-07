import Foundation
import XCTest
import AgyCore
@testable import AgySwitcher

final class CLICommandTests: XCTestCase {
    func testHelpAndDefaultsParseWithoutCreatingLiveEnvironment() throws {
        XCTAssertEqual(try CLICommand.parse([]), .list)
        XCTAssertEqual(try CLICommand.parse(["--help"]), .help)
        XCTAssertEqual(try CLICommand.parse(["switch", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["add"]), .add(name: ""))
        XCTAssertEqual(try CLICommand.parse(["add", "工作"]), .add(name: "工作"))
        XCTAssertEqual(try CLICommand.parse(["add", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["save"]), .save(name: ""))
        XCTAssertEqual(try CLICommand.parse(["rename", "个人", "主号"]), .rename(target: "个人", newName: "主号"))
        XCTAssertEqual(try CLICommand.parse(["rename", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["remove", "工作"]), .remove(target: "工作"))
        XCTAssertEqual(try CLICommand.parse(["rm", "1"]), .remove(target: "1"))
        XCTAssertEqual(try CLICommand.parse(["remove", "--help"]), .help)
        XCTAssertEqual(try CLICommand.parse(["rm", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["undo"]), .back)
        XCTAssertEqual(try CLICommand.parse(["recover"]), .recover)
    }

    func testInvalidArgumentsFailBeforeAccountAccess() {
        for arguments in [["unknown"], ["switch"], ["list", "extra"],
                          ["add", "one", "two"], ["add", ""], ["add", "-option"],
                          ["save", "one", "two"], ["save", ""],
                          ["save", "name\nnext"], ["switch", "name\t"],
                          ["save", "-option"], ["save", String(repeating: "a", count: 81)],
                          ["rename"], ["rename", "only-target"], ["rename", "a", "b", "c"],
                          ["rename", "", "new"], ["rename", "old", ""], ["rename", "old", "   "],
                          ["rename", "-old", "new"], ["rename", "old", "-new"],
                          ["rename", "old", "bad\nname"], ["rename", "old", String(repeating: "a", count: 81)],
                          ["remove"], ["remove", "one", "two"], ["remove", ""], ["remove", "-f"],
                          ["rm"], ["rm", "one", "two"], ["rm", "bad\tname"]] {
            XCTAssertThrowsError(try CLICommand.parse(arguments), "Unexpected valid arguments: \(arguments)")
        }
    }

    func testExplicitOperandSeparatorSupportsNamesBeginningWithDash() throws {
        XCTAssertEqual(try CLICommand.parse(["add", "--", "-工作"]), .add(name: "-工作"))
        XCTAssertEqual(try CLICommand.parse(["save", "--", "-工作"]), .save(name: "-工作"))
        XCTAssertEqual(try CLICommand.parse(["switch", "--", "--help"]), .switchAccount(target: "--help"))
        XCTAssertEqual(try CLICommand.parse(["rename", "--", "-旧名", "-新名"]), .rename(target: "-旧名", newName: "-新名"))
        XCTAssertEqual(try CLICommand.parse(["rename", "旧名", "--", "-新名"]), .rename(target: "旧名", newName: "-新名"))
        XCTAssertEqual(try CLICommand.parse(["rename", "--", "--help", "-h"]), .rename(target: "--help", newName: "-h"))
        XCTAssertEqual(try CLICommand.parse(["remove", "--", "-工作"]), .remove(target: "-工作"))
        XCTAssertEqual(try CLICommand.parse(["rm", "--", "--help"]), .remove(target: "--help"))
    }

    func testExactNameTakesPrecedenceOverIndexAndUUID() throws {
        let id = UUID()
        let accounts = [
            AccountSummary(id: UUID(), name: "2", savedAt: .distantPast),
            AccountSummary(id: id, name: "工作", savedAt: .distantPast),
            AccountSummary(id: UUID(), name: id.uuidString, savedAt: .distantPast)
        ]
        XCTAssertEqual(try AccountSelector.resolve("2", in: accounts), accounts[0])
        XCTAssertEqual(try AccountSelector.resolve(id.uuidString, in: accounts), accounts[2])
        XCTAssertEqual(try AccountSelector.resolve("3", in: accounts), accounts[2])
        XCTAssertEqual(try AccountSelector.resolve(accounts[0].id.uuidString, in: accounts), accounts[0])
        XCTAssertThrowsError(try AccountSelector.resolve("0", in: accounts))
        XCTAssertThrowsError(try AccountSelector.resolve("4", in: accounts))
        XCTAssertThrowsError(try AccountSelector.resolve("工", in: accounts))
        XCTAssertThrowsError(try AccountSelector.resolve(String(repeating: "9", count: 50), in: accounts))
    }

    func testListRendersRecoveryAndSanitizesAccountNames() {
        let account = AccountSummary(id: UUID(), name: "Work\u{1b}[31m\nInjected", savedAt: .distantPast)
        let status = SwitcherStatus(accounts: [account], currentAccountID: nil, currentLabel: nil,
                                    canUndo: true, pendingRecovery: true, appVersion: "test")
        let output = CLIOutput.accountList(status)
        XCTAssertTrue(output.contains("agy-switcher recover"))
        XCTAssertTrue(output.contains("等待恢复"))
        XCTAssertFalse(output.contains("\u{1b}"))
        XCTAssertFalse(output.contains("\nInjected"))
        XCTAssertTrue(output.contains(account.id.uuidString))
    }

    func testAddMessagesSanitizeAccountNamesAndCoverAllStates() {
        let autoSaved = CLIOutput.addWaitingNotice(AddPreparationResult(
            alreadySignedOut: false,
            autoSavedAccountName: "Alice\u{1b}[31m\nBad",
            preservedAccountName: nil
        ))
        XCTAssertTrue(autoSaved.contains("已自动保存原账号"))
        XCTAssertTrue(autoSaved.contains("登录完成后将自动保存"))
        XCTAssertTrue(autoSaved.contains("agy-switcher back"))
        XCTAssertFalse(autoSaved.contains("\u{1b}"))
        XCTAssertFalse(autoSaved.contains("\nBad"))

        let preserved = CLIOutput.addWaitingNotice(AddPreparationResult(
            alreadySignedOut: false,
            autoSavedAccountName: nil,
            preservedAccountName: "个人"
        ))
        XCTAssertTrue(preserved.contains("已保留并更新原账号「个人」"))

        let signedOut = CLIOutput.addWaitingNotice(AddPreparationResult(
            alreadySignedOut: true,
            autoSavedAccountName: nil,
            preservedAccountName: nil
        ))
        XCTAssertTrue(signedOut.contains("当前已是未登录状态"))

        let added = CLIOutput.addCompletedReceipt(AddAccountResult(
            preparation: AddPreparationResult(alreadySignedOut: false, autoSavedAccountName: nil, preservedAccountName: "个人"),
            savedAccountName: "工作",
            refreshedExistingAccount: false
        ))
        XCTAssertEqual(added, "已添加并保存新账号「工作」。")

        let refreshed = CLIOutput.addCompletedReceipt(AddAccountResult(
            preparation: AddPreparationResult(alreadySignedOut: false, autoSavedAccountName: nil, preservedAccountName: "个人"),
            savedAccountName: "个人",
            refreshedExistingAccount: true,
            ignoredRequestedName: "工作"
        ))
        XCTAssertTrue(refreshed.contains("已有账号「个人」"))
        XCTAssertTrue(refreshed.contains("未更名为「工作」"))
    }

    func testRenameAndRemoveMessagesSanitizeAccountNamesAndCoverAllStates() {
        let renamed = CLIOutput.renameCompletedReceipt(RenameAccountResult(
            accountID: UUID(),
            oldName: "Old\u{1b}[31m\nName",
            newName: "New\u{1b}[32mName"
        ))
        XCTAssertTrue(renamed.contains("重命名为"))
        XCTAssertFalse(renamed.contains("\u{1b}"))
        XCTAssertFalse(renamed.contains("\nName"))

        let unchanged = CLIOutput.renameCompletedReceipt(RenameAccountResult(
            accountID: UUID(),
            oldName: "个人",
            newName: "个人"
        ))
        XCTAssertEqual(unchanged, "账号「个人」名称未变化。")

        let removed = CLIOutput.removeCompletedReceipt(RemoveAccountResult(
            accountID: UUID(),
            removedName: "Work\u{1b}[31m\nBad",
            clearedUndo: false
        ))
        XCTAssertTrue(removed.contains("已移除账号"))
        XCTAssertFalse(removed.contains("回退记录"))
        XCTAssertFalse(removed.contains("\u{1b}"))
        XCTAssertFalse(removed.contains("\nBad"))

        let removedWithUndo = CLIOutput.removeCompletedReceipt(RemoveAccountResult(
            accountID: UUID(),
            removedName: "工作",
            clearedUndo: true
        ))
        XCTAssertEqual(removedWithUndo, "已移除账号「工作」，并清除指向该账号的回退记录。")
    }

    func testExecutorRunsRenameAndRemoveCommands() async throws {
        let alpha = Data(#"{"id_token_email":"alpha@example.test","token":{"access_token":"a","refresh_token":"ra"}}"#.utf8)
        let beta = Data(#"{"id_token_email":"beta@example.test","token":{"access_token":"b","refresh_token":"rb"}}"#.utf8)
        let alphaID = UUID()
        let betaID = UUID()

        var vault = Vault()
        vault.accounts = [
            SavedAccount(id: alphaID, name: "个人", savedAt: Date(timeIntervalSince1970: 1), credential: alpha),
            SavedAccount(id: betaID, name: "工作", savedAt: Date(timeIntervalSince1970: 2), credential: beta)
        ]
        vault.undo = RestorePoint(credential: beta, accountID: betaID)

        let engine = SwitcherEngine(
            credentials: InMemoryCredentialStore(value: alpha),
            storage: InMemoryVaultStore(vault: vault),
            app: InMemoryAppLifecycle(),
            lock: NoopOperationLock()
        )
        let executor = CLIExecutor(engine: engine)

        let renameOutput = try await executor.run(.rename(target: "1", newName: "主号"))
        XCTAssertEqual(renameOutput, "已将账号「个人」重命名为「主号」。当前账号：主号")

        let removeOutput = try await executor.run(.remove(target: "工作"))
        XCTAssertEqual(removeOutput, "已移除账号「工作」，并清除指向该账号的回退记录。当前账号：主号")

        let removeCurrentOutput = try await executor.run(.remove(target: alphaID.uuidString))
        XCTAssertEqual(removeCurrentOutput, "已移除账号「主号」。当前账号：alpha@example.test（未保存）")
    }
}

private final class InMemoryCredentialStore: CredentialStore {
    var value: Data?
    init(value: Data?) { self.value = value }
    func read() throws -> Data? { value }
    func write(_ value: Data?) throws { self.value = value }
}

private final class InMemoryVaultStore: VaultStore {
    var vault: Vault
    init(vault: Vault) { self.vault = vault }
    func load() throws -> Vault { vault }
    func save(_ vault: Vault) throws { self.vault = vault }
}

private final class InMemoryAppLifecycle: AppLifecycle {
    func version() throws -> String { "test" }
    func isRunning() async throws -> Bool { true }
    func stop() async throws {}
    func start() async throws {}
    func assertStopped() async throws {}
}

private final class NoopOperationLock: OperationLock {
    func acquire() throws {}
    func release() {}
}
