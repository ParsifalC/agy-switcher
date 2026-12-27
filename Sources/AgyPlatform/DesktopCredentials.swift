import Foundation
#if os(macOS)
import Darwin
#endif
import AgyCore

/// The engine journals this entire value before any backing store is changed.
public final class DesktopCredentials: CredentialStore {
    private let keychain: CredentialStore
    private let fallback: CredentialStore
    private let unifiedKeychain: CredentialStore?
    private let unifiedFallback: CredentialStore?
    private let unifiedSession: CredentialStore?

    public init(
        keychain: CredentialStore,
        fallback: CredentialStore,
        unifiedKeychain: CredentialStore? = nil,
        unifiedFallback: CredentialStore? = nil,
        unifiedSession: CredentialStore? = nil
    ) {
        self.keychain = keychain
        self.fallback = fallback
        self.unifiedKeychain = unifiedKeychain
        self.unifiedFallback = unifiedFallback
        self.unifiedSession = unifiedSession
    }

    public func read() throws -> Data? {
        let primary = try keychain.read()
        let file = try fallback.read()
        let unifiedPrimary = try unifiedKeychain?.read()
        let unifiedFile = try unifiedFallback?.read()
        let unifiedMarker = try unifiedSession?.read()
        guard try keychain.read() == primary,
              try fallback.read() == file,
              try unifiedKeychain?.read() == unifiedPrimary,
              try unifiedFallback?.read() == unifiedFile,
              try unifiedSession?.read() == unifiedMarker else {
            throw SwitcherError.message("Antigravity 登录凭据正在更新，请稍后重试。")
        }
        return try CredentialSnapshot(
            keychain: primary,
            fallback: file,
            unifiedKeychain: unifiedPrimary,
            unifiedFallback: unifiedFile,
            unifiedSession: unifiedMarker
        ).encoded()
    }

    public func write(_ value: Data?) throws {
        let snapshot = try value.map(CredentialSnapshot.init)
        if let snapshot,
           (snapshot.unifiedKeychain != nil && unifiedKeychain == nil)
            || (snapshot.unifiedFallback != nil && unifiedFallback == nil)
            || (snapshot.unifiedSession != nil && unifiedSession == nil) {
            throw SwitcherError.message("当前凭据存储未配置 Unified Session 位置，已停止写入并保留原数据。")
        }
        // A failure after the first write propagates to the engine and its durable journal.
        if snapshot?.isUnifiedSession == true {
            try unifiedKeychain?.write(snapshot?.unifiedKeychain)
            try unifiedFallback?.write(snapshot?.unifiedFallback)
            try unifiedSession?.write(snapshot?.unifiedSession)
            try keychain.write(snapshot?.keychain)
            try fallback.write(snapshot?.fallback)
        } else {
            try unifiedSession?.write(nil)
            try keychain.write(snapshot?.keychain)
            try fallback.write(snapshot?.fallback)
            try unifiedKeychain?.write(snapshot?.unifiedKeychain)
            try unifiedFallback?.write(snapshot?.unifiedFallback)
        }
    }
}

#if os(macOS)
/// Desktop reads raw JSON here when Keychain is unavailable or holds only metadata.
public final class FallbackCredentialFile: CredentialStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func read() throws -> Data? {
        guard let directory = try openDirectory(create: false) else { return nil }
        defer { close(directory) }
        let descriptor = openat(directory, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isOwnedFile(info),
              info.st_size >= 0, info.st_size <= CredentialSnapshot.maximumItemSize else { throw failure }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw failure
            }
            if count == 0 { return result }
            guard result.count + count <= CredentialSnapshot.maximumItemSize else { throw failure }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    public func write(_ value: Data?) throws {
        guard (value?.count ?? 0) <= CredentialSnapshot.maximumItemSize else { throw failure }
        guard let directory = try openDirectory(create: value != nil) else { return }
        defer { close(directory) }
        try checkDestination(directory)
        guard let value else {
            if unlinkat(directory, url.lastPathComponent, 0) != 0 {
                if errno == ENOENT { return }
                throw failure
            }
            guard fsync(directory) == 0 else { throw failure }
            return
        }
        let temporary = ".agy-switcher-" + UUID().uuidString + ".tmp"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw failure }
        defer {
            close(descriptor)
            unlinkat(directory, temporary, 0)
        }
        try value.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw failure }
                offset += count
            }
        }
        guard fchmod(descriptor, 0o600) == 0, fsync(descriptor) == 0 else { throw failure }
        try checkDestination(directory)
        guard renameat(directory, temporary, directory, url.lastPathComponent) == 0,
              fsync(directory) == 0 else { throw failure }
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        let parent = url.deletingLastPathComponent()
        var descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT {
            guard create else { return nil }
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw failure }
            descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw failure }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              (info.st_mode & S_IFMT) == S_IFDIR else {
            close(descriptor)
            throw failure
        }
        return descriptor
    }

    private func checkDestination(_ directory: Int32) throws {
        var info = stat()
        if fstatat(directory, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard isOwnedFile(info) else { throw failure }
        } else if errno != ENOENT { throw failure }
    }

    private func isOwnedFile(_ info: stat) -> Bool {
        info.st_uid == getuid() && (info.st_mode & S_IFMT) == S_IFREG
    }

    private var failure: SwitcherError {
        .message("无法安全读写 Antigravity 的登录回退文件。请检查 ~/.gemini 的权限和文件类型后重试。")
    }
}
#endif
