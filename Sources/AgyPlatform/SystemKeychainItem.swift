#if os(macOS)
import Darwin
import Foundation
import Security
import AgyCore

/// Uses /usr/bin/security directly so Antigravity (go-keyring) and agy-switcher
/// share the exact same Apple-signed binary, ACL trusted application, and
/// apple-tool partition without triggering repeated Keychain authorization prompts.
/// Credentials are written over an anonymous stdin pipe (`security -i`) and never
/// appear in process arguments, logs, or temporary files.
public final class SystemKeychainItem: CredentialStore {
    static let maximumInteractiveLineLength = 4096
    static let maximumReadStderrSize = 8 * CredentialSnapshot.maximumItemSize

    struct CommandResult: Equatable {
        let status: Int32
        let stderr: Data
    }

    private let service: String
    private let account: String
    private let keychainPath: String?
    private let runCommand: ([String], Data?) throws -> CommandResult

    public convenience init(service: String, account: String) {
        self.init(service: service, account: account, keychainPath: nil, runCommand: Self.execute)
    }

    init(
        service: String,
        account: String,
        keychainPath: String? = nil,
        runCommand: @escaping ([String], Data?) throws -> CommandResult
    ) {
        self.service = service
        self.account = account
        self.keychainPath = keychainPath
        self.runCommand = runCommand
    }

    public func read() throws -> Data? {
        try validateIdentifiers(allowLineBreaks: true)
        var arguments = ["find-generic-password", "-s", service, "-a", account, "-g"]
        if let keychainPath { arguments.append(keychainPath) }
        let result = try runCommand(arguments, nil)
        if result.status == Self.itemNotFoundExitCode { return nil }
        guard result.status == 0 else { try Self.throwKeychainFailure(result) }
        return try Self.parsePassword(from: result.stderr)
    }

    public func write(_ value: Data?) throws {
        try validateIdentifiers(allowLineBreaks: value == nil)
        var deleteArguments = ["delete-generic-password", "-s", service, "-a", account]
        if let keychainPath { deleteArguments.append(keychainPath) }
        guard let value else {
            let result = try runCommand(deleteArguments, nil)
            if result.status == 0 || result.status == Self.itemNotFoundExitCode { return }
            try Self.throwKeychainFailure(result)
        }
        guard value.count <= CredentialSnapshot.maximumItemSize else { throw Self.failure }
        // Build and validate the interactive command before mutating the existing item.
        let commandLine = try Self.makeAddCommandLine(
            service: service,
            account: account,
            value: value,
            keychainPath: keychainPath
        )
        // Recreating via /usr/bin/security heals legacy items whose ACL/partition
        // still belong to another binary (since `add-generic-password -U` preserves old ACLs).
        let deleteResult = try runCommand(deleteArguments, nil)
        if deleteResult.status != 0 && deleteResult.status != Self.itemNotFoundExitCode {
            try Self.throwKeychainFailure(deleteResult)
        }
        let addResult = try runCommand(["-i"], commandLine)
        guard addResult.status == 0 else { try Self.throwKeychainFailure(addResult) }
    }

    private func validateIdentifiers(allowLineBreaks: Bool) throws {
        let values = [service, account] + (keychainPath.map { [$0] } ?? [])
        for value in values {
            if value.utf8.contains(0) { throw Self.failure }
            if !allowLineBreaks && (value.utf8.contains(0x0a) || value.utf8.contains(0x0d)) {
                throw Self.failure
            }
        }
    }

