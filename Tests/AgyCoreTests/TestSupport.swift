import Foundation
import XCTest
@testable import AgyCore

// All credentials are synthetic. These tests never instantiate AgyPlatform.
enum Fixtures {
    static let alphaID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let betaID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    static let alpha = Data(#"{"id_token_email":"alpha@example.test","token":{"access_token":"test-access-a","refresh_token":"test-refresh-a","expiry":"2001-01-01T00:00:00Z"},"unknown":{"keep":[1,true,"original"]}}"#.utf8)
    static let beta = Data(#"{"id_token_email":"beta@example.test","token":{"access_token":"test-access-b","refresh_token":"test-refresh-b"}}"#.utf8)
    static let alphaRenewedJSON = Data(#"{ "unknown": {"keep":[2,false,"renewed"]}, "token": {"refresh_token":"test-refresh-a-new", "access_token":"test-access-a-new", "expiry":"2001-01-01T00:00:00Z", "provider_extra":42}, "id_token_email":"  ALPHA@example.test  " }"#.utf8)
    static let alphaRenewed = wrapped(alphaRenewedJSON)
    static let betaRenewed = Data(#"{"id_token_email":"beta@example.test","token":{"access_token":"test-access-b-new","refresh_token":"test-refresh-b-new"},"provider_extra":"preserve"}"#.utf8)
    static let previousUndo = RestorePoint(credential: betaRenewed, accountID: betaID)

    static func wrapped(_ json: Data) -> Data {
        Data("go-keyring-base64:".utf8) + json.base64EncodedData()
    }

    static func twoAccounts(undo: RestorePoint? = nil) -> Vault {
        var vault = Vault()
        vault.accounts = [
            SavedAccount(id: alphaID, name: "Alpha", savedAt: Date(timeIntervalSince1970: 1), credential: alpha),
            SavedAccount(id: betaID, name: "Beta", savedAt: Date(timeIntervalSince1970: 2), credential: beta)
        ]
        vault.undo = undo
        return vault
    }
}

enum InjectedFailure: String, LocalizedError, Equatable {
    case credentialRead, credentialWrite, vaultSave, stop, assertStopped, start, lockUnavailable
    var errorDescription: String? { "injected-" + rawValue }
}

// Synchronize the fakes too: separate engine actors intentionally share them.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

enum Event: Equatable {
    case lockAcquired, lockRejected, lockReleased
    case credentialRead, credentialWrite(Data?), credentialWritten(Data?)
    case vaultLoaded, vaultSaveAttempt(Vault), vaultSaved(Vault)
    case versionChecked, runningChecked(Bool)
    case stopRequested, stopped, stoppedChecked, startRequested, started
}

final class Trace: @unchecked Sendable {
    private let storage = Locked<[Event]>([])
    var events: [Event] { storage.withValue { $0 } }
    func record(_ event: Event) { storage.withValue { $0.append(event) } }
}

enum CredentialWriteFault {
    case beforeMutation
    case afterMutation
    case replaceWith(Data?)
}

final class MemoryCredentials: CredentialStore, @unchecked Sendable {
    struct State {
        var value: Data?
        var reads = 0
        var attempts: [Data?] = []
        var faults: [Int: CredentialWriteFault] = [:]
        var failingReads: Set<Int> = []
        var beforeWrite: ((Data?) -> Void)?
    }
    let state: Locked<State>
    let trace: Trace
    init(_ value: Data?, trace: Trace) { self.state = Locked(State(value: value)); self.trace = trace }
    var value: Data? { state.withValue { $0.value } }
    var writes: [Data?] { state.withValue { $0.attempts } }
    func simulateExternalChange(_ value: Data?) { state.withValue { $0.value = value } }

    func read() throws -> Data? {
        trace.record(.credentialRead)
        return try state.withValue { state in
            state.reads += 1
            if state.failingReads.contains(state.reads) { throw InjectedFailure.credentialRead }
            return state.value
        }
    }

    func write(_ value: Data?) throws {
        trace.record(.credentialWrite(value))
        let (fault, observe) = state.withValue { state in
            state.attempts.append(value)
            return (state.faults[state.attempts.count], state.beforeWrite)
        }
        observe?(value)
        if case .beforeMutation? = fault { throw InjectedFailure.credentialWrite }
        let stored: Data?
        if case .replaceWith(let replacement)? = fault { stored = replacement } else { stored = value }
        state.withValue { $0.value = stored }
        trace.record(.credentialWritten(stored))
        if case .afterMutation? = fault { throw InjectedFailure.credentialWrite }
    }
}

final class MemoryVault: VaultStore, @unchecked Sendable {
    struct State {
        var value: Vault
        var attempts: [Vault] = []
        var saved: [Vault] = []
        var failingSaves: Set<Int> = []
        var failingSavesAfterMutation: Set<Int> = []
    }
    let state: Locked<State>
    let trace: Trace
    init(_ value: Vault, trace: Trace) { self.state = Locked(State(value: value)); self.trace = trace }
    var value: Vault { state.withValue { $0.value } }
    var attempts: [Vault] { state.withValue { $0.attempts } }
    var saved: [Vault] { state.withValue { $0.saved } }

    func load() throws -> Vault {
        trace.record(.vaultLoaded)
        return value
    }

    func save(_ vault: Vault) throws {
        trace.record(.vaultSaveAttempt(vault))
        let failAfterMutation = try state.withValue { state in
            state.attempts.append(vault)
            if state.failingSaves.contains(state.attempts.count) { throw InjectedFailure.vaultSave }
            state.value = vault
            state.saved.append(vault)
            return state.failingSavesAfterMutation.contains(state.attempts.count)
        }
        trace.record(.vaultSaved(vault))
        if failAfterMutation { throw InjectedFailure.vaultSave }
    }
}

// An explicit rendezvous keeps concurrency assertions independent of scheduler timing.
final class AsyncGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "operation reached suspension")
    private struct State {
        var isOpen = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let state = Locked(State())
    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withValue { state in
                if state.isOpen { return true }
                state.continuation = continuation
                return false
            }
            entered.fulfill()
            if resumeNow { continuation.resume() }
        }
    }
    func open() {
        let continuation = state.withValue { state in
            state.isOpen = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }
}

enum LaunchFault { case beforeStarting, afterStarting }

final class MemoryLifecycle: AppLifecycle, @unchecked Sendable {
    struct State {
        var running: Bool
        var stops = 0
        var starts = 0
        var checks = 0
        var stopErrors: [Int: Error] = [:]
        var startFaults: [Int: LaunchFault] = [:]
        var failingChecks: Set<Int> = []
        var stopGate: AsyncGate?
        var startGate: AsyncGate?
        var honorsTaskCancellation = false
        var afterStop: ((Int) -> Void)?
        var afterStart: ((Int) -> Void)?
    }
    let state: Locked<State>
    let trace: Trace
    init(running: Bool, trace: Trace) { self.state = Locked(State(running: running)); self.trace = trace }
    var running: Bool { state.withValue { $0.running } }
    var stops: Int { state.withValue { $0.stops } }
    var starts: Int { state.withValue { $0.starts } }

    func version() throws -> String { trace.record(.versionChecked); return "test-only" }
    func isRunning() async throws -> Bool {
        let result = running
        trace.record(.runningChecked(result))
        return result
    }
    func stop() async throws {
        trace.record(.stopRequested)
        let (call, error, gate, afterStop) = state.withValue { state in
            state.stops += 1
            return (state.stops, state.stopErrors[state.stops],
                    state.stops == 1 ? state.stopGate : nil, state.afterStop)
        }
        if state.withValue({ $0.honorsTaskCancellation }) { try Task.checkCancellation() }
        if let error { throw error }
        if let gate { await gate.wait() }
        afterStop?(call)
        state.withValue { $0.running = false }
        trace.record(.stopped)
    }
    func assertStopped() async throws {
        trace.record(.stoppedChecked)
        try state.withValue { state in
            state.checks += 1
            if state.running || state.failingChecks.contains(state.checks) {
                throw InjectedFailure.assertStopped
            }
        }
    }
    func start() async throws {
        trace.record(.startRequested)
        let (call, fault, gate, afterStart) = state.withValue { state in
            state.starts += 1
            return (state.starts, state.startFaults[state.starts],
                    state.starts == 1 ? state.startGate : nil, state.afterStart)
        }
        if case .beforeStarting? = fault { throw InjectedFailure.start }
        state.withValue { $0.running = true }
        trace.record(.started)
        afterStart?(call)
        if let gate { await gate.wait() }
        if state.withValue({ $0.honorsTaskCancellation }) { try Task.checkCancellation() }
        if case .afterStarting? = fault { throw InjectedFailure.start }
    }
}

final class MemoryOperationLock: OperationLock, @unchecked Sendable {
    struct State {
        var held = false
        var acquisitions = 0
        var rejections = 0
        var releases = 0
        var invalidReleases = 0
    }
    let state = Locked(State())
    let trace: Trace
    init(trace: Trace) { self.trace = trace }
    var snapshot: State { state.withValue { $0 } }
    func acquire() throws {
        let acquired = state.withValue { state in
            guard !state.held else { state.rejections += 1; return false }
            state.held = true
            state.acquisitions += 1
            return true
        }
        trace.record(acquired ? .lockAcquired : .lockRejected)
        if !acquired { throw InjectedFailure.lockUnavailable }
    }
    func release() {
        state.withValue { state in
            if !state.held { state.invalidReleases += 1 }
            state.held = false
            state.releases += 1
        }
        trace.record(.lockReleased)
    }
}

struct WriteObservation {
    let requested: Data?
    let appRunning: Bool
    let operationLocked: Bool
    let durableVault: Vault
}

final class TestRig {
    let trace = Trace()
    let credentials: MemoryCredentials
    let vault: MemoryVault
    let app: MemoryLifecycle
    let lock: MemoryOperationLock
    let engine: SwitcherEngine
    let observations = Locked<[WriteObservation]>([])

    init(credential: Data? = Fixtures.alpha, vault: Vault = Fixtures.twoAccounts(), running: Bool = true) {
        credentials = MemoryCredentials(credential, trace: trace)
        self.vault = MemoryVault(vault, trace: trace)
        app = MemoryLifecycle(running: running, trace: trace)
        lock = MemoryOperationLock(trace: trace)
        engine = SwitcherEngine(credentials: credentials, storage: self.vault, app: app, lock: lock)
        let app = self.app, storage = self.vault, lock = self.lock, observations = self.observations
        credentials.state.withValue { state in
            state.beforeWrite = { requested in
                observations.withValue {
                    $0.append(WriteObservation(requested: requested, appRunning: app.running,
                                               operationLocked: lock.snapshot.held, durableVault: storage.value))
                }
            }
        }
    }

    func anotherEngine() -> SwitcherEngine {
        SwitcherEngine(credentials: credentials, storage: vault, app: app, lock: lock)
    }
}

extension XCTestCase {
    @discardableResult
    func expectFailure(containing text: String? = nil, file: StaticString = #filePath, line: UInt = #line,
                       _ operation: () async throws -> Void) async -> Error? {
        do {
            try await operation()
            XCTFail("Expected an operation failure", file: file, line: line)
            return nil
        } catch {
            if let text { XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, file: file, line: line) }
            return error
        }
    }

    func assertEvents(_ trace: Trace, containInOrder expected: [Event], file: StaticString = #filePath, line: UInt = #line) {
        let events = trace.events
        var remaining = events.startIndex..<events.endIndex
        for event in expected {
            guard let index = events[remaining].firstIndex(of: event) else {
                XCTFail("Missing/out-of-order event \(event); trace: \(events)", file: file, line: line)
                return
            }
            remaining = (index + 1)..<events.endIndex
        }
    }

    func assertProtectedWrites(_ rig: TestRig, file: StaticString = #filePath, line: UInt = #line) {
        let writes = rig.observations.withValue { $0 }
        XCTAssertEqual(writes.map(\.requested), rig.credentials.writes, file: file, line: line)
        for write in writes {
            XCTAssertFalse(write.appRunning, "Credential write before completed exit", file: file, line: line)
            XCTAssertTrue(write.operationLocked, "Credential write without the operation lock", file: file, line: line)
            XCTAssertNotNil(write.durableVault.pending, "Credential write without durable journal", file: file, line: line)
        }
    }

    func assertLockReleased(_ rig: TestRig, file: StaticString = #filePath, line: UInt = #line) {
        let lock = rig.lock.snapshot
        XCTAssertFalse(lock.held, file: file, line: line)
        XCTAssertEqual(lock.acquisitions, lock.releases, file: file, line: line)
        XCTAssertEqual(lock.invalidReleases, 0, file: file, line: line)
    }
}
