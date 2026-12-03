#if os(Windows)
import Foundation
import WinSDK
import AgyCore

/// An unshared, noninheritable handle provides a nonblocking cross-process lock.
/// Windows releases the handle when its owning process exits or crashes.
public final class FileLock: OperationLock {
    private let directory: URL
    private var handle: HANDLE?
    private var pinnedDirectory: WindowsPrivateDirectory?
    private let mutex = NSLock()

    public init(directory: URL) { self.directory = directory }
    deinit { release() }

    public func acquire() throws {
        mutex.lock()
        defer { mutex.unlock() }
        guard handle == nil else { throw failure }
        do {
            guard let pinned = try WindowsPrivateDirectory.open(directory, create: true),
                  let opened = try pinned.openFile(
                    name: "operation.lock", access: DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE) | DWORD(READ_CONTROL),
                    sharing: 0, creation: DWORD(OPEN_ALWAYS)) else { throw failure }
            pinnedDirectory = pinned
            handle = opened
        } catch {
            throw failure
        }
    }

    public func release() {
        mutex.lock()
        defer { mutex.unlock() }
        if let handle { CloseHandle(handle) }
        handle = nil
        pinnedDirectory = nil
    }

    private var failure: SwitcherError {
        .message("另一个 agy-switcher 正在操作，或无法取得本地锁。请等待其他命令结束后重试。")
    }
}
#endif
