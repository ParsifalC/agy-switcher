#if os(Windows)
import Foundation
import WinSDK
import AgyCore

/// Antigravity's go-keyring entry uses a `service:account` target and raw bytes.
/// Confirmed in orbitswitch 832ae20c5f515d35890788d9267e24d4a1ce2608,
/// src-tauri/src/secret_store/windows.rs, and antigravity-account-switcher
/// f71a30bf3aa3a05a92d05f6eeb3aceae0f058209, switch.py (KEYRING_TARGET).
public final class WindowsCredentialItem: CredentialStore {
    private let service: String
    private let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    public func read() throws -> Data? {
        let target = try targetName()
        guard let item = try readItem(target) else { return nil }
        defer { CredFree(item) }
        let count = Int(item.pointee.CredentialBlobSize)
        guard count <= Int(CRED_MAX_CREDENTIAL_BLOB_SIZE) else { throw windowsStorageFailure }
        if count == 0 { return Data() }
        guard let bytes = item.pointee.CredentialBlob else { throw windowsStorageFailure }
        return Data(bytes: bytes, count: count)
    }

    public func write(_ value: Data?) throws {
        let target = try targetName()
        guard let value else {
            let deleted = target.withCString(encodedAs: UTF16.self) {
                CredDeleteW($0, DWORD(CRED_TYPE_GENERIC), 0)
            }
            if !deleted {
                let code = GetLastError()
                if code != ERROR_NOT_FOUND { throw credentialFailure(code) }
            }
            return
        }
        guard value.count <= Int(CRED_MAX_CREDENTIAL_BLOB_SIZE) else {
            throw SwitcherError.message("Windows 登录凭据超过系统凭据管理器的大小限制，已取消写入。")
        }
        let existing = try readItem(target)
        defer { if let existing { CredFree(existing) } }
        var targetUTF16 = Array(target.utf16) + [0]
        var accountUTF16 = Array(account.utf16) + [0]
        try targetUTF16.withUnsafeMutableBufferPointer { targetBuffer in
            try accountUTF16.withUnsafeMutableBufferPointer { accountBuffer in
                try value.withUnsafeBytes { bytes in
                    // Preserve the existing entry's persistence, attributes, and metadata.
                    var credential = existing?.pointee ?? CREDENTIALW()
                    if existing == nil {
                        credential.Type = DWORD(CRED_TYPE_GENERIC)
                        credential.TargetName = targetBuffer.baseAddress
                        credential.UserName = accountBuffer.baseAddress
                        credential.Persist = DWORD(CRED_PERSIST_LOCAL_MACHINE)
                    }
                    credential.CredentialBlobSize = DWORD(bytes.count)
                    credential.CredentialBlob = UnsafeMutablePointer(mutating: bytes.bindMemory(to: BYTE.self).baseAddress)
                    guard CredWriteW(&credential, 0) else { throw credentialFailure(GetLastError()) }
                }
            }
        }
    }

    private func targetName() throws -> String {
        let target = service + ":" + account
        // wincred.h defines the nonimportable username limit as (256 + 1 + 256).
        let maximumUsernameLength = 2 * Int(CRED_MAX_STRING_LENGTH) + 1
        guard !service.isEmpty, !account.isEmpty, !target.utf16.contains(0),
              target.utf16.count <= Int(CRED_MAX_GENERIC_TARGET_NAME_LENGTH),
              account.utf16.count <= maximumUsernameLength else { throw windowsStorageFailure }
        return target
    }

    private func readItem(_ target: String) throws -> UnsafeMutablePointer<CREDENTIALW>? {
        var item: UnsafeMutablePointer<CREDENTIALW>?
        let found = target.withCString(encodedAs: UTF16.self) {
            CredReadW($0, DWORD(CRED_TYPE_GENERIC), 0, &item)
        }
        guard found else {
            let code = GetLastError()
            if code == ERROR_NOT_FOUND { return nil }
            throw credentialFailure(code)
        }
        guard let item else { throw windowsStorageFailure }
        return item
    }

    private func credentialFailure(_ code: DWORD) -> SwitcherError {
        .message("Windows 凭据管理器操作失败（\(code)），请检查当前用户的登录会话和凭据访问权限。")
    }
}

