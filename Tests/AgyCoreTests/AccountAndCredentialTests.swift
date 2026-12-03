import Foundation
import XCTest
@testable import AgyCore

final class AccountAndCredentialTests: XCTestCase {
    func testSavingTwoAccountsDeduplicatesIdentityAndUpdatesCredentialsInPlace() async throws {
        let rig = TestRig(vault: Vault())
        try await rig.engine.saveCurrent(name: "  Personal  ")
        let first = try XCTUnwrap(rig.vault.value.accounts.first)
        XCTAssertEqual(first.name, "Personal")
        XCTAssertEqual(first.credential, Fixtures.alpha)

        rig.credentials.simulateExternalChange(Fixtures.beta)
        try await rig.engine.saveCurrent(name: "Work")
        let second = try XCTUnwrap(rig.vault.value.accounts.last)
        XCTAssertNotEqual(first.id, second.id)

        // Case/whitespace normalization and rotating BOTH tokens must keep one identity.
        rig.credentials.simulateExternalChange(Fixtures.alphaRenewed)
        try await rig.engine.saveCurrent(name: "Personal renewed")
        try await rig.engine.saveCurrent(name: "Personal renewed")
        let accounts = rig.vault.value.accounts
        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts[0].id, first.id)
        XCTAssertEqual(accounts[0].name, "Personal renewed")
        XCTAssertEqual(accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThanOrEqual(accounts[0].savedAt, first.savedAt)
        XCTAssertEqual(accounts[1], second)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertNil(rig.vault.value.undo)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertEqual(rig.app.starts, 0)
        let status = try await rig.engine.status()
        XCTAssertEqual(status.currentAccountID, first.id)
        XCTAssertEqual(status.currentLabel, "Personal renewed")
        XCTAssertEqual(status.accounts.map(\.id), [first.id, second.id])
        assertLockReleased(rig)
    }

