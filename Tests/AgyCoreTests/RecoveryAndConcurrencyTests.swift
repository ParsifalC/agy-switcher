import Foundation
import XCTest
@testable import AgyCore

final class RecoveryAndConcurrencyTests: XCTestCase {
    func testTargetWriteFailureAutomaticallyRestoresOriginalAndLeavesPreviousUndo() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        // First write is the target; second is rollback.
        rig.credentials.state.withValue { $0.faults[1] = .afterMutation }
        await expectFailure(containing: "已恢复切换前的账号") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alphaRenewed])
        XCTAssertEqual(rig.vault.value.version, initial.version)
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts[0].name, initial.accounts[0].name)
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThan(rig.vault.value.accounts[0].savedAt, initial.accounts[0].savedAt)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.vault.attempts.count, 2)
        let journal = try XCTUnwrap(rig.vault.saved.first)
        XCTAssertEqual(journal.pending, PendingTransaction(
            original: RestorePoint(credential: Fixtures.alphaRenewed, accountID: Fixtures.alphaID), wasRunning: true
        ))
        XCTAssertEqual(journal.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.vault.saved.last, rig.vault.value)
        XCTAssertEqual(rig.app.starts, 1, "rollback restarts the app after the failed target write")
        assertEvents(rig.trace, containInOrder: [
            .vaultSaved(journal), .credentialWrite(Fixtures.beta), .credentialWritten(Fixtures.beta),
            .stopRequested, .stopped, .stoppedChecked,
            .credentialWrite(Fixtures.alphaRenewed), .credentialWritten(Fixtures.alphaRenewed),
            .startRequested, .started, .credentialRead, .vaultSaved(rig.vault.value)
        ])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testStartFailureAfterTargetWriteRollsBackAndRestoresOriginalRunningState() async throws {
        let rig = TestRig()
        rig.app.state.withValue { $0.startFaults[1] = .beforeStarting }
        await expectFailure(containing: "已恢复切换前的账号") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha])
        XCTAssertTrue(rig.app.running)
        XCTAssertEqual(rig.app.stops, 2)
        XCTAssertEqual(rig.app.starts, 2, "the failed launch and the rollback launch are separate attempts")
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertNotNil(rig.vault.saved.first?.pending)
        XCTAssertNil(rig.vault.saved.last?.pending)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertNil(rig.vault.value.undo)
        XCTAssertEqual(rig.vault.value.accounts.map(\.credential), [Fixtures.alpha, Fixtures.beta])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testRollbackFailureKeepsPendingAndRecoverRepairsIt() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(vault: initial)
        // Target write mutates and throws. Rollback write mutates and throws too.
        rig.credentials.state.withValue {
            $0.faults[1] = .afterMutation
            $0.faults[2] = .afterMutation
        }
        await expectFailure(containing: "自动恢复也未完成") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha])
        let pending = try XCTUnwrap(rig.vault.value.pending)
        XCTAssertEqual(pending.original, RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID))
        XCTAssertEqual(pending.wasRunning, true)
        XCTAssertEqual(rig.vault.saved.count, 1)
        XCTAssertEqual(rig.vault.attempts.count, 1)
        XCTAssertFalse(rig.app.running)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        assertLockReleased(rig)

        // Status must expose recovery while every ordinary mutation remains fenced.
        let status = try await rig.engine.status()
        XCTAssertTrue(status.pendingRecovery)
        XCTAssertTrue(status.canUndo)
        XCTAssertEqual(status.currentAccountID, Fixtures.alphaID)
        await expectFailure(containing: "上次切换中断") { try await rig.engine.saveCurrent(name: "blocked") }
        await expectFailure(containing: "上次切换中断") { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        await expectFailure(containing: "上次切换中断") { try await rig.engine.undo() }
        XCTAssertEqual(rig.vault.value.pending, pending)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha])
        XCTAssertEqual(rig.vault.attempts.count, 1)

        let restartedEngine = rig.anotherEngine()
        try await restartedEngine.recover()
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha, Fixtures.alpha])
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.vault.saved.last?.accounts.map(\.credential), [Fixtures.alpha, Fixtures.beta])
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testCommitFailureRollsBackToOriginalAndDoesNotLeavePending() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        // Journal succeeds; commit is the second vault save.
        rig.vault.state.withValue { $0.failingSaves = [2] }
        await expectFailure(containing: "已恢复切换前的账号") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alphaRenewed])
        XCTAssertEqual(rig.vault.value.version, initial.version)
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts[0].name, initial.accounts[0].name)
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThan(rig.vault.value.accounts[0].savedAt, initial.accounts[0].savedAt)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertEqual(rig.vault.saved.count, 2, "journal and rollback are durable")
        XCTAssertEqual(rig.vault.attempts.count, 3, "the commit fails before it persists")
        XCTAssertTrue(rig.vault.saved[0].pending != nil)
        XCTAssertNil(rig.vault.saved[1].pending)
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testRecoveryRestoresPreviouslySignedOutAndStoppedState() async throws {
        let initial = Fixtures.twoAccounts()
        let rig = TestRig(credential: nil, vault: initial, running: false)
        var journal = initial
        journal.pending = PendingTransaction(original: RestorePoint(credential: nil, accountID: nil), wasRunning: false)
        rig.vault.state.withValue { $0.value = journal }
        rig.credentials.simulateExternalChange(Fixtures.beta)
        try await rig.engine.recover()
        XCTAssertNil(rig.credentials.value)
        XCTAssertEqual(rig.credentials.writes, [nil])
        XCTAssertFalse(rig.app.running)
        XCTAssertEqual(rig.app.starts, 0)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.accounts, initial.accounts)
        XCTAssertEqual(rig.vault.saved.count, 1)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testCommitSaveErrorAfterPersistenceRestoresJournalBeforeRollbackWrites() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(credential: Fixtures.alphaRenewed, vault: initial)
        rig.vault.state.withValue { $0.failingSavesAfterMutation = [2] }
        await expectFailure(containing: "已恢复切换前的账号") {
            try await rig.engine.switchAccount(id: Fixtures.betaID)
        }
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alphaRenewed])
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.saved.count, 4, "journal, persisted commit, replacement journal, recovery")
        XCTAssertEqual(rig.vault.attempts.count, 4)
        let journal = try XCTUnwrap(rig.vault.saved.first)
        let committed = try XCTUnwrap(rig.vault.saved.dropFirst().first)
        let replacement = try XCTUnwrap(rig.vault.saved.dropFirst(2).first)
        XCTAssertEqual(journal.pending, PendingTransaction(
            original: RestorePoint(credential: Fixtures.alphaRenewed, accountID: Fixtures.alphaID), wasRunning: true
        ))
        XCTAssertEqual(journal.undo, Fixtures.previousUndo)
        XCTAssertNil(committed.pending)
        XCTAssertEqual(committed.undo, journal.pending?.original)
        XCTAssertEqual(replacement, journal)
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts[0].name, "Alpha")
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThan(rig.vault.value.accounts[0].savedAt, initial.accounts[0].savedAt)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertTrue(rig.app.running)
        assertEvents(rig.trace, containInOrder: [
            .vaultSaved(journal), .credentialWritten(Fixtures.beta), .vaultSaved(committed),
            .stopRequested, .stopped, .vaultLoaded, .vaultSaved(replacement),
            .stoppedChecked, .credentialWritten(Fixtures.alphaRenewed),
            .started, .credentialRead, .vaultSaved(rig.vault.value)
        ])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testRollbackRejectsWrongOrMalformedLiveIdentityAfterRestartAndKeepsPendingForRetry() async throws {
        let unexpectedCredentials: [Data?] = [Fixtures.betaRenewed, Data("malformed synthetic credential".utf8), nil]
        for unexpected in unexpectedCredentials {
            let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
            let rig = TestRig(vault: initial)
            rig.credentials.state.withValue { $0.faults[1] = .afterMutation }
            rig.app.state.withValue { state in
                state.afterStart = { [credentials = rig.credentials] call in
                    if call == 1 { credentials.simulateExternalChange(unexpected) }
                }
            }
            await expectFailure(containing: "自动恢复也未完成") {
                try await rig.engine.switchAccount(id: Fixtures.betaID)
            }
            let pending = try XCTUnwrap(rig.vault.value.pending)
            XCTAssertEqual(pending.original, RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID))
            XCTAssertTrue(pending.wasRunning)
            XCTAssertEqual(rig.credentials.value, unexpected)
            XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha])
            XCTAssertEqual(rig.vault.saved.count, 1)
            XCTAssertEqual(rig.vault.attempts.count, 1, "identity verification must precede clearing pending")
            XCTAssertEqual(rig.vault.value.accounts.map(\.credential), initial.accounts.map(\.credential))
            XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
            assertEvents(rig.trace, containInOrder: [.credentialWritten(Fixtures.alpha), .started, .credentialRead, .lockReleased])
            assertLockReleased(rig)

            let status = try await rig.engine.status()
            XCTAssertTrue(status.pendingRecovery)
            XCTAssertTrue(status.canUndo)
            await expectFailure(containing: "上次切换中断") { try await rig.engine.saveCurrent(name: "blocked") }
            XCTAssertEqual(rig.vault.value.pending, pending)
            try await rig.anotherEngine().recover()
            XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
            XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha, Fixtures.alpha])
            XCTAssertNil(rig.vault.value.pending)
            XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
            XCTAssertEqual(rig.vault.saved.count, 2)
            XCTAssertTrue(rig.app.running)
            assertProtectedWrites(rig)
            assertLockReleased(rig)
        }
    }

    func testRecoveryAcceptsRefreshedTokensForOriginalIdentityAndUpdatesExistingAccount() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        var journal = initial
        journal.pending = PendingTransaction(
            original: RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID), wasRunning: true
        )
        let rig = TestRig(credential: Fixtures.beta, vault: journal, running: false)
        rig.app.state.withValue { state in
            state.afterStart = { [credentials = rig.credentials] _ in
                credentials.simulateExternalChange(Fixtures.alphaRenewed)
            }
        }
        try await rig.engine.recover()
        XCTAssertEqual(rig.credentials.writes, [Fixtures.alpha])
        XCTAssertEqual(rig.credentials.value, Fixtures.alphaRenewed)
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts[0].name, "Alpha")
        XCTAssertEqual(rig.vault.value.accounts[0].credential, Fixtures.alphaRenewed)
        XCTAssertGreaterThan(rig.vault.value.accounts[0].savedAt, initial.accounts[0].savedAt)
        XCTAssertEqual(rig.vault.value.accounts[1], initial.accounts[1])
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.saved.count, 1)
        XCTAssertTrue(rig.app.running)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPendingJournalAllowsStatusAndBlocksMutationsUntilRecover() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        var pendingVault = initial
        pendingVault.pending = PendingTransaction(original: RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID), wasRunning: true)
        let rig = TestRig(vault: pendingVault)
        await expectFailure(containing: "上次切换中断") { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        await expectFailure(containing: "上次切换中断") { try await rig.engine.undo() }
        await expectFailure(containing: "上次切换中断") { try await rig.engine.saveCurrent(name: "should not write") }
        await expectFailure(containing: "上次切换中断") { _ = try await rig.engine.renameAccount(id: Fixtures.betaID, to: "blocked") }
        await expectFailure(containing: "上次切换中断") { _ = try await rig.engine.removeAccount(id: Fixtures.betaID) }
        let status = try await rig.engine.status()
        XCTAssertEqual(status.accounts, initial.accounts.map {
            AccountSummary(id: $0.id, name: $0.name, savedAt: $0.savedAt)
        })
        XCTAssertEqual(status.currentAccountID, Fixtures.alphaID)
        XCTAssertEqual(status.currentLabel, "Alpha")
        XCTAssertTrue(status.pendingRecovery)
        XCTAssertTrue(status.canUndo)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        XCTAssertEqual(rig.vault.value, pendingVault)
        XCTAssertEqual(rig.app.stops, 0)
        XCTAssertEqual(rig.app.starts, 0)
        assertLockReleased(rig)
    }

    func testConcurrentEnginesUseOperationLockAndOnlyOneTransactionMutatesState() async throws {
        let rig = TestRig()
        let gate = AsyncGate()
        rig.app.state.withValue { $0.stopGate = gate }
        let first = Task { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        defer { gate.open() }
        await fulfillment(of: [gate.entered], timeout: 3)
        let secondEngine = rig.anotherEngine()
        let second = Task { try await secondEngine.switchAccount(id: Fixtures.alphaID) }
        let secondError = await expectFailure { try await second.value }
        XCTAssertEqual(secondError as? InjectedFailure, .lockUnavailable)
        XCTAssertEqual(rig.lock.snapshot.rejections, 1)
        XCTAssertTrue(rig.lock.snapshot.held)
        XCTAssertEqual(rig.lock.snapshot.releases, 0)
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertEqual(rig.vault.attempts.count, 0)
        gate.open()
        try await first.value
        XCTAssertEqual(rig.credentials.value, Fixtures.beta)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta])
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.app.stops, 1)
        XCTAssertEqual(rig.app.starts, 1)
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testPendingStatusRemainsReadableWithMalformedOrMissingLiveCredentials() async throws {
        let liveValues: [Data?] = [Data("not-json".utf8), Data("go-keyring-base64:%%%".utf8), nil]
        for live in liveValues {
            var journal = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
            journal.pending = PendingTransaction(
                original: RestorePoint(credential: Fixtures.alpha, accountID: Fixtures.alphaID), wasRunning: true
            )
            let rig = TestRig(credential: live, vault: journal)
            let status = try await rig.engine.status()
            XCTAssertTrue(status.pendingRecovery)
            XCTAssertTrue(status.canUndo)
            XCTAssertNil(status.currentAccountID)
            XCTAssertNil(status.currentLabel)
            XCTAssertEqual(status.accounts, journal.accounts.map {
                AccountSummary(id: $0.id, name: $0.name, savedAt: $0.savedAt)
            })
            XCTAssertEqual(rig.vault.value, journal)
            XCTAssertEqual(rig.credentials.value, live)
            XCTAssertTrue(rig.credentials.writes.isEmpty)
            XCTAssertTrue(rig.vault.attempts.isEmpty)
            XCTAssertEqual(rig.app.stops, 0)
            XCTAssertEqual(rig.app.starts, 0)
            XCTAssertEqual(rig.lock.snapshot.acquisitions, 1)
            assertLockReleased(rig)
        }
    }

    func testMalformedLiveCredentialWithoutPendingFailsStatusAndReleasesLock() async throws {
        let rig = TestRig(credential: Data("not-json".utf8))
        await expectFailure { _ = try await rig.engine.status() }
        XCTAssertTrue(rig.credentials.writes.isEmpty)
        XCTAssertTrue(rig.vault.attempts.isEmpty)
        assertLockReleased(rig)
        rig.credentials.simulateExternalChange(Fixtures.alpha)
        let status = try await rig.engine.status()
        XCTAssertEqual(status.currentAccountID, Fixtures.alphaID)
        XCTAssertFalse(status.pendingRecovery)
        assertLockReleased(rig)
    }

    func testStatusAndMutationsRejectReentryDuringStartupAndOtherEnginesRespectLock() async throws {
        let rig = TestRig()
        let gate = AsyncGate()
        rig.app.state.withValue { $0.startGate = gate }
        let operation = Task { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        defer { gate.open() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertEqual(rig.credentials.value, Fixtures.beta)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta])
        XCTAssertEqual(rig.vault.value.pending?.original.credential, Fixtures.alpha)
        let eventCount = rig.trace.events.count

        await expectFailure(containing: "已有操作进行中") { _ = try await rig.engine.status() }
        await expectFailure(containing: "已有操作进行中") { try await rig.engine.saveCurrent(name: "blocked") }
        await expectFailure(containing: "已有操作进行中") { try await rig.engine.switchAccount(id: Fixtures.alphaID) }
        await expectFailure(containing: "已有操作进行中") { _ = try await rig.engine.renameAccount(id: Fixtures.alphaID, to: "blocked") }
        await expectFailure(containing: "已有操作进行中") { _ = try await rig.engine.removeAccount(id: Fixtures.alphaID) }
        await expectFailure(containing: "已有操作进行中") { try await rig.engine.undo() }
        await expectFailure(containing: "已有操作进行中") { try await rig.engine.recover() }
        let otherEngine = rig.anotherEngine()
        let error = await expectFailure { _ = try await otherEngine.status() }
        XCTAssertEqual(error as? InjectedFailure, .lockUnavailable)
        XCTAssertEqual(Array(rig.trace.events.dropFirst(eventCount)), [.lockRejected])
        XCTAssertTrue(rig.lock.snapshot.held)
        XCTAssertEqual(rig.lock.snapshot.acquisitions, 1)
        XCTAssertEqual(rig.lock.snapshot.rejections, 1)
        XCTAssertEqual(rig.lock.snapshot.releases, 0)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta])
        XCTAssertEqual(rig.vault.attempts.count, 1)

        gate.open()
        try await operation.value
        let status = try await otherEngine.status()
        XCTAssertEqual(status.currentAccountID, Fixtures.betaID)
        XCTAssertFalse(status.pendingRecovery)
        XCTAssertTrue(status.canUndo)
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testCancellationAfterTargetWriteAllowsRollbackToCompleteIndependently() async throws {
        let initial = Fixtures.twoAccounts(undo: Fixtures.previousUndo)
        let rig = TestRig(vault: initial)
        let gate = AsyncGate()
        rig.app.state.withValue { state in
            state.startGate = gate
            state.honorsTaskCancellation = true
        }
        let operation = Task { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        defer { gate.open() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertEqual(rig.credentials.value, Fixtures.beta)
        XCTAssertNotNil(rig.vault.value.pending)
        XCTAssertTrue(rig.lock.snapshot.held)
        operation.cancel()
        gate.open()
        await expectFailure(containing: "已恢复切换前的账号") { try await operation.value }
        XCTAssertEqual(rig.credentials.value, Fixtures.alpha)
        XCTAssertEqual(rig.credentials.writes, [Fixtures.beta, Fixtures.alpha])
        XCTAssertEqual(rig.vault.value.accounts.map(\.id), initial.accounts.map(\.id))
        XCTAssertEqual(rig.vault.value.accounts.map(\.credential), initial.accounts.map(\.credential))
        XCTAssertEqual(rig.vault.value.undo, Fixtures.previousUndo)
        XCTAssertNil(rig.vault.value.pending)
        XCTAssertEqual(rig.vault.saved.count, 2)
        XCTAssertEqual(rig.app.stops, 2)
        XCTAssertEqual(rig.app.starts, 2)
        XCTAssertTrue(rig.app.running)
        assertEvents(rig.trace, containInOrder: [
            .credentialWritten(Fixtures.beta), .started, .stopRequested, .stopped, .stoppedChecked,
            .credentialWritten(Fixtures.alpha), .started, .credentialRead, .vaultSaved(rig.vault.value), .lockReleased
        ])
        assertProtectedWrites(rig)
        assertLockReleased(rig)
    }

    func testFailurePathsReleaseLockAndDoNotLeaveBusyEngine() async throws {
        let rig = TestRig()
        rig.app.state.withValue { $0.stopErrors[1] = InjectedFailure.stop }
        await expectFailure { try await rig.engine.switchAccount(id: Fixtures.betaID) }
        assertLockReleased(rig)
        rig.app.state.withValue { $0.stopErrors.removeAll() }
        try await rig.engine.saveCurrent(name: "still usable")
        assertLockReleased(rig)
    }
}