/// Current-user DPAPI protection accommodates the entire 2 MiB account vault.
public final class DPAPICredentialFile: CredentialStore {
    public let url: URL
    private static let maximumPlaintextSize = 2 * 1024 * 1024
    private static let maximumCiphertextSize = maximumPlaintextSize + 64 * 1024

    public init(url: URL) { self.url = url }

    public func read() throws -> Data? {
        guard let encrypted = try WindowsCredentialFile(url: url, maximumSize: Self.maximumCiphertextSize).read() else {
            return nil
        }
        return try transform(encrypted, protecting: false)
    }

    public func write(_ value: Data?) throws {
        guard (value?.count ?? 0) <= Self.maximumPlaintextSize else {
            throw SwitcherError.message("账号库过大，已取消保存。")
        }
        let encrypted = try value.map { try transform($0, protecting: true) }
        try WindowsCredentialFile(url: url, maximumSize: Self.maximumCiphertextSize).write(encrypted)
    }

    private func transform(_ data: Data, protecting: Bool) throws -> Data {
        try data.withUnsafeBytes { bytes in
            var input = DATA_BLOB()
            input.cbData = DWORD(bytes.count)
            input.pbData = UnsafeMutablePointer(mutating: bytes.bindMemory(to: BYTE.self).baseAddress)
            var output = DATA_BLOB()
            let succeeded: Bool
            if protecting {
                succeeded = CryptProtectData(&input, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &output)
            } else {
                succeeded = CryptUnprotectData(&input, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), &output)
            }
            guard succeeded else {
                throw SwitcherError.message("无法使用当前 Windows 用户解密或保存账号库（\(GetLastError())）。已保留原数据。")
            }
            defer {
                if let buffer = output.pbData {
                    UnsafeMutableRawPointer(buffer).initializeMemory(as: UInt8.self, repeating: 0, count: Int(output.cbData))
                    LocalFree(buffer)
                }
            }
            let limit = protecting ? Self.maximumCiphertextSize : Self.maximumPlaintextSize
            guard Int(output.cbData) <= limit else { throw windowsStorageFailure }
            if output.cbData == 0 { return Data() }
            guard let buffer = output.pbData else { throw windowsStorageFailure }
            return Data(bytes: buffer, count: Int(output.cbData))
        }
    }
}

/// Losslessly reads and replaces Desktop's raw JSON fallback, including empty files.
public final class FallbackCredentialFile: CredentialStore {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func read() throws -> Data? {
        try WindowsCredentialFile(url: url, maximumSize: CredentialSnapshot.maximumItemSize).read()
    }

    public func write(_ value: Data?) throws {
        try WindowsCredentialFile(url: url, maximumSize: CredentialSnapshot.maximumItemSize).write(value)
    }
}

private struct WindowsCredentialFile {
    let url: URL
    let maximumSize: Int