    func testDuplicateDisplayNameDoesNotOverwriteAnotherAccount() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(credential: Fixtures.betaRenewed, vault: initial)
        await expectFailure(containing: "这个名称已用于另一个账号") {
            try await rig.engine.saveCurrent(name: "Alpha")
        }
        XCTAssertEqual(rig.vault.value, initial)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertEqual(rig.credentials.value, Fixtures.betaRenewed)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        assertLockReleased(rig)
    }

    func testSavingExistingAccountWithoutNamePreservesNameAndUndoWhileRefreshingTokens() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        for name in ["", "   "] {
            try await rig.engine.saveCurrent(name: name)
            let updated = try XCTUnwrap(rig.vault.value.accounts.first)
            XCTAssertEqual(updated.id, Fixtures.alphaID)
            XCTAssertEqual(updated.name, "Alpha")
            XCTAssertEqual(updated.credential, Fixtures.alphaRenewed)
            XCTAssertGreaterThan(updated.savedAt, initial.accounts[0].savedAt)
            XCTAssertEqual(rig.vault.value.accounts.count, 2)
            XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
            XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
            XCTAssertNil(rig.vault.value.pending)
        }
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertEqual(rig.app.starts, 0)
        assertLockReleased(rig)
    }

    func testSaveRejectsControlCharactersEvenWhenTrimmingWouldRemoveThem() async throws {
        let controls = Array(0...31) + Array(127...159) + [0x200B, 0x202E, 0xFEFF]
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        for codePoint in controls {
            let control = String(try XCTUnwrap(UnicodeScalar(codePoint)))
            for name in ["Alpha\(control)Beta", "\(control)Alpha", "Alpha\(control)"] {
                let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
                await expectFailure { try await rig.engine.saveCurrent(name: name) }
                XCTAssertEqual(rig.vault.value, initial, "control scalar \(codePoint)")
                XCTAssertTrue(rig.vault.attempts.isEmpty)
                XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
                XCTAssertTrue(rig.credentials.writes.isEmpty)
                XCTAssertEqual(rig.app.stops, 0)
                XCTAssertEqual(rig.app.starts, 0)
                assertLockReleased(rig)
            }
        }
    }

    func testStatusListsSavedSummariesUnderOperationLockWithoutMutatingState() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        let status = try await rig.engine.status()
        XCTAssertEqual(status.accounts, initial.accounts.map {
            AccountSummary(id: $0.id, name: $0.name, savedAt: $0.savedAt)
        })
        XCTAssertEqual(status.currentAccountID, Fixtures.alphaID)
        XCTAssertEqual(status.currentLabel, "Alpha")
        XCTAssertTrue(status.canUndo)
        XCTAssertFalse(status.pendingRecovery)
        XCTAssertEqual(status.appVersion, "test-only")
        XCTAssertEqual(rig.vault.value, initial)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertEqual(rig.app.starts, 0)
        XCTAssertEqual(rig.lock.snapshot.acquisitions, 1)
        assertEvents(rig.trace, containInOrder: [
            .lockAcquired, .vaultLoaded, .credentialRead, .versionChecked, .lockReleased
        ])
        assertLockReleased(rig)
    }

    func testSwitchingToCurrentIdentityRefreshesSnapshotWithoutReplayingOldTokens() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        try await rig.engine.switchAccount(id: Fixtures.alphaID)
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.value.accounts[0].id, Fixtures.alphaID)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertEqual(rig.vault.value.undo, initial.undo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.saved.count, 1)
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertEqual(rig.app.starts, 0)
        assertLockReleased(rig)
    }

    func testWrappedExpiredCredentialPreservesEveryByteThroughSaveAndRestore() async throws {
        let raw = Fixtures.alphaRenewed
        let parsed = try Credential(raw)
        XCTAssertEqual(parsed.identity, "email:alpha@example.test")
        XCTAssertEqual(parsed.email, "ALPHA@example.test")
        XCTAssertEqual(try Credential(Fixtures.alpha).identity, parsed.identity)
        let prefixLength = Data("go-keyring-base64:".utf8).count
        XCTAssertEqual(Data(base64Encoded: raw.dropFirst(prefixLength)), Fixtures.alphaRenewedJSON)

        let rig = TestRig(credential: raw, vault: Vault())
        try await rig.engine.saveCurrent(name: "Expired access, usable refresh")
        let account = try XCTUnwrap(rig.vault.value.accounts.first)
        XCTAssertEqual(account.credential, raw)
        // Expiry is in 2001, but access/refresh tokens and provider fields remain usable.
        rig.credentials.simulateExternalChange(Fixtures.beta)
        try await rig.engine.switchAccount(id: account.id)
        XCTAssertEqual(rig.credentials.writes, [raw])
        XCTAssertEqual(rig.credentials.value, raw)
        XCTAssertEqual(rig.vault.value.accounts[0].credential, raw)
        XCTAssertEqual(rig.vault.value.undo, RestorePoint(credential: Fixtures.beta, accountID: nil))
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testEmailAbsentIdentityUsesRefreshTokenAndIgnoresAccessRotation() async throws {
        let first = Data(#"{"token":{"access_token":"old-access","refresh_token":"same-refresh"}}"#.utf8)
        let renewed = Data(#"{"id_token_email":"  ","token":{"access_token":"new-access","refresh_token":"same-refresh"},"unknown":true}"#.utf8)
        XCTAssertNil(try Credential(first).email)
        XCTAssertEqual(try Credential(first).identity,
                       "refresh:c0bd7211f5c058501d12594ec8767a893a16dc1feee0aaee7ec97c012569ac03")
        XCTAssertEqual(try Credential(first).identity, try Credential(renewed).identity)
        XCTAssertNotEqual(try Credential(first).identity, try Credential(Fixtures.beta).identity)
        let rig = TestRig(credential: first, vault: Vault())
        let unsaved = try await rig.engine.status()
        XCTAssertNil(unsaved.currentAccountID)
        XCTAssertEqual(unsaved.currentLabel, "已登录账号")
        try await rig.engine.saveCurrent(name: "")
        let id = try XCTUnwrap(rig.vault.value.accounts.first?.id)
        XCTAssertEqual(rig.vault.value.accounts.first?.name, "账号 1")
        rig.credentials.simulateExternalChange(renewed)
        try await rig.engine.saveCurrent(name: "Opaque account")
        XCTAssertEqual(rig.vault.value.accounts.count, 1)
        XCTAssertEqual(rig.vault.value.accounts.first?.id, id)
        XCTAssertEqual(rig.vault.value.accounts.first?.credential, renewed)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        assertLockReleased(rig)
    }

    func testInvalidCredentialsCannotBeSavedAndLeaveVaultUntouched() async throws {
        let invalid: [Data] = [
            Data(),
            Data("go-keyring-base64:%%%".utf8),
            Fixtures.wrapped(Data("not-json".utf8)),
            Data(#"{"token":{"access_token":"access-only"}}"#.utf8),
            Data(#"{"token":{"access_token":"access","refresh_token":""}}"#.utf8),
            Data(#"{"token":{"access_token":"","refresh_token":"refresh"}}"#.utf8),
            Data(repeating: 0x61, count: 128 * 1024 + 1)
        ]
        for (index, raw) in invalid.enumerated() {
            XCTAssertThrowsError(try Credential(raw), "invalid fixture \(index)")
            let initial = Fixtures.twoAccounts()
            let rig = TestRig(credential: raw, vault: initial)
            await expectFailure { try await rig.engine.saveCurrent(name: "Invalid") }
            XCTAssertEqual(rig.vault.value, initial, "invalid fixture \(index)")
            XCTAssertTrue(rig.vault.attempts.isEmpty)
            XCTAssertTrue(rig.credentials.writes.isEmpty)
            XCTAssertEqual(rig.app.stops, 0)
            assertLockReleased(rig)
        }
    }
}
