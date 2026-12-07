import Foundation
#if os(Windows)
import WinSDK
#else
import Darwin
#endif
import AgyCore

/// Safely reads and atomically writes encrypted export bundles across macOS and Windows.
public enum ExportFileStore {
    public static func preflightWrite(to url: URL, overwrite: Bool) throws {
        let normalized = try normalizedDestination(url)
        #if os(Windows)
        try preflightWriteWindows(to: normalized, overwrite: overwrite)
        #else
        try preflightWritePOSIX(to: normalized, overwrite: overwrite)
        #endif
    }

    public static func write(_ data: Data, to url: URL, overwrite: Bool) throws {
        guard data.count <= ExportBundle.maximumBundleSize else {
            throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
        }
        let normalized = try normalizedDestination(url)
        #if os(Windows)
        try writeWindows(data, to: normalized, overwrite: overwrite)
        #else
        try writePOSIX(data, to: normalized, overwrite: overwrite)
        #endif
    }

    public static func read(from url: URL) throws -> Data {
        let path = url.standardizedFileURL.path
        guard !path.isEmpty else {
            throw SwitcherError.message("导出文件路径无效。")
        }
        #if os(Windows)
        return try readWindows(from: url.standardizedFileURL)
        #else
        return try readPOSIX(from: url.standardizedFileURL)
        #endif
    }

