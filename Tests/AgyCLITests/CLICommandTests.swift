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
        XCTAssertEqual(try CLICommand.parse(["undo"]), .back)
        XCTAssertEqual(try CLICommand.parse(["recover"]), .recover)
    }

    func testInvalidArgumentsFailBeforeAccountAccess() {
        for arguments in [["unknown"], ["switch"], ["list", "extra"],
                          ["add", "one", "two"], ["add", ""], ["add", "-option"],
                          ["save", "one", "two"], ["save", ""],
                          ["save", "name\nnext"], ["switch", "name\t"],
                          ["save", "-option"], ["save", String(repeating: "a", count: 81)]] {
            XCTAssertThrowsError(try CLICommand.parse(arguments), "Unexpected valid arguments: \(arguments)")
        }
    }

    func testExplicitOperandSeparatorSupportsNamesBeginningWithDash() throws {
        XCTAssertEqual(try CLICommand.parse(["add", "--", "-工作"]), .add(name: "-工作"))
        XCTAssertEqual(try CLICommand.parse(["save", "--", "-工作"]), .save(name: "-工作"))
        XCTAssertEqual(try CLICommand.parse(["switch", "--", "--help"]), .switchAccount(target: "--help"))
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
}
