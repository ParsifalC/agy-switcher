#if os(macOS)
import Foundation
import Darwin
import AgyCore

public final class FileLock: OperationLock {
    private let directory: URL
    private var descriptor: Int32 = -1
    private let mutex = NSLock()
    public init(directory: URL) { self.directory = directory }
    deinit { release() }

    public func acquire() throws {
        mutex.lock()
        defer { mutex.unlock() }
        guard descriptor == -1 else { throw failure }
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) {
            let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { throw failure }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw failure }
        defer { close(directoryFD) }
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0, directoryInfo.st_uid == getuid(),
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR else { throw failure }
        let fd = openat(directoryFD, "operation.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              fchmod(fd, 0o600) == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd); throw failure
        }
        descriptor = fd
    }
    public func release() {
        mutex.lock()
        defer { mutex.unlock() }
        if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor); descriptor = -1 }
    }
    private var failure: SwitcherError { .message("另一个 agy-switcher 正在操作，或无法取得本地锁。请等待其他命令结束后重试。") }
}
#endif