    func read() throws -> Data? {
        guard let directory = try WindowsPrivateDirectory.open(url.deletingLastPathComponent(), create: false) else {
            return nil
        }
        return try withExtendedLifetime(directory) {
            guard let handle = try directory.openFile(
                name: url.lastPathComponent, access: DWORD(GENERIC_READ) | DWORD(READ_CONTROL),
                sharing: DWORD(FILE_SHARE_READ), creation: DWORD(OPEN_EXISTING)) else { return nil }
            defer { CloseHandle(handle) }
            var info = BY_HANDLE_FILE_INFORMATION()
            guard GetFileInformationByHandle(handle, &info), info.nFileSizeHigh == 0,
                  Int(info.nFileSizeLow) <= maximumSize else { throw windowsStorageFailure }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                var count: DWORD = 0
                guard ReadFile(handle, &buffer, DWORD(buffer.count), &count, nil) else { throw windowsStorageFailure }
                if count == 0 { return result }
                guard Int(count) <= maximumSize - result.count else { throw windowsStorageFailure }
                result.append(contentsOf: buffer.prefix(Int(count)))
            }
        }
    }

    func write(_ value: Data?) throws {
        guard (value?.count ?? 0) <= maximumSize else { throw windowsStorageFailure }
        guard let directory = try WindowsPrivateDirectory.open(url.deletingLastPathComponent(), create: value != nil) else {
            return
        }
        try withExtendedLifetime(directory) {
            guard let value else {
                guard let handle = try directory.openFile(
                    name: url.lastPathComponent, access: DWORD(DELETE) | DWORD(READ_CONTROL),
                    sharing: 0, creation: DWORD(OPEN_EXISTING)) else { return }
                defer { CloseHandle(handle) }
                guard WindowsPrivateDirectory.markForDeletion(handle) else { throw windowsStorageFailure }
                return
            }
            try checkDestination(directory)
            let temporary = ".agy-switcher-" + UUID().uuidString + ".tmp"
            guard let handle = try directory.openFile(
                name: temporary, access: DWORD(GENERIC_WRITE) | DWORD(DELETE) | DWORD(READ_CONTROL),
                sharing: 0, creation: DWORD(CREATE_NEW)) else { throw windowsStorageFailure }
            var renamed = false
            defer {
                if !renamed { _ = WindowsPrivateDirectory.markForDeletion(handle) }
                CloseHandle(handle)
            }
            try value.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    var count: DWORD = 0
                    guard WriteFile(handle, bytes.baseAddress!.advanced(by: offset), DWORD(bytes.count - offset), &count, nil),
                          count > 0 else { throw windowsStorageFailure }
                    offset += Int(count)
                }
            }
            guard FlushFileBuffers(handle) else { throw windowsStorageFailure }
            try checkDestination(directory)
            try directory.rename(handle, to: url.lastPathComponent)
            renamed = true
            guard FlushFileBuffers(handle) else { throw windowsStorageFailure }
        }
    }

    private func checkDestination(_ directory: WindowsPrivateDirectory) throws {
        if let handle = try directory.openFile(
            name: url.lastPathComponent, access: DWORD(FILE_READ_ATTRIBUTES) | DWORD(READ_CONTROL),
            sharing: DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), creation: DWORD(OPEN_EXISTING)) {
            CloseHandle(handle)
        }
    }
}

let windowsStorageFailure = SwitcherError.message("无法安全访问 Windows 本地凭据文件。请检查当前用户目录的权限、文件类型和磁盘状态。")

private func windowsStorageFailure(_ detail: String) -> SwitcherError {
    .message("无法安全访问 Windows 本地凭据文件（\(detail)）。请检查当前用户目录的权限、文件类型和磁盘状态。")
}

/// Pins every directory component so renames and reparse-point substitution fail.
/// FileLock retains this object for the entire duration of the operation.
final class WindowsPrivateDirectory {
    private let path: String
    private let security: WindowsFileSecurity
    private var handles: [HANDLE] = []

    private init(path: String, security: WindowsFileSecurity) {
        self.path = path
        self.security = security
    }

    deinit { for handle in handles.reversed() { CloseHandle(handle) } }

    static func open(_ url: URL, create: Bool) throws -> WindowsPrivateDirectory? {
        let path = try localPath(url)
        let security = try WindowsFileSecurity()
        let result = WindowsPrivateDirectory(path: path, security: security)
        let root = String(path.prefix(3))
        let components = path.dropFirst(3).split(separator: "\\")
        var current = root
        var paths = [root]
        for component in components {
            if !current.hasSuffix("\\") { current += "\\" }
            current += component
            paths.append(current)
        }
        for path in paths {
            let native = "\\\\?\\" + path
            var handle = openDirectoryHandle(native)
            if handle == INVALID_HANDLE_VALUE {
                let code = GetLastError()
                guard code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND else { throw windowsStorageFailure }
                guard create else { return nil }
                let created = security.withAttributes { attributes in
                    native.withCString(encodedAs: UTF16.self) { CreateDirectoryW($0, attributes) }
                }
                if !created && GetLastError() != ERROR_ALREADY_EXISTS { throw windowsStorageFailure }
                handle = openDirectoryHandle(native)
            }
            guard let handle, handle != INVALID_HANDLE_VALUE else { throw windowsStorageFailure }
            result.handles.append(handle)
            var info = BY_HANDLE_FILE_INFORMATION()
            guard GetFileInformationByHandle(handle, &info), GetFileType(handle) == FILE_TYPE_DISK,
                  info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0,
                  info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 else { throw windowsStorageFailure }
        }
        guard let last = result.handles.last else { throw windowsStorageFailure("目录句柄为空") }
        try security.validate(last, isDirectory: true, path: path)
        return result
    }

