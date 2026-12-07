import Foundation

public struct AccountSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let savedAt: Date
    public init(id: UUID, name: String, savedAt: Date) {
        self.id = id; self.name = name; self.savedAt = savedAt
    }
}

public struct SwitcherStatus: Sendable {
    public let accounts: [AccountSummary]
    public let currentAccountID: UUID?
    public let currentLabel: String?
    public let canUndo: Bool
    public let pendingRecovery: Bool
    public let appVersion: String
    public init(accounts: [AccountSummary], currentAccountID: UUID?, currentLabel: String?,
                canUndo: Bool, pendingRecovery: Bool, appVersion: String) {
        self.accounts = accounts; self.currentAccountID = currentAccountID
        self.currentLabel = currentLabel; self.canUndo = canUndo
        self.pendingRecovery = pendingRecovery; self.appVersion = appVersion
    }
}

public struct AddPreparationResult: Equatable, Sendable {
    public let alreadySignedOut: Bool
    public let autoSavedAccountName: String?
    public let preservedAccountName: String?
    public init(alreadySignedOut: Bool, autoSavedAccountName: String?, preservedAccountName: String?) {
        self.alreadySignedOut = alreadySignedOut
        self.autoSavedAccountName = autoSavedAccountName
        self.preservedAccountName = preservedAccountName
    }
}

public struct AddAccountResult: Equatable, Sendable {
    public let preparation: AddPreparationResult
    public let savedAccountName: String
    public let refreshedExistingAccount: Bool
    public let ignoredRequestedName: String?
    public init(preparation: AddPreparationResult, savedAccountName: String,
                refreshedExistingAccount: Bool, ignoredRequestedName: String? = nil) {
        self.preparation = preparation
        self.savedAccountName = savedAccountName
        self.refreshedExistingAccount = refreshedExistingAccount
        self.ignoredRequestedName = ignoredRequestedName
    }
}

public struct RenameAccountResult: Equatable, Sendable {
    public let accountID: UUID
    public let oldName: String
    public let newName: String
    public init(accountID: UUID, oldName: String, newName: String) {
        self.accountID = accountID
        self.oldName = oldName
        self.newName = newName
    }
}

public struct RemoveAccountResult: Equatable, Sendable {
    public let accountID: UUID
    public let removedName: String
    public let clearedUndo: Bool
    public init(accountID: UUID, removedName: String, clearedUndo: Bool) {
        self.accountID = accountID
        self.removedName = removedName
        self.clearedUndo = clearedUndo
    }
}

public struct ExportedAccount: Codable, Equatable, Sendable {
    public var name: String
    public var savedAt: Date
    public var credential: Data
    public init(name: String, savedAt: Date, credential: Data) {
        self.name = name
        self.savedAt = savedAt
        self.credential = credential
    }
}

public struct ExportPayload: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var exportedAt: Date
    public var accounts: [ExportedAccount]
    public init(version: Int = 1, exportedAt: Date = Date(), accounts: [ExportedAccount]) {
        self.version = version
        self.exportedAt = exportedAt
        self.accounts = accounts
    }
}

public enum ImportConflictPolicy: Equatable, Sendable {
    case skip
    case replace
}

public struct ExportAccountsResult: Equatable, Sendable {
    public let accountNames: [String]
    public let bundleData: Data
    public init(accountNames: [String], bundleData: Data) {
        self.accountNames = accountNames
        self.bundleData = bundleData
    }
}

public struct ImportedAccountChange: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case added
        case replaced
        case skipped
    }

    public let originalName: String
    public let savedName: String
    public let action: Action

    public init(originalName: String, savedName: String, action: Action) {
        self.originalName = originalName
        self.savedName = savedName
        self.action = action
    }
}

public struct ImportAccountsResult: Equatable, Sendable {
    public let changes: [ImportedAccountChange]

    public var addedCount: Int { changes.filter { $0.action == .added }.count }
    public var replacedCount: Int { changes.filter { $0.action == .replaced }.count }
    public var skippedCount: Int { changes.filter { $0.action == .skipped }.count }

    public init(changes: [ImportedAccountChange]) {
        self.changes = changes
    }
}

/// All sensitive state is encoded into one atomic, protected local vault.
public struct SavedAccount: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var savedAt: Date
    public var credential: Data
    public init(id: UUID = UUID(), name: String, savedAt: Date = Date(), credential: Data) {
        self.id = id; self.name = name; self.savedAt = savedAt; self.credential = credential
    }
}

public struct RestorePoint: Codable, Equatable {
    public var credential: Data?
    public var accountID: UUID?
    public init(credential: Data?, accountID: UUID?) {
        self.credential = credential; self.accountID = accountID
    }
}

public struct PendingTransaction: Codable, Equatable {
    public var original: RestorePoint
    public var wasRunning: Bool
    public init(original: RestorePoint, wasRunning: Bool) {
        self.original = original; self.wasRunning = wasRunning
    }
}

public struct Vault: Codable, Equatable {
    public var version = 1
    public var accounts: [SavedAccount] = []
    public var undo: RestorePoint?
    public var pending: PendingTransaction?
    public init() {}
}

public enum SwitcherError: LocalizedError, Equatable {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

public protocol CredentialStore {
    func read() throws -> Data?
    /// nil means the original state was signed out; delete only this exact item.
    func write(_ value: Data?) throws
}

public protocol VaultStore {
    func load() throws -> Vault
    func save(_ vault: Vault) throws
}

public protocol AppLifecycle {
    func version() throws -> String
    func isRunning() async throws -> Bool
    func stop() async throws
    func start() async throws
    func assertStopped() async throws
}

public protocol OperationLock {
    func acquire() throws
    func release()
}