    private static func normalizedDestination(_ url: URL) throws -> URL {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0) else {
            throw SwitcherError.message("目标文件路径无效，请指定有效的文件名。")
        }
        return standardized
    }

    #if os(Windows)
    private static let invalidFileAttributes = DWORD(bitPattern: -1) // INVALID_FILE_ATTRIBUTES

    private static func windowsNativePath(_ url: URL) throws -> String {
        guard url.isFileURL,
              let raw = url.withUnsafeFileSystemRepresentation({ $0.map { String(cString: $0) } }),
              !raw.isEmpty else {
            throw SwitcherError.message("目标文件路径无效，请指定有效的文件名。")
        }
        return raw.replacingOccurrences(of: "/", with: "\\")
    }

    private static func preflightWriteWindows(to url: URL, overwrite: Bool) throws {
        let parentPath = try windowsNativePath(url.deletingLastPathComponent())
        let parentAttrs = parentPath.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        guard parentAttrs != invalidFileAttributes,
              parentAttrs & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 else {
            throw SwitcherError.message("目标目录不存在：\(parentPath)")
        }
        let destPath = try windowsNativePath(url)
        let destAttrs = destPath.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        if destAttrs != invalidFileAttributes {
            if destAttrs & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 {
                throw SwitcherError.message("目标路径是一个目录，请指定文件路径。")
            }
            if destAttrs & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
                throw SwitcherError.message("目标路径是符号链接，出于安全考虑已拒绝写入。")
            }
            if !overwrite {
                throw SwitcherError.message("目标文件已存在。如需覆盖，请添加 --force 选项。")
            }
        }
    }

    private static func writeWindows(_ data: Data, to url: URL, overwrite: Bool) throws {
        try preflightWriteWindows(to: url, overwrite: overwrite)
        let parent = url.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".agy-export-\(UUID().uuidString).tmp")
        let tempPath = try windowsNativePath(tempURL)
        let destPath = try windowsNativePath(url)
        let handle = tempPath.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                DWORD(GENERIC_WRITE),
                0,
                nil,
                DWORD(CREATE_NEW),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw SwitcherError.message("无法创建导出文件，请检查目标目录权限。")
        }
        var moved = false
        defer {
            if !moved {
                _ = tempPath.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
            }
        }
        do {
            defer { CloseHandle(handle) }
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    var written: DWORD = 0
                    let ok = WriteFile(
                        handle,
                        bytes.baseAddress!.advanced(by: offset),
                        DWORD(bytes.count - offset),
                        &written,
                        nil
                    )
                    guard ok, written > 0 else {
                        throw SwitcherError.message("写入导出文件失败，请检查磁盘空间和权限。")
                    }
                    offset += Int(written)
                }
            }
            guard FlushFileBuffers(handle) else {
                throw SwitcherError.message("刷新导出文件到磁盘失败。")
            }
        }
        let flags = DWORD(MOVEFILE_WRITE_THROUGH) | (overwrite ? DWORD(MOVEFILE_REPLACE_EXISTING) : 0)
        let moveOK = tempPath.withCString(encodedAs: UTF16.self) { src in
            destPath.withCString(encodedAs: UTF16.self) { dst in
                MoveFileExW(src, dst, flags)
            }
        }
        guard moveOK else {
            let code = GetLastError()
            if !overwrite && (code == DWORD(ERROR_ALREADY_EXISTS) || code == DWORD(ERROR_FILE_EXISTS)) {
                throw SwitcherError.message("目标文件已存在。如需覆盖，请添加 --force 选项。")
            }
            throw SwitcherError.message("保存导出文件失败（\(code)），请检查目标路径权限。")
        }
        moved = true
    }

    private static func readWindows(from url: URL) throws -> Data {
        let nativePath = try windowsNativePath(url)
        let attrs = nativePath.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        if attrs != invalidFileAttributes && (attrs & DWORD(FILE_ATTRIBUTE_DIRECTORY)) != 0 {
            throw SwitcherError.message("指定路径是一个目录，请提供导出文件路径。")
        }
        let handle = nativePath.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                DWORD(GENERIC_READ),
                DWORD(FILE_SHARE_READ),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            let code = GetLastError()
            if code == DWORD(ERROR_FILE_NOT_FOUND) || code == DWORD(ERROR_PATH_NOT_FOUND) {
                throw SwitcherError.message("找不到导出文件：\(nativePath)")
            }
            throw SwitcherError.message("无法打开导出文件（\(code)），请检查路径和权限。")
        }
        defer { CloseHandle(handle) }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else {
            throw SwitcherError.message("无法读取导出文件信息。")
        }
        guard info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) == 0 else {
            throw SwitcherError.message("指定路径是一个目录，请提供导出文件路径。")
        }
        guard info.nFileSizeHigh == 0, Int(info.nFileSizeLow) <= ExportBundle.maximumBundleSize else {
            throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            var count: DWORD = 0
            guard ReadFile(handle, &buffer, DWORD(buffer.count), &count, nil) else {
                throw SwitcherError.message("读取导出文件失败。")
            }
            if count == 0 { return result }
            guard result.count + Int(count) <= ExportBundle.maximumBundleSize else {
                throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
            }
            result.append(contentsOf: buffer.prefix(Int(count)))
        }
    }
    #else
    private static func preflightWritePOSIX(to url: URL, overwrite: Bool) throws {
        let dir = try openParentDirectoryPOSIX(for: url)
        defer { close(dir) }
        try checkDestinationPOSIX(in: dir, name: url.lastPathComponent, overwrite: overwrite)
    }

    private static func writePOSIX(_ data: Data, to url: URL, overwrite: Bool) throws {
        let dir = try openParentDirectoryPOSIX(for: url)
        defer { close(dir) }
        let name = url.lastPathComponent
        try checkDestinationPOSIX(in: dir, name: name, overwrite: overwrite)

        let temporary = ".agy-export-\(UUID().uuidString).tmp"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw SwitcherError.message("无法创建导出文件，请检查目标目录权限。")
        }
        var moved = false
        defer {
            close(fd)
            if !moved {
                unlinkat(dir, temporary, 0)
            }
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SwitcherError.message("写入导出文件失败，请检查磁盘空间和权限。")
                }
                guard written > 0 else {
                    throw SwitcherError.message("写入导出文件失败。")
                }
                offset += written
            }
        }
        if fchmod(fd, 0o600) != 0 && errno != ENOTSUP {
            throw SwitcherError.message("设置导出文件权限（0600）失败。")
        }
        if fsync(fd) != 0 && errno != EINVAL && errno != ENOTSUP {
            throw SwitcherError.message("刷新导出文件到磁盘失败。")
        }
        try checkDestinationPOSIX(in: dir, name: name, overwrite: overwrite)
        guard renameat(dir, temporary, dir, name) == 0 else {
            throw SwitcherError.message("保存导出文件失败，请检查目标路径权限。")
        }
        moved = true
        _ = fsync(dir)
    }

    private static func readPOSIX(from url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT {
                throw SwitcherError.message("找不到导出文件：\(url.path)")
            }
            if errno == EISDIR {
                throw SwitcherError.message("指定路径是一个目录，请提供导出文件路径。")
            }
            throw SwitcherError.message("无法打开导出文件，请检查路径和权限。")
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw SwitcherError.message("无法读取导出文件信息。")
        }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            throw SwitcherError.message("指定路径是一个目录，请提供导出文件路径。")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw SwitcherError.message("导出路径必须是普通文件。")
        }
        guard info.st_size >= 0, info.st_size <= ExportBundle.maximumBundleSize else {
            throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw SwitcherError.message("读取导出文件失败。")
            }
            if count == 0 { return result }
            guard result.count + count <= ExportBundle.maximumBundleSize else {
                throw SwitcherError.message("导出文件过大，超过允许上限（4 MiB）。")
            }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func openParentDirectoryPOSIX(for url: URL) throws -> Int32 {
        let parent = url.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                throw SwitcherError.message("目标目录不存在：\(parent.path)")
            }
            throw SwitcherError.message("无法访问目标目录：\(parent.path)")
        }
        return fd
    }

    private static func checkDestinationPOSIX(in directory: Int32, name: String, overwrite: Bool) throws {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            let fileType = info.st_mode & S_IFMT
            if fileType == S_IFDIR {
                throw SwitcherError.message("目标路径是一个目录，请指定文件路径。")
            }
            if fileType == S_IFLNK {
                throw SwitcherError.message("目标路径是符号链接，出于安全考虑已拒绝写入。")
            }
            guard fileType == S_IFREG else {
                throw SwitcherError.message("目标路径不是普通文件，无法写入。")
            }
            if !overwrite {
                throw SwitcherError.message("目标文件已存在。如需覆盖，请添加 --force 选项。")
            }
        } else if errno != ENOENT {
            throw SwitcherError.message("无法检查目标文件路径状态，请检查权限。")
        }
    }
    #endif
}