    func openFile(name: String, access: DWORD, sharing: DWORD, creation: DWORD) throws -> HANDLE? {
        let path = try childPath(name)
        let handle = security.withAttributes { attributes in
            path.withCString(encodedAs: UTF16.self) {
                CreateFileW($0, access, sharing, attributes, creation,
                            DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS), nil)
            }
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            let code = GetLastError()
            if creation == OPEN_EXISTING && code == ERROR_FILE_NOT_FOUND { return nil }
            throw windowsStorageFailure
        }
        do {
            var info = BY_HANDLE_FILE_INFORMATION()
            guard GetFileInformationByHandle(handle, &info), GetFileType(handle) == FILE_TYPE_DISK,
                  info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE) == 0,
                  info.nNumberOfLinks == 1 else { throw windowsStorageFailure("不支持符号链接、硬链接或非常规文件：\(name)") }
            try security.validate(handle, isDirectory: false, path: name)
            return handle
        } catch {
            CloseHandle(handle)
            throw error
        }
    }

    func rename(_ handle: HANDLE, to name: String) throws {
        let target = Array(try childPath(name).utf16)
        guard let offset = MemoryLayout<FILE_RENAME_INFO>.offset(of: \.FileName) else { throw windowsStorageFailure }
        let size = MemoryLayout<FILE_RENAME_INFO>.size + target.count * MemoryLayout<WCHAR>.size
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<FILE_RENAME_INFO>.alignment)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let info = buffer.bindMemory(to: FILE_RENAME_INFO.self, capacity: 1)
        info.pointee.ReplaceIfExists = 1
        info.pointee.RootDirectory = nil
        info.pointee.FileNameLength = DWORD(target.count * MemoryLayout<WCHAR>.size)
        target.withUnsafeBytes { bytes in
            buffer.advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        guard SetFileInformationByHandle(handle, FileRenameInfo, buffer, DWORD(size)) else { throw windowsStorageFailure }
    }

    static func markForDeletion(_ handle: HANDLE) -> Bool {
        // FILE_DISPOSITION_INFO contains a single BOOLEAN. Its field name is
        // macro-expanded differently across Windows SDKs imported by Swift.
        var deleteFile: BOOLEAN = 1
        return SetFileInformationByHandle(handle, FileDispositionInfo, &deleteFile, DWORD(MemoryLayout<BOOLEAN>.size))
    }

    private func childPath(_ name: String) throws -> String {
        guard Self.isSafeComponent(name) else { throw windowsStorageFailure }
        return "\\\\?\\" + path + (path.hasSuffix("\\") ? "" : "\\") + name
    }

    private static func openDirectoryHandle(_ path: String) -> HANDLE? {
        path.withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(FILE_READ_ATTRIBUTES) | DWORD(READ_CONTROL), DWORD(FILE_SHARE_READ), nil,
                        DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
    }

    private static func localPath(_ url: URL) throws -> String {
        guard url.isFileURL, let raw = url.withUnsafeFileSystemRepresentation({ $0.map { String(cString: $0) } }) else {
            throw windowsStorageFailure
        }
        let path = raw.replacingOccurrences(of: "/", with: "\\")
        let bytes = Array(path.utf16)
        // Local user storage excludes UNC/device namespaces and alternate streams.
        guard bytes.count >= 3, (65...90).contains(bytes[0]) || (97...122).contains(bytes[0]),
              bytes[1] == 58, bytes[2] == 92 else { throw windowsStorageFailure }
        let components = path.dropFirst(3).split(separator: "\\")
        guard components.allSatisfy({ isSafeComponent(String($0)) }) else { throw windowsStorageFailure }
        return String(path.prefix(3)) + components.joined(separator: "\\")
    }

    private static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.hasSuffix(".") && !value.hasSuffix(" ")
            && !value.unicodeScalars.contains { $0.value < 32 || "\\/:*?\"<>|".unicodeScalars.contains($0) }
    }
}

/// New directories and files have a protected DACL granting access to this user.
private final class WindowsFileSecurity {
    private let descriptor: PSECURITY_DESCRIPTOR
    private let userSID: PSID