    static func makeAddCommandLine(
        service: String,
        account: String,
        value: Data,
        keychainPath: String? = nil
    ) throws -> Data {
        for field in [service, account] + (keychainPath.map { [$0] } ?? []) {
            if field.utf8.contains(0) || field.utf8.contains(0x0a) || field.utf8.contains(0x0d) {
                throw failure
            }
        }
        let valueFlag: String
        if value.isEmpty {
            valueFlag = #"-w """#
        } else if value.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) {
            let ascii = String(decoding: value, as: UTF8.self)
            valueFlag = "-w \(quoteInteractive(ascii))"
        } else {
            valueFlag = "-X \(hexEncode(value))"
        }
        var line = "add-generic-password -U -s \(quoteInteractive(service)) -a \(quoteInteractive(account)) \(valueFlag)"
        if let keychainPath {
            line += " \(quoteInteractive(keychainPath))"
        }
        line += "\n"
        let data = Data(line.utf8)
        guard data.count <= maximumInteractiveLineLength else {
            throw SwitcherError.message("Antigravity 登录凭据超出系统钥匙串工具单行写入上限，已取消写入并保留原数据。")
        }
        return data
    }

    static func parsePassword(from stderr: Data) throws -> Data {
        guard stderr.count <= maximumReadStderrSize else { throw failure }
        let prefix = Data("password: ".utf8)
        let lines = stderr.split(separator: 0x0a, omittingEmptySubsequences: false)
        let matches = lines.filter { $0.starts(with: prefix) }
        guard matches.count == 1, let line = matches.first else { throw failure }
        let payload = line.dropFirst(prefix.count)
        if payload.isEmpty { return Data() }
        if payload.starts(with: Data("0x".utf8)) {
            let hexBytes = payload.dropFirst(2).prefix(while: { $0 != 0x20 })
            let decoded = try hexDecode(hexBytes)
            guard decoded.count <= CredentialSnapshot.maximumItemSize else { throw failure }
            return decoded
        }
        if payload.count >= 2, payload.first == 0x22, payload.last == 0x22 {
            let decoded = Data(payload.dropFirst().dropLast())
            guard decoded.count <= CredentialSnapshot.maximumItemSize else { throw failure }
            return decoded
        }
        throw failure
    }

    static func quoteInteractive(_ value: String) -> String {
        var result = "\""
        result.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            if scalar == "\\" || scalar == "\"" {
                result.append("\\")
            }
            result.unicodeScalars.append(scalar)
        }
        result.append("\"")
        return result
    }

    static func hexEncode(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(data.count * 2)
        for byte in data {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func hexDecode<S: Collection>(_ bytes: S) throws -> Data where S.Element == UInt8 {
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { throw failure }
        var decoded = Data()
        decoded.reserveCapacity(bytes.count / 2)
        var iterator = bytes.makeIterator()
        while let highByte = iterator.next(), let lowByte = iterator.next() {
            guard let high = hexNibble(highByte), let low = hexNibble(lowByte) else { throw failure }
            decoded.append((high << 4) | low)
        }
        return decoded
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private static func throwKeychainFailure(_ result: CommandResult) throws -> Never {
        if let status = parseReturnedStatus(from: result.stderr), status != errSecSuccess {
            try KeychainItem.check(status)
        }
        if let mapped = mapExitCode(result.status) {
            try KeychainItem.check(mapped)
        }
        throw failure
    }

    static func parseReturnedStatus(from stderr: Data) -> OSStatus? {
        guard let text = String(data: stderr, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            guard let range = line.range(of: ": returned ") else { continue }
            let token = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let status = OSStatus(token) {
                return status
            }
        }
        return nil
    }

    static func mapExitCode(_ code: Int32) -> OSStatus? {
        switch code {
        case itemNotFoundExitCode: return errSecItemNotFound
        case 128: return errSecUserCanceled
        case 51: return errSecAuthFailed
        case 36: return errSecInteractionNotAllowed
        case 45: return errSecDuplicateItem
        case 206: return errSecParam
        default: return nil
        }
    }

    static func execute(arguments: [String], input: Data?) throws -> CommandResult {
        let process = Process()
        let stderr = Pipe()
        let stdin = input == nil ? nil : Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardInput = stdin ?? FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        defer {
            try? stdin?.fileHandleForWriting.close()
            try? stderr.fileHandleForReading.close()
        }
        if let stdin {
            // A failed helper must produce an error instead of terminating the parent with SIGPIPE.
            guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw failure
            }
        }
        do {
            try process.run()
            if let stdin, let input {
                try stdin.fileHandleForWriting.write(contentsOf: input)
                try stdin.fileHandleForWriting.close()
            }
            // Drain stderr before waiting to prevent pipe buffer deadlocks on large items.
            let errorData = try stderr.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationReason == .exit else { throw failure }
            return CommandResult(status: process.terminationStatus, stderr: errorData)
        } catch {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            throw failure
        }
    }

    private static let itemNotFoundExitCode: Int32 = 44

    private static var failure: SwitcherError {
        .message("系统钥匙串工具未能完成凭据读写。请检查 macOS 钥匙串授权后重试。")
    }
}
#endif
