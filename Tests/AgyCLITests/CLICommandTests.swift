import Foundation
import XCTest
import AgyCore
@testable import AgySwitcher

final class CLICommandTests: XCTestCase {
    func testHelpAndDefaultsParseWithoutCreatingLiveEnvironment() throws {
        XCTAssertEqual(try CLICommand.parse([]), .list)
        XCTAssertEqual(try CLICommand.parse(["--help"]), .help)
        XCTAssertEqual(try CLICommand.parse(["switch", "-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["save"]), .save(name: ""))
        XCTAssertEqual(try CLICommand.parse(["undo"]), .back)
        XCTAssertEqual(try CLICommand.parse(["recover"]), .recover)
    }

    func testInvalidArgumentsFailBeforeAccountAccess() {
        for arguments in [["unknown"], ["switch"], ["list", "extra"],
                          ["save", "one", "two"], ["save", ""],
                          ["save", "name\nnext"], ["switch", "name\t"],
                          ["save", "-option"], ["save", String(repeating: "a", count: 81)]] {
            XCTAssertThrowsError(try CLICommand.parse(arguments), "Unexpected valid arguments: \(arguments)")
        }
    }

    func testExplicitOperandSeparatorSupportsNamesBeginningWithDash() throws {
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
}