    init() throws {
        var token: HANDLE?
        guard OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_QUERY), &token), let token else { throw windowsStorageFailure }
        defer { CloseHandle(token) }
        var size: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &size)
        guard size >= MemoryLayout<TOKEN_USER>.size else { throw windowsStorageFailure }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<TOKEN_USER>.alignment)
        defer { buffer.deallocate() }
        guard GetTokenInformation(token, TokenUser, buffer, size, &size) else { throw windowsStorageFailure }
        let sid = buffer.load(as: TOKEN_USER.self).User.Sid
        var sidText: LPWSTR?
        guard ConvertSidToStringSidW(sid, &sidText), let sidText else { throw windowsStorageFailure }
        defer { LocalFree(sidText) }
        let user = String(decodingCString: sidText, as: UTF16.self)
        let sddl = "O:" + user + "D:P(A;OICI;FA;;;" + user + ")"
        var descriptor: PSECURITY_DESCRIPTOR?
        let converted = sddl.withCString(encodedAs: UTF16.self) {
            ConvertStringSecurityDescriptorToSecurityDescriptorW($0, DWORD(SDDL_REVISION_1), &descriptor, nil)
        }
        guard converted, let descriptor else { throw windowsStorageFailure }
        var owner: PSID?
        var defaulted: WindowsBool = false
        guard GetSecurityDescriptorOwner(descriptor, &owner, &defaulted), let owner else {
            LocalFree(descriptor)
            throw windowsStorageFailure
        }
        self.descriptor = descriptor
        self.userSID = owner
    }

    deinit { LocalFree(descriptor) }

    func withAttributes<T>(_ body: (UnsafeMutablePointer<SECURITY_ATTRIBUTES>) throws -> T) rethrows -> T {
        var attributes = SECURITY_ATTRIBUTES()
        attributes.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
        attributes.lpSecurityDescriptor = descriptor
        attributes.bInheritHandle = false
        return try body(&attributes)
    }

    func validate(_ handle: HANDLE, isDirectory: Bool, path: String) throws {
        var owner: PSID?
        var dacl: PACL?
        var descriptor: PSECURITY_DESCRIPTOR?
        let status = GetSecurityInfo(handle, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION),
                                     &owner, nil, &dacl, nil, &descriptor)
        guard status == ERROR_SUCCESS, let descriptor else { throw windowsStorageFailure("读取 ACL 失败：\(path)，错误码 \(status)") }
        defer { LocalFree(descriptor) }
        // Elevated applications can create user-profile files owned by Administrators.
        // The DACL must still limit access to this user and trusted system principals.
        guard let owner, let dacl,
              EqualSid(owner, userSID) || IsWellKnownSid(owner, WinBuiltinAdministratorsSid) ||
              IsWellKnownSid(owner, WinLocalSystemSid) else { throw windowsStorageFailure("所有者异常：\(path)") }
        // FILE_WRITE_DATA (0x2) | FILE_APPEND_DATA (0x4) | FILE_WRITE_EA (0x10)
        // | FILE_DELETE_CHILD (0x40) | FILE_WRITE_ATTRIBUTES (0x100) plus standard write/admin bits.
        let directoryWriteMask: DWORD = 0x0156
            | DWORD(DELETE) | DWORD(WRITE_DAC) | DWORD(WRITE_OWNER)
            | DWORD(GENERIC_WRITE) | DWORD(GENERIC_ALL)
        for index in 0..<dacl.pointee.AceCount {
            var rawACE: LPVOID?
            guard GetAce(dacl, DWORD(index), &rawACE), let rawACE else { throw windowsStorageFailure("读取 ACE 失败：\(path)") }
            let header = rawACE.load(as: ACE_HEADER.self)
            if header.AceFlags & BYTE(INHERIT_ONLY_ACE) != 0 || header.AceType == BYTE(ACCESS_DENIED_ACE_TYPE) { continue }
            guard header.AceType == BYTE(ACCESS_ALLOWED_ACE_TYPE),
                  let offset = MemoryLayout<ACCESS_ALLOWED_ACE>.offset(of: \.SidStart) else {
                throw windowsStorageFailure("不支持的 ACE 类型：\(path)")
            }
            let ace = rawACE.load(as: ACCESS_ALLOWED_ACE.self)
            let sid = rawACE.advanced(by: offset)
            if EqualSid(sid, userSID) || IsWellKnownSid(sid, WinLocalSystemSid) || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) {
                continue
            }
            // Existing external directories (such as ~/.gemini created by Antigravity)
            // may inherit read-only directory entries on domain/custom Windows profiles.
            // Never permit non-owner write permissions on directories or any non-owner access on files.
            if isDirectory, (ace.Mask & directoryWriteMask) == 0 {
                continue
            }
            throw windowsStorageFailure("权限过于宽松：\(path)")
        }
    }
}
#endif
