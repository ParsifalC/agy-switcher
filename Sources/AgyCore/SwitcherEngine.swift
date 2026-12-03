import Foundation

public actor SwitcherEngine {
    private let credentials: CredentialStore
    private let storage: VaultStore
    private let app: AppLifecycle
    private let lock: OperationLock
    private var busy = false

    public init(credentials: CredentialStore, storage: VaultStore, app: AppLifecycle, lock: OperationLock) {
        self.credentials = credentials
        self.storage = storage
        self.app = app
        self.lock = lock
    }

    public func status() async throws -> SwitcherStatus {
        try begin()
        defer { end() }
        let vault = try storage.load().validated()
        let current: Credential?
        do {
            current = try Credential.inspect(credentials.read())
        } catch {
            // Interrupted writes can leave unreadable live state. Keep recovery discoverable.
            guard vault.pending != nil else { throw error }
            current = nil
        }
        let id = matching(current, in: vault)
        let label = vault.accounts.first { $0.id == id }?.name ?? current.map { $0.email ?? "已登录账号" }
        return SwitcherStatus(accounts: vault.accounts.map {
            AccountSummary(id: $0.id, name: $0.name, savedAt: $0.savedAt)
        }, currentAccountID: id, currentLabel: label, canUndo: vault.undo != nil,
           pendingRecovery: vault.pending != nil, appVersion: try app.version())
    }

    public func saveCurrent(name: String) async throws {
        try begin()
        defer { end() }
        _ = try app.version()
        var vault = try readyVault()
        guard let raw = try credentials.read() else {
            throw SwitcherError.message("当前尚未登录。请先在 Antigravity 中登录一次。")
        }
        let current = try Credential(raw)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = matching(current, in: vault)
        let existingName = vault.accounts.first(where: { $0.id == id })?.name
        let label = trimmed.isEmpty ? (existingName ?? current.email ?? "账号 \(vault.accounts.count + 1)") : trimmed
        guard label.count <= 80, !label.contains(where: { $0.isNewline }),
              label.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SwitcherError.message("账号名称请控制在 80 个字符以内，且不要包含换行、制表符等控制字符。")
        }
        guard !vault.accounts.contains(where: { $0.id != id && $0.name == label }) else {
            throw SwitcherError.message("这个名称已用于另一个账号，请换一个名称。")
        }
        if let index = vault.accounts.firstIndex(where: { $0.id == id }) {
            vault.accounts[index].credential = raw
            vault.accounts[index].name = label
            vault.accounts[index].savedAt = Date()
        } else {
            guard vault.accounts.count < 50 else { throw SwitcherError.message("已达到账号保存上限。") }
            vault.accounts.append(SavedAccount(name: label, credential: raw))
        }
        try storage.save(vault)
    }

    public func switchAccount(id: UUID) async throws {
        try begin()
        defer { end() }
        _ = try app.version()
        let vault = try readyVault()
        guard let target = vault.accounts.first(where: { $0.id == id }) else {
            throw SwitcherError.message("找不到所选账号，请运行 agy-switcher list 查看账号。")
        }
        let targetIdentity = try Credential(target.credential)
        if let current = try credentials.read(), try Credential.inspect(current)?.identity == targetIdentity.identity {
            // Never overwrite a newer live token with an older snapshot of the same account.
            var refreshed = vault
            refresh(current, in: &refreshed)
            try storage.save(refreshed)
            return
        }
        try await restore(RestorePoint(credential: target.credential, accountID: id), vault: vault)
    }

    public func undo() async throws {
        try begin()
        defer { end() }
        let vault = try readyVault()
        guard let target = vault.undo else { throw SwitcherError.message("还没有可回退的切换。") }
        try await restore(target, vault: vault)
    }

    public func recover() async throws {
        try begin()
        defer { end() }
        let vault = try storage.load().validated()
        guard let pending = vault.pending else { return }
        _ = try app.version()
        try await rollback(pending, vault: vault)
    }

    private func restore(_ target: RestorePoint, vault: Vault) async throws {
        _ = try app.version()
        _ = try Credential.inspect(target.credential)
        let wasRunning = try await app.isRunning()
        // stop() must wait for BOTH Electron and its bundled language server.
        // Refusing/cancelling quit never reaches any credential write.
        try await app.stop()
        var journal: Vault?
        do {
            try await app.assertStopped()
            let original = try credentials.read()
            let originalIdentity = try Credential.inspect(original)
            var next = vault
            if let original { refresh(original, in: &next) }
            let point = RestorePoint(credential: original, accountID: matching(originalIdentity, in: next))
            next.pending = PendingTransaction(original: point, wasRunning: wasRunning)
            do {
                try storage.save(next) // Durable before any auth mutation.
            } catch {
                // A store can commit and then report an error. Recover that durable journal too.
                if (try? storage.load()) == next { journal = next }
                throw error
            }
            journal = next
            try await app.assertStopped()
            try writeAndVerify(target.credential)
            try await app.start()
            let live = try verifiedLiveCredential(expected: target.credential)
            if let live { refresh(live, in: &next) }
            next.undo = point
            next.pending = nil
            try storage.save(next) // Commit; an unsuccessful commit is also rolled back.
        } catch {
            let reason = error.localizedDescription
            if let journal, let pending = journal.pending {
                // An independent task can finish rollback even when the caller was cancelled.
                let recovery = Task { try await rollback(pending, vault: journal) }
                do { try await recovery.value }
                catch {
                    throw SwitcherError.message("切换未完成，自动恢复也未完成。恢复点已保留，请运行 agy-switcher recover。\n原因：\(reason)\n恢复：\(error.localizedDescription)")
                }
                throw SwitcherError.message("切换未完成，已恢复切换前的账号。\n原因：\(reason)")
            }
            if wasRunning {
                let restart = Task { try await app.start() }
                do { try await restart.value }
                catch {
                    throw SwitcherError.message("账号未被修改，但 Antigravity 未能重新启动。请手动打开 App。\n原因：\(reason)")
                }
            }
            throw SwitcherError.message("账号未被修改。\n原因：\(reason)")
        }
    }

    private func rollback(_ pending: PendingTransaction, vault: Vault) async throws {
        try await app.stop()
        // A failed commit may already have cleared pending. Restore the journal before auth writes.
        if (try? storage.load().pending) != pending {
            var journal = vault
            journal.pending = pending
            try storage.save(journal)
        }
        try await app.assertStopped()
        try writeAndVerify(pending.original.credential)
        if pending.wasRunning { try await app.start() }
        let current = try verifiedLiveCredential(expected: pending.original.credential)
        var recovered = vault
        // Do not discard the previous successful undo point on a failed switch.
        recovered.pending = nil
        if let current { refresh(current, in: &recovered) }
        try storage.save(recovered)
    }

    private func verifiedLiveCredential(expected: Data?) throws -> Data? {
        let live = try credentials.read()
        let actualIdentity = try Credential.inspect(live)?.identity
        let expectedIdentity = try Credential.inspect(expected)?.identity
        guard actualIdentity == expectedIdentity else {
            throw SwitcherError.message("启动后的登录状态与恢复目标不一致。")
        }
        return live
    }

    private func writeAndVerify(_ value: Data?) throws {
        try credentials.write(value)
        guard try credentials.read() == value else {
            throw SwitcherError.message("登录凭据写入校验失败。")
        }
    }

    private func readyVault() throws -> Vault {
        let vault = try storage.load().validated()
        guard vault.pending == nil else {
            throw SwitcherError.message("上次切换中断，请先运行 agy-switcher recover，再进行其他操作。")
        }
        return vault
    }

    private func matching(_ credential: Credential?, in vault: Vault) -> UUID? {
        guard let credential else { return nil }
        return vault.accounts.first { (try? Credential($0.credential).identity) == credential.identity }?.id
    }

    private func refresh(_ raw: Data, in vault: inout Vault) {
        guard let identity = try? Credential(raw),
              let index = vault.accounts.firstIndex(where: { (try? Credential($0.credential).identity) == identity.identity }) else { return }
        vault.accounts[index].credential = raw
        vault.accounts[index].savedAt = Date()
    }

    private func begin() throws {
        guard !busy else { throw SwitcherError.message("已有操作进行中，请稍候。") }
        try lock.acquire()
        busy = true
    }

    private func end() {
        busy = false
        lock.release()
    }
}
