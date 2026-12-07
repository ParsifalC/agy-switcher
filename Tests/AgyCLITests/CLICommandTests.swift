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
        XCTAssertEqual(try CLICommand.parse(["export", "backup.agy"]), .export(path: "backup.agy", targets: [], force: false))
        XCTAssertEqual(try CLICommand.parse(["export", "-f", "backup.agy", "个人", "2"]), .export(path: "backup.agy", targets: ["个人", "2"], force: true))
        XCTAssertEqual(try CLICommand.parse(["export", "--force", "backup.agy"]), .export(path: "backup.agy", targets: [], force: true))
        XCTAssertEqual(try CLICommand.parse(["export", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["import", "backup.agy"]), .importAccounts(path: "backup.agy", conflictPolicy: .skip))
        XCTAssertEqual(try CLICommand.parse(["import", "--replace", "backup.agy"]), .importAccounts(path: "backup.agy", conflictPolicy: .replace))
        XCTAssertEqual(try CLICommand.parse(["import", "--help"]), .help)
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
                          ["rm"], ["rm", "one", "two"], ["rm", "bad\tname"],
                          ["export"], ["export", "-x", "backup.agy"], ["export", ""], ["export", "   "],
                          ["export", "bad\npath"], ["export", "backup.agy", ""], ["export", "backup.agy", "-opt"],
                          ["import"], ["import", "a.agy", "b.agy"], ["import", "-f", "a.agy"],
                          ["import", ""], ["import", "   "], ["import", "bad\tpath"]] {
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
        XCTAssertEqual(try CLICommand.parse(["export", "--", "-backup.agy", "-工作"]), .export(path: "-backup.agy", targets: ["-工作"], force: false))
        XCTAssertEqual(try CLICommand.parse(["export", "-f", "--", "-backup.agy", "--help"]), .export(path: "-backup.agy", targets: ["--help"], force: true))
        XCTAssertEqual(try CLICommand.parse(["import", "--", "-backup.agy"]), .importAccounts(path: "-backup.agy", conflictPolicy: .skip))
        XCTAssertEqual(try CLICommand.parse(["import", "--replace", "--", "-backup.agy"]), .importAccounts(path: "-backup.agy", conflictPolicy: .replace))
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

    func testExportAndImportMessagesSanitizeNamesAndCoverAllStates() {
        let exportReceipt = CLIOutput.exportCompletedReceipt(
            ExportAccountsResult(accountNames: ["Work\u{1b}[31m\nBad", "个人"], bundleData: Data()),
            path: "/tmp/out\u{1b}[32m.agy"
        )
        XCTAssertTrue(exportReceipt.contains("已加密导出 2 个账号"))
        XCTAssertFalse(exportReceipt.contains("\u{1b}"))
        XCTAssertFalse(exportReceipt.contains("\nBad"))

        let importMixed = CLIOutput.importCompletedReceipt(ImportAccountsResult(changes: [
            ImportedAccountChange(originalName: "个人", savedName: "个人", action: .added),
            ImportedAccountChange(originalName: "工作", savedName: "工作 (2)", action: .added),
            ImportedAccountChange(originalName: "A\u{1b}[31m\nB", savedName: "主号", action: .replaced),
            ImportedAccountChange(originalName: "旧", savedName: "旧", action: .skipped)
        ]))
        XCTAssertTrue(importMixed.contains("新增 2 个"))
        XCTAssertTrue(importMixed.contains("更新 1 个"))
        XCTAssertTrue(importMixed.contains("跳过 1 个已有账号"))
        XCTAssertTrue(importMixed.contains("+ 个人"))
        XCTAssertTrue(importMixed.contains("+ 工作 → 工作 (2)（原名称已存在）"))
        XCTAssertTrue(importMixed.contains("~ 主号（已更新凭据）"))
        XCTAssertTrue(importMixed.contains("- 旧（已存在，已跳过）"))
        XCTAssertTrue(importMixed.contains("agy-switcher switch"))
        XCTAssertFalse(importMixed.contains("\u{1b}"))

        let importSkippedOnly = CLIOutput.importCompletedReceipt(ImportAccountsResult(changes: [
            ImportedAccountChange(originalName: "个人", savedName: "个人", action: .skipped)
        ]))
        XCTAssertTrue(importSkippedOnly.contains("未导入新账号"))
        XCTAssertTrue(importSkippedOnly.contains("--replace"))
    }

    func testExecutorRunsExportAndImportAcrossEngines() async throws {
        let alpha = Data(#"{"id_token_email":"alpha@example.test","token":{"access_token":"a","refresh_token":"ra"}}"#.utf8)
        let beta = Data(#"{"id_token_email":"beta@example.test","token":{"access_token":"b","refresh_token":"rb"}}"#.utf8)

        var sourceVault = Vault()
        sourceVault.accounts = [
            SavedAccount(id: UUID(), name: "个人", savedAt: Date(timeIntervalSince1970: 1), credential: alpha),
            SavedAccount(id: UUID(), name: "工作", savedAt: Date(timeIntervalSince1970: 2), credential: beta)
        ]

        final class Box: @unchecked Sendable {
            var data: Data?
            var prompts: [PassphraseRequest] = []
        }
        let box = Box()

        let sourceEngine = SwitcherEngine(
            credentials: InMemoryCredentialStore(value: alpha),
            storage: InMemoryVaultStore(vault: sourceVault),
            app: InMemoryAppLifecycle(),
            lock: NoopOperationLock()
        )
        let sourceExecutor = CLIExecutor(
            engine: sourceEngine,
            readPassphrase: { request in
                box.prompts.append(request)
                return "shared-secret-123"
            },
            preflightExportFile: { _, _ in },
            writeExportFile: { data, _, _ in box.data = data }
        )

        let exportOut = try await sourceExecutor.run(.export(path: "/tmp/accounts.agy", targets: [], force: false))
        XCTAssertTrue(exportOut.contains("已加密导出 2 个账号（个人、工作）"))
        XCTAssertTrue(exportOut.contains("当前账号：个人"))
        XCTAssertEqual(box.prompts, [.exportNew])
        XCTAssertNotNil(box.data)

        // Preflight failure on export must fail before asking for passphrase.
        let failingExecutor = CLIExecutor(
            engine: sourceEngine,
            readPassphrase: { _ in
                XCTFail("Should not prompt for passphrase when preflight fails")
                return "unused-passphrase"
            },
            preflightExportFile: { _, _ in throw CLIError("目标文件已存在。") }
        )
        do {
            _ = try await failingExecutor.run(.export(path: "/tmp/accounts.agy", targets: [], force: false))
            XCTFail("Expected preflight failure")
        } catch {}

        // Import onto a fresh device engine and switch to imported account.
        let targetCreds = InMemoryCredentialStore(value: nil)
        let targetEngine = SwitcherEngine(
            credentials: targetCreds,
            storage: InMemoryVaultStore(vault: Vault()),
            app: InMemoryAppLifecycle(),
            lock: NoopOperationLock()
        )
        let targetExecutor = CLIExecutor(
            engine: targetEngine,
            readPassphrase: { request in
                box.prompts.append(request)
                return "shared-secret-123"
            },
            readExportFile: { _ in box.data! }
        )

        let importOut = try await targetExecutor.run(.importAccounts(path: "/tmp/accounts.agy", conflictPolicy: .skip))
        XCTAssertTrue(importOut.contains("导入完成（新增 2 个）"))
        XCTAssertTrue(importOut.contains("+ 个人"))
        XCTAssertTrue(importOut.contains("+ 工作"))
        XCTAssertEqual(box.prompts, [.exportNew, .importExisting])

        let switchOut = try await targetExecutor.run(.switchAccount(target: "工作"))
        XCTAssertEqual(switchOut, "账号切换完成。当前账号：工作")
        XCTAssertEqual(targetCreds.value, beta)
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
