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
        let stored = try CredentialSnapshot.normalizedAccountCredential(raw)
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
            vault.accounts[index].credential = stored
            vault.accounts[index].name = label
            vault.accounts[index].savedAt = Date()
        } else {
            guard vault.accounts.count < 50 else { throw SwitcherError.message("已达到账号保存上限。") }
            vault.accounts.append(SavedAccount(name: label, credential: stored))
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

    @discardableResult
    public func renameAccount(id: UUID, to newName: String) async throws -> RenameAccountResult {
        try begin()
        defer { end() }
        var vault = try readyVault()
        let trimmed = try validateRequiredName(newName)
        guard let index = vault.accounts.firstIndex(where: { $0.id == id }) else {
            throw SwitcherError.message("找不到所选账号，请运行 agy-switcher list 查看账号。")
        }
        guard !vault.accounts.contains(where: { $0.id != id && $0.name == trimmed }) else {
            throw SwitcherError.message("这个名称已用于另一个账号，请换一个名称。")
        }
        let oldName = vault.accounts[index].name
        if oldName == trimmed {
            return RenameAccountResult(accountID: id, oldName: oldName, newName: trimmed)
        }
        vault.accounts[index].name = trimmed
        try storage.save(vault)
        return RenameAccountResult(accountID: id, oldName: oldName, newName: trimmed)
    }

    @discardableResult
    public func removeAccount(id: UUID) async throws -> RemoveAccountResult {
        try begin()
        defer { end() }
        var vault = try readyVault()
        guard let index = vault.accounts.firstIndex(where: { $0.id == id }) else {
            throw SwitcherError.message("找不到所选账号，请运行 agy-switcher list 查看账号。")
        }
        let removed = vault.accounts.remove(at: index)
        let removedIdentity = try Credential(removed.credential).identity
        var clearedUndo = false
        if let undo = vault.undo {
            let undoIdentity = try Credential.inspect(undo.credential)?.identity
            if undo.accountID == id || undoIdentity == removedIdentity {
                vault.undo = nil
                clearedUndo = true
            }
        }
        try storage.save(vault)
        return RemoveAccountResult(accountID: removed.id, removedName: removed.name, clearedUndo: clearedUndo)
    }

    public func exportAccounts(ids: [UUID]? = nil, passphrase: String) async throws -> ExportAccountsResult {
        try ExportBundle.validateExportPassphrase(passphrase)
        let selected: [SavedAccount] = try {
            try begin()
            defer { end() }
            let vault = try readyVault()
            if let ids {
                guard !ids.isEmpty else {
                    throw SwitcherError.message("请指定要导出的账号。")
                }
                var seen = Set<UUID>()
                var result: [SavedAccount] = []
                for id in ids where seen.insert(id).inserted {
                    guard let account = vault.accounts.first(where: { $0.id == id }) else {
                        throw SwitcherError.message("找不到所选账号，请运行 agy-switcher list 查看账号。")
                    }
                    result.append(account)
                }
                return result
            }
            guard !vault.accounts.isEmpty else {
                throw SwitcherError.message("账号库中尚未保存任何账号，无法导出。")
            }
            return vault.accounts
        }()

        let payload = ExportPayload(
            exportedAt: Date(),
            accounts: selected.map {
                ExportedAccount(name: $0.name, savedAt: $0.savedAt, credential: $0.credential)
            }
        )
        let bundleData = try ExportBundle.seal(payload, passphrase: passphrase)
        return ExportAccountsResult(accountNames: selected.map(\.name), bundleData: bundleData)
    }

    @discardableResult
    public func importAccounts(
        from bundleData: Data,
        passphrase: String,
        conflictPolicy: ImportConflictPolicy = .skip
    ) async throws -> ImportAccountsResult {
        let payload = try ExportBundle.open(bundleData, passphrase: passphrase)

        try begin()
        defer { end() }
        var vault = try readyVault()
        var changes: [ImportedAccountChange] = []
        var mutated = false

        for item in payload.accounts {
            let importedCredential = try Credential(item.credential)
            if let existingID = matching(importedCredential, in: vault),
               let index = vault.accounts.firstIndex(where: { $0.id == existingID }) {
                let localName = vault.accounts[index].name
                switch conflictPolicy {
                case .skip:
                    changes.append(ImportedAccountChange(
                        originalName: item.name,
                        savedName: localName,
                        action: .skipped
                    ))
                case .replace:
                    vault.accounts[index].credential = item.credential
                    vault.accounts[index].savedAt = item.savedAt
                    mutated = true
                    changes.append(ImportedAccountChange(
                        originalName: item.name,
                        savedName: localName,
                        action: .replaced
                    ))
                }
            } else {
                guard vault.accounts.count < 50 else {
                    throw SwitcherError.message("导入后将超过账号保存上限（50 个），已取消导入并保留本机数据。")
                }
                let finalName = importedAccountName(preferred: item.name, credential: importedCredential, in: vault)
                vault.accounts.append(SavedAccount(
                    id: UUID(),
                    name: finalName,
                    savedAt: item.savedAt,
                    credential: item.credential
                ))
                mutated = true
                changes.append(ImportedAccountChange(
                    originalName: item.name,
                    savedName: finalName,
                    action: .added
                ))
            }
        }

        if mutated {
            try storage.save(vault)
        }
        return ImportAccountsResult(changes: changes)
    }

    /// Saves or refreshes the current account, clears ONLY local credentials (no server-side revoke),
    /// and starts Antigravity at the sign-in screen so a new account can be signed in safely.
    public func prepareAddAccount() async throws -> AddPreparationResult {
        try await prepareAddAccountInternal(requestedName: "").result
    }

    /// Prepares a clean local sign-in without triggering server-side sign-out, waits for the user to
    /// sign in inside Antigravity, and automatically saves the newly signed-in account.
    public func addAccount(
        name: String = "",
        timeout: Duration = .seconds(300),
        pollInterval: Duration = .milliseconds(500),
        onWaiting: (@Sendable (AddPreparationResult) -> Void)? = nil
    ) async throws -> AddAccountResult {
        let trimmed = try validateRequestedName(name)
        let prepared = try await prepareAddAccountInternal(requestedName: trimmed)
        onWaiting?(prepared.result)

        try await waitForStableLogin(requestedName: trimmed, timeout: timeout, pollInterval: pollInterval)
        return try saveAddedAccount(requestedName: trimmed, preparation: prepared.result, expectedUndo: prepared.expectedUndo)
    }

    private func prepareAddAccountInternal(requestedName: String) async throws -> (result: AddPreparationResult, expectedUndo: RestorePoint?) {
        try begin()
        defer { end() }
        _ = try app.version()
        let vault = try readyVault()
        if !requestedName.isEmpty, vault.accounts.contains(where: { $0.name == requestedName }) {
            throw SwitcherError.message("这个名称已用于已有账号，请换一个名称。")
        }

        if try credentials.read() == nil {
            if try await !app.isRunning() {
                try await app.start()
            }
            _ = try verifiedLiveCredential(expected: nil)
            let result = AddPreparationResult(alreadySignedOut: true, autoSavedAccountName: nil, preservedAccountName: nil)
            return (result, vault.undo)
        }

        let wasRunning = try await app.isRunning()
        try await app.stop()
        var journal: Vault?
        do {
            try await app.assertStopped()
            let original = try credentials.read()
            let originalIdentity = try Credential.inspect(original)
            if original == nil {
                try await app.start()
                _ = try verifiedLiveCredential(expected: nil)
                let result = AddPreparationResult(alreadySignedOut: true, autoSavedAccountName: nil, preservedAccountName: nil)
                return (result, vault.undo)
            }

            var next = vault
            var autoSavedName: String?
            var preservedName: String?
            var pointAccountID: UUID?

            if let original, let originalIdentity {
                let stored = try CredentialSnapshot.normalizedAccountCredential(original)
                if let existingID = matching(originalIdentity, in: next),
                   let index = next.accounts.firstIndex(where: { $0.id == existingID }) {
                    next.accounts[index].credential = stored
                    next.accounts[index].savedAt = Date()
                    preservedName = next.accounts[index].name
                    pointAccountID = existingID
                } else {
                    guard next.accounts.count < 50 else { throw SwitcherError.message("已达到账号保存上限。") }
                    let label = automaticName(for: originalIdentity, in: next,
                                              excluding: requestedName.isEmpty ? nil : requestedName)
                    let saved = SavedAccount(name: label, credential: stored)
                    next.accounts.append(saved)
                    autoSavedName = label
                    pointAccountID = saved.id
                }
            }

            let point = RestorePoint(credential: original, accountID: pointAccountID)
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
            try writeAndVerify(nil)
            try await app.start()
            _ = try verifiedLiveCredential(expected: nil)
            if originalIdentity != nil {
                next.undo = point
            }
            next.pending = nil
            try storage.save(next)
            let result = AddPreparationResult(
                alreadySignedOut: originalIdentity == nil,
                autoSavedAccountName: autoSavedName,
                preservedAccountName: preservedName
            )
            return (result, next.undo)
        } catch {
            try await handleTransactionFailure(error, journal: journal, wasRunning: wasRunning,
                                               operation: "准备添加账号", beforeLabel: "操作前")
        }
    }

    private func waitForStableLogin(requestedName: String, timeout: Duration, pollInterval: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let saveHint = requestedName.isEmpty ? "" : " \"\(requestedName)\""
        var candidateRaw: Data?

        while true {
            try Task.checkCancellation()
            let current = try readLoginCandidate(saveHint: saveHint)
            if let current {
                if candidateRaw == current || pollInterval <= .zero || clock.now >= deadline {
                    return
                }
                candidateRaw = current
            } else {
                candidateRaw = nil
                if try await !app.isRunning() {
                    if try readLoginCandidate(saveHint: saveHint) != nil {
                        return
                    }
                    throw SwitcherError.message("检测到 Antigravity 已退出且尚未完成登录，已停止等待。原账号已保留，可运行 agy-switcher back 切回原账号。")
                }
            }

            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw SwitcherError.message("等待新账号登录超时。如果稍后完成登录，请运行 agy-switcher save\(saveHint)；如需取消，可运行 agy-switcher back 切回原账号。")
            }
            let delay = pollInterval < remaining ? pollInterval : remaining
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
        }
    }

    private func readLoginCandidate(saveHint: String) throws -> Data? {
        let raw: Data?
        do {
            raw = try credentials.read()
        } catch let error as SwitcherError where error == .message("Antigravity 登录凭据正在更新，请稍后重试。") {
            return nil
        } catch {
            throw SwitcherError.message("等待登录时无法读取凭据：\(error.localizedDescription)\n完成登录后可手动运行 agy-switcher save\(saveHint)。")
        }
        guard let raw else { return nil }
        do {
            guard try Credential.inspect(raw) != nil else { return nil }
            return raw
        } catch is SwitcherError {
            // One store may have updated slightly before the other; wait for both to settle.
            return nil
        }
    }

    private func saveAddedAccount(requestedName: String, preparation: AddPreparationResult,
                                  expectedUndo: RestorePoint?) throws -> AddAccountResult {
        try begin()
        defer { end() }
        _ = try app.version()
        var vault = try readyVault()
        guard vault.undo == expectedUndo else {
            throw SwitcherError.message("等待期间检测到其他切换操作，已停止自动保存。请运行 agy-switcher list 检查当前状态。")
        }
        guard let raw = try credentials.read() else {
            throw SwitcherError.message("未检测到已登录的新账号凭据。请确认已在 Antigravity 完成登录后运行 agy-switcher save。")
        }
        let current = try Credential(raw)
        let stored = try CredentialSnapshot.normalizedAccountCredential(raw)
        if let existingID = matching(current, in: vault),
           let index = vault.accounts.firstIndex(where: { $0.id == existingID }) {
            let existingName = vault.accounts[index].name
            vault.accounts[index].credential = stored
            vault.accounts[index].savedAt = Date()
            try storage.save(vault)
            let ignored = (!requestedName.isEmpty && requestedName != existingName) ? requestedName : nil
            return AddAccountResult(
                preparation: preparation,
                savedAccountName: existingName,
                refreshedExistingAccount: true,
                ignoredRequestedName: ignored
            )
        }

        guard vault.accounts.count < 50 else { throw SwitcherError.message("已达到账号保存上限。") }
        let label: String
        if !requestedName.isEmpty {
            guard !vault.accounts.contains(where: { $0.name == requestedName }) else {
                throw SwitcherError.message("名称「\(requestedName)」已被其他账号使用，请运行 agy-switcher save <新名称> 保存当前账号。")
            }
            label = requestedName
        } else {
            label = automaticName(for: current, in: vault)
        }
        vault.accounts.append(SavedAccount(name: label, credential: stored))
        try storage.save(vault)
        return AddAccountResult(
            preparation: preparation,
            savedAccountName: label,
            refreshedExistingAccount: false,
            ignoredRequestedName: nil
        )
    }

    private func validateRequestedName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 80,
              !raw.contains(where: { $0.isNewline }),
              !trimmed.contains(where: { $0.isNewline }),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SwitcherError.message("账号名称请控制在 80 个字符以内，且不要包含换行、制表符等控制字符。")
        }
        return trimmed
    }

    private func validateRequiredName(_ raw: String) throws -> String {
        let trimmed = try validateRequestedName(raw)
        guard !trimmed.isEmpty else {
            throw SwitcherError.message("账号名称不能为空，请输入 1 至 80 个字符。")
        }
        return trimmed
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
            try await handleTransactionFailure(error, journal: journal, wasRunning: wasRunning,
                                               operation: "切换", beforeLabel: "切换前")
        }
    }

    private func handleTransactionFailure(_ error: Error, journal: Vault?, wasRunning: Bool,
                                          operation: String, beforeLabel: String) async throws -> Never {
        let reason = error.localizedDescription
        if let journal, let pending = journal.pending {
            // An independent task can finish rollback even when the caller was cancelled.
            let recovery = Task { try await rollback(pending, vault: journal) }
            do { try await recovery.value }
            catch {
                throw SwitcherError.message("\(operation)未完成，自动恢复也未完成。恢复点已保留，请运行 agy-switcher recover。\n原因：\(reason)\n恢复：\(error.localizedDescription)")
            }
            throw SwitcherError.message("\(operation)未完成，已恢复\(beforeLabel)的账号。\n原因：\(reason)")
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
        vault.accounts[index].credential = (try? CredentialSnapshot.normalizedAccountCredential(raw)) ?? raw
        vault.accounts[index].savedAt = Date()
    }

    private func isValidAutomaticName(_ candidate: String, in vault: Vault, excluding reservedName: String? = nil) -> Bool {
        !candidate.isEmpty && candidate.count <= 80 &&
        !candidate.contains(where: { $0.isNewline }) &&
        candidate.rangeOfCharacter(from: .controlCharacters) == nil &&
        candidate != reservedName &&
        !vault.accounts.contains(where: { $0.name == candidate })
    }

    private func importedAccountName(preferred: String, credential: Credential, in vault: Vault) -> String {
        if isValidAutomaticName(preferred, in: vault) {
            return preferred
        }
        for suffix in 2...100 {
            let tag = " (\(suffix))"
            let maxBase = max(1, 80 - tag.count)
            let base = String(preferred.prefix(maxBase)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty {
                let candidate = base + tag
                if isValidAutomaticName(candidate, in: vault) {
                    return candidate
                }
            }
        }
        return automaticName(for: credential, in: vault)
    }

    private func automaticName(for credential: Credential, in vault: Vault, excluding reservedName: String? = nil) -> String {
        if let email = credential.email {
            if isValidAutomaticName(email, in: vault, excluding: reservedName) { return email }
            for suffix in 2...100 {
                let candidate = "\(email) (\(suffix))"
                if isValidAutomaticName(candidate, in: vault, excluding: reservedName) { return candidate }
            }
        }
        var index = vault.accounts.count + 1
        while true {
            let candidate = "账号 \(index)"
            if isValidAutomaticName(candidate, in: vault, excluding: reservedName) { return candidate }
            index += 1
        }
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
