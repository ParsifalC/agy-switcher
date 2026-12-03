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
}
