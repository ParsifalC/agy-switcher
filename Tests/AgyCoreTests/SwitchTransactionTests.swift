import Foundation
import XCTest
@testable import AgyCore

final class SwitchTransactionTests: XCTestCase {
    func testSwitchThenUndoRestoresPostExitOriginalBytesAndJournalsBothDirections() async throws {
        let rig = TestRig()
        // Desktop may refresh while exiting; the restoration point must be captured AFTER stop.
        rig.app.state.withValue { state in
            state.afterStop = { [credentials = rig.credentials] call in
                if call == 1 { credentials.simulateExternalChange(Fixtures.alphaRenewed) }
            }
            state.afterStart = { [credentials = rig.credentials] call in
                if call == 1 { credentials.simulateExternalChange(Fixtures.betaRenewed) }
            }
        }
        try await rig.engine.switchAccount(id: Fixtures.betaID)
        let original = RestorePoint(credential: Fixtures.alphaRenewed, accountID: Fixtures.alphaID)
        XCTAssertEqual(rig.credentials.value, Fixtures.betaRenewed)
        XCTAssertEqual(rig.vault.value.undo, original)
        XCTAssertEqual(rig.vault.value.accounts.map(\.credential), [Fixtures.alphaRenewed, Fixtures.betaRenewed])
        XCTAssertEqual(rig.vault.saved.count, 2)
        let outboundJournal = try XCTUnwrap(rig.vault.saved.first)
        XCTAssertEqual(outboundJournal.pending, PendingTransaction(original: original, wasRunning: true))
        XCTAssertEqual(outboundJournal.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertNil(outboundJournal.undo)
        XCTAssertNil(rig.vault.value.pending)
        let switched = try await rig.engine.status()
        XCTAssertEqual(switched.currentAccountID, Fixtures.betaID)
        XCTAssertTrue(switched.canUndo)
        XCTAssertFalse(switched.pendingRecovery)

        try await rig.engine.undo()
        let reverse = RestorePoint(credential: Fixtures.betaRenewed, accountID: Fixtures.betaID)
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alphaRenewed])
        XCTAssertEqual(rig.vault.value.undo, reverse)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.saved.count, 4)
        let inboundJournal = rig.vault.saved[2]
        XCTAssertEqual(inboundJournal.pending, PendingTransaction(original: reverse, wasRunning: true))
        XCTAssertEqual(inboundJournal.undo, original)
        let restored = try await rig.engine.status()
        XCTAssertEqual(restored.currentAccountID, Fixtures.alphaID)
        XCTAssertTrue(rig.app.running)
        assertEvents(rig.trace, containInOrder: [
            .stopRequested, .stopped, .stoppedChecked, .credentialRead, .vaultSaved(outboundJournal),
            .stoppedChecked, .credentialWritten(Fixtures.beta), .credentialRead, .startRequested, .started,
            .vaultSaved(rig.vault.saved[1]), .lockReleased, .lockAcquired,
            .stopped, .vaultSaved(inboundJournal), .credentialWritten(Fixtures.alphaRenewed),
            .startRequested, .vaultSaved(rig.vault.saved[3]), .lockReleased
        ])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testNoJournalOrCredentialWriteUntilExitCompletes() async throws {
        let rig = TestRig()
        let gate = AsyncGate()
        rig.app.state.withValue { $0.stopGate = gate }
        let operation = Task { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        defer { gate.open() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertTrue(rig.app.running)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertTrue(rig.lock.snapshot.held)
        gate.open()
        try await operation.value
        XCTAssertEqual(rig.credentials.value, Fixtures.beta)
        XCTAssertEqual(rig.vault.saved.first?.pending?.original.credential, Fixtures.alpha)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testCancelledQuitDoesNotMutateCredentialsJournalOrUndo() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(vault: initial)
        rig.app.state.withValue { $0.stopErrors[1] = CancellationError() }
        let error = await expectFailure { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.vault.value, initial)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertTrue(rig.app.running)
        XCTAssertEqual(rig.app.starts, 0)
        assertLockReleased(rig)
    }

    func testFailedStoppedCheckPreventsJournalAndAuthWritesAndRestartsOriginalApp() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(vault: initial)
        rig.app.state.withValue { $0.failingChecks = [1] }
        await expectFailure(containing: "injected-assertStopped") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertEqual(rig.vault.value, initial)
        XCTAssertTrue(rig.app.running)
        assertEvents(rig.trace, containInOrder: [.stopped, .stoppedChecked, .startRequested, .started, .lockReleased])
        assertLockReleased(rig)
    }

    func testFailedJournalSavePreventsAuthMutationAndRestartsOriginalApp() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        rig.vault.state.withValue { $0.failingSaves = [1] }
        await expectFailure(containing: "injected-vaultSave") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.vault.value, initial)
        XCTAssertTrue(rig.vault.saved.isEmpty)
        XCTAssertEqual(rig.vault.attempts.count, 1)
        XCTAssertEqual(rig.vault.attempts.first?.pending?.original.credential, Fixtures.alphaRenewed)
        XCTAssertTrue(rig.app.running)
        XCTAssertEqual(rig.app.starts, 1)
        assertEvents(rig.trace, containInOrder: [
            .stopped, .vaultSaveAttempt(try XCTUnwrap(rig.vault.attempts.first)),
            .vaultLoaded, .startRequested, .started, .lockReleased
        ])
        assertLockReleased(rig)
    }

    func testJournalSaveErrorAfterPersistenceReadsBackJournalBeforeRollback() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        rig.vault.state.withValue { $0.failingSavesAfterMutation = [1] }
        await expectFailure(containing: "已恢复切换前的账号") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        let journal = try XCTUnwrap(rig.vault.saved.first)
        XCTAssertEqual(journal.pending, PendingTransaction(
            original: RestorePoint(credential: Fixtures.alphaRenewed, accountID: Fixtures.alphaID), wasRunning: true
        ))
        XCTAssertEqual(journal.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.alphaRenewed])
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.vault.attempts.count, 2)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts[0].name, "Alpha")
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThan(rig.vault.value.accounts[0].savedAt, initial.accounts[0].savedAt)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertTrue(rig.app.running)
        XCTAssertEqual(rig.app.starts, 1)
        assertEvents(rig.trace, containInOrder: [
            .vaultSaved(journal), .vaultLoaded, .stopRequested, .stopped, .stoppedChecked,
            .credentialWritten(Fixtures.alphaRenewed), .startRequested, .started, .credentialRead,
            .vaultSaved(rig.vault.value)
        ])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPostExitCredentialReadFailurePreservesOriginalRunningStateBeforeAnyJournalWrite() async throws {
        for wasRunning in [true, false] {
            let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
            let rig = TestRig(vault: initial, running: wasRunning)
            // switchAccount reads once to detect the current identity, then again after exit.
            rig.credentials.state.withValue { $0.failingReads = [2] }
            await expectFailure(containing: "injected-credentialRead") {
                try await rig.engine.switchAccount(id: Fixtures.betaID)
            }
            XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
            XCTAssertTrue(rig.credentials.writes.isEmpty)
            XCTAssertEqual(rig.vault.value, initial)
            XCTAssertTrue(rig.vault.attempts.isEmpty)
            XCTAssertEqual(rig.app.running, wasRunning)
            XCTAssertEqual(rig.app.stops, 1)
            XCTAssertEqual(rig.app.starts, wasRunning ? 1 : 0)
            assertEvents(rig.trace, containInOrder: [.stopped, .stoppedChecked, .credentialRead, .lockReleased])
            assertLockReleased(rig)
        }
    }

    func testSignedOutOriginalStateCanBeRestoredByUndoWithoutDroppingSavedAccounts() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(credential: nil, vault: initial, running: false)
        try await rig.engine.switchAccount(id: Fixtures.betaID)
        let signedOut = RestorePoint(credential: nil, accountID: nil)
        XCTAssertEqual(rig.vault.value.undo, signedOut)
        XCTAssertEqual(rig.vault.saved.first?.pending, PendingTransaction(original: signedOut, wasRunning: false))
        XCTAssertEqual(rig.credentials.value, Fixtures.beta)
        try await rig.engine.undo()
        XCTAssertNil(rig.credentials.value)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, nil])
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts.map(\.credential), initial.accounts.map(\.credential))
        XCTAssertEqual(rig.vault.value.undo, RestorePoint(credential: Fixtures.beta, accountID: Fixtures.betaID))
        XCTAssertNil(rig.vault.value.pending)
        let status = try await rig.engine.status()
        XCTAssertNil(status.currentAccountID)
        XCTAssertNil(status.currentLabel)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPrepareAddAccountRefreshesSavedAccountClearsLocallyAndSupportsUndo() async throws {
        let rig = TestRig()
        rig.app.state.withValue { state in
            state.afterStop = { [credentials = rig.credentials] call in
                if call == 1 { credentials.simulateExternalChange(Fixtures.alphaRenewed) }
            }
        }
        let result = try await rig.engine.prepareAddAccount()
        XCTAssertEqual(result, AddPreparationResult(alreadySignedOut: false, autoSavedAccountName: nil, preservedAccountName: "Alpha"))
        let original = RestorePoint(credential: Fixtures.alphaRenewed, accountID: Fixtures.alphaID)
        XCTAssertNil(rig.credentials.value)
        XCTAssertEqual(rig.credentials.writes, [nil])
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.value.undo, original)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertTrue(rig.app.running)
        let journal = try XCTUnwrap(rig.vault.saved.first)
        XCTAssertEqual(journal.pending, PendingTransaction(original: original, wasRunning: true))
        XCTAssertNil(journal.undo)

        try await rig.engine.undo()
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.value.undo, RestorePoint(credential: nil, accountID: nil))
        XCTAssertNil(rig.vault.value.pending)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPrepareAddAccountAutoSavesUnsavedAccountAndAvoidsNameCollision() async throws {
        var existing = Vault()
        existing.accounts = [
            SavedAccount(id: Fixtures.betaID, name: "alpha@example.test", savedAt: Date(timeIntervalSince1970: 1), credential: Fixtures.beta)
        ]
        let rig = TestRig(credential: Fixtures.alpha, vault: existing)
        let result = try await rig.engine.prepareAddAccount()
        XCTAssertEqual(result, AddPreparationResult(alreadySignedOut: false, autoSavedAccountName: "alpha@example.test (2)", preservedAccountName: nil))
        XCTAssertNil(rig.credentials.value)
        XCTAssertEqual(rig.vault.value.accounts.count, 2)
        let autoSaved = try XCTUnwrap(rig.vault.value.accounts.last)
        XCTAssertEqual(autoSaved.name, "alpha@example.test (2)")
        XCTAssertEqual(autoSaved.credential, Fixtures.alpha)
        XCTAssertEqual(rig.vault.value.undo, RestorePoint(credential: Fixtures.alpha, accountID: autoSaved.id))
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPrepareAddAccountWhenAlreadySignedOutPreservesUndoAndOpensAppIfStopped() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let stoppedRig = TestRig(credential: nil, vault: initial, running: false)
        let stoppedResult = try await stoppedRig.engine.prepareAddAccount()
        XCTAssertEqual(stoppedResult, AddPreparationResult(alreadySignedOut: true, autoSavedAccountName: nil, preservedAccountName: nil))
        XCTAssertTrue(stoppedRig.app.running)
        XCTAssertEqual(stoppedRig.app.stops, 0)
        XCTAssertEqual(stoppedRig.app.starts, 1)
        XCTAssertTrue(stoppedRig.credentials.writes.isEmpty)
        XCTAssertEqual(stoppedRig.vault.value, initial)
        assertLockReleased(stoppedRig)

        let runningRig = TestRig(credential: nil, vault: initial, running: true)
        let runningResult = try await runningRig.engine.prepareAddAccount()
        XCTAssertEqual(runningResult, AddPreparationResult(alreadySignedOut: true, autoSavedAccountName: nil, preservedAccountName: nil))
        XCTAssertTrue(runningRig.app.running)
        XCTAssertEqual(runningRig.app.stops, 0)
        XCTAssertEqual(runningRig.app.starts, 0)
        XCTAssertTrue(runningRig.credentials.writes.isEmpty)
        XCTAssertEqual(runningRig.vault.value, initial)
        assertLockReleased(runningRig)
    }

    func testPrepareAddAccountClearsSignedOutMetadataWithoutClobberingUndo() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let metadataOnly = try XCTUnwrap(CredentialSnapshot(
            keychain: Data(#"{"auth_method":"consumer"}"#.utf8),
            fallback: nil
        ).encoded())
        let rig = TestRig(credential: metadataOnly, vault: initial, running: true)
        let result = try await rig.engine.prepareAddAccount()
        XCTAssertEqual(result, AddPreparationResult(alreadySignedOut: true, autoSavedAccountName: nil, preservedAccountName: nil))
        XCTAssertNil(rig.credentials.value)
        XCTAssertEqual(rig.credentials.writes, [nil])
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPrepareAddAccountRollsBackOnStartFailureAndRejectsPendingRecovery() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alpha, vault: initial, running: true)
        rig.app.state.withValue { $0.startFaults[1] = .beforeStarting }
        await expectFailure(containing: "已恢复操作前的账号") {
            _ = try await rig.engine.prepareAddAccount()
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertEqual(rig.credentials.writes, [nil, Fixtures.alpha])
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)

        var pendingVault = initial
        pendingVault.pending = PendingTransaction(original: RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID), wasRunning: true)
        let blockedRig = TestRig(credential: Fixtures.alpha, vault: pendingVault)
        await expectFailure(containing: "agy-switcher recover") {
            _ = try await blockedRig.engine.prepareAddAccount()
        }
        XCTAssertTrue(blockedRig.credentials.writes.isEmpty)
        assertLockReleased(blockedRig)
    }

    func testAddAccountWaitsForLoginAndAutoSavesBothPreviousAndNewAccounts() async throws {
        let rig = TestRig(credential: Fixtures.alpha, vault: Vault(), running: true)
        let lockHeldWhileWaiting = Locked<Bool>(true)
        let result = try await rig.engine.addAccount(
            name: "Work",
            timeout: .seconds(2),
            pollInterval: .milliseconds(10)
        ) { [rig, lockHeldWhileWaiting] preparation in
            XCTAssertEqual(preparation.autoSavedAccountName, "alpha@example.test")
            lockHeldWhileWaiting.withValue { $0 = rig.lock.snapshot.held }
            XCTAssertNil(rig.credentials.value)
            rig.credentials.simulateExternalChange(Fixtures.beta)
        }
        XCTAssertFalse(lockHeldWhileWaiting.withValue { $0 })
        XCTAssertEqual(result.savedAccountName, "Work")
        XCTAssertFalse(result.refreshedExistingAccount)
        XCTAssertNil(result.ignoredRequestedName)
        XCTAssertEqual(rig.vault.value.accounts.map(\.name), ["alpha@example.test", "Work"])
        XCTAssertEqual(rig.vault.value.accounts.map(\.credential), [Fixtures.alpha, Fixtures.beta])
        XCTAssertEqual(rig.vault.value.undo?.credential, Fixtures.alpha)
        XCTAssertNil(rig.vault.value.pending)
        assertLockReleased(rig)
    }

    func testAddAccountProtectsRequestedNameFromAutoSavedOldAccountAndSupportsAutoNaming() async throws {
        let rig = TestRig(credential: Fixtures.alpha, vault: Vault(), running: true)
        let namedResult = try await rig.engine.addAccount(
            name: "alpha@example.test",
            timeout: .seconds(2),
            pollInterval: .milliseconds(10)
        ) { [rig] preparation in
            XCTAssertEqual(preparation.autoSavedAccountName, "alpha@example.test (2)")
            rig.credentials.simulateExternalChange(Fixtures.beta)
        }
        XCTAssertEqual(namedResult.savedAccountName, "alpha@example.test")
        XCTAssertEqual(rig.vault.value.accounts.map(\.name), ["alpha@example.test (2)", "alpha@example.test"])
        assertLockReleased(rig)

        let autoRig = TestRig(credential: Fixtures.alpha, vault: Vault(), running: true)
        let autoResult = try await autoRig.engine.addAccount(
            name: "",
            timeout: .seconds(2),
            pollInterval: .milliseconds(10)
        ) { [autoRig] _ in
            autoRig.credentials.simulateExternalChange(Fixtures.beta)
        }
        XCTAssertEqual(autoResult.savedAccountName, "beta@example.test")
        XCTAssertEqual(autoRig.vault.value.accounts.map(\.name), ["alpha@example.test", "beta@example.test"])
        assertLockReleased(autoRig)
    }

    func testAddAccountRejectsDuplicateNameBeforeStoppingApp() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(credential: Fixtures.alpha, vault: initial, running: true)
        await expectFailure(containing: "这个名称已用于已有账号") {
            _ = try await rig.engine.addAccount(name: "Beta", timeout: .seconds(1), pollInterval: .milliseconds(10))
        }
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.vault.value, initial)
        assertLockReleased(rig)
    }

    func testAddAccountRefreshesExistingAccountWithoutRenamingItOnSameAccountReLogin() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(credential: Fixtures.alpha, vault: initial, running: true)
        let result = try await rig.engine.addAccount(
            name: "Work",
            timeout: .seconds(2),
            pollInterval: .milliseconds(10)
        ) { [rig] _ in
            rig.credentials.simulateExternalChange(Fixtures.alphaRenewed)
        }
        XCTAssertEqual(result.savedAccountName, "Alpha")
        XCTAssertTrue(result.refreshedExistingAccount)
        XCTAssertEqual(result.ignoredRequestedName, "Work")
        XCTAssertEqual(rig.vault.value.accounts.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        assertLockReleased(rig)
    }

    func testAddAccountStopsWhenAppExitsWithoutLoginAndOnTimeoutOrFatalReadError() async throws {
        let exitRig = TestRig(credential: Fixtures.alpha, vault: Fixtures.twoAccounts(), running: true)
        await expectFailure(containing: "Antigravity 已退出且尚未完成登录") {
            _ = try await exitRig.engine.addAccount(
                name: "Work",
                timeout: .seconds(2),
                pollInterval: .milliseconds(10)
            ) { [exitRig] _ in
                exitRig.app.state.withValue { $0.running = false }
            }
        }
        XCTAssertEqual(exitRig.vault.value.undo?.credential, Fixtures.alpha)
        assertLockReleased(exitRig)

        let timeoutRig = TestRig(credential: Fixtures.alpha, vault: Fixtures.twoAccounts(), running: true)
        await expectFailure(containing: "等待新账号登录超时") {
            _ = try await timeoutRig.engine.addAccount(
                name: "Work",
                timeout: .milliseconds(40),
                pollInterval: .milliseconds(10)
            )
        }
        XCTAssertEqual(timeoutRig.vault.value.undo?.credential, Fixtures.alpha)
        assertLockReleased(timeoutRig)

        let errorRig = TestRig(credential: Fixtures.alpha, vault: Fixtures.twoAccounts(), running: true)
        await expectFailure(containing: "等待登录时无法读取凭据") {
            _ = try await errorRig.engine.addAccount(
                name: "Work",
                timeout: .seconds(2),
                pollInterval: .milliseconds(10)
            ) { [errorRig] _ in
                let nextRead = errorRig.credentials.state.withValue { $0.reads + 1 }
                errorRig.credentials.state.withValue { _ = $0.failingReads.insert(nextRead) }
            }
        }
        assertLockReleased(errorRig)
    }

    func testAddAccountAbortsAutoSaveIfUndoRunsDuringWait() async throws {
        let rig = TestRig(credential: Fixtures.alpha, vault: Fixtures.twoAccounts(), running: true)
        let enteredWait = AsyncGate()
        let addTask = Task {
            try await rig.engine.addAccount(
                name: "Work",
                timeout: .seconds(2),
                pollInterval: .milliseconds(10)
            ) { _ in
                enteredWait.open()
            }
        }
        // Wait until preparation finishes and releases lock, then invoke undo concurrently.
        await enteredWait.wait()
        try await rig.engine.undo()
        await expectFailure(containing: "等待期间检测到其他切换操作") {
            _ = try await addTask.value
        }
        XCTAssertEqual(rig.vault.value.accounts.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        assertLockReleased(rig)
    }
}
