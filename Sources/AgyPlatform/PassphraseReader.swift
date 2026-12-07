import Foundation
#if os(Windows)
import WinSDK
#else
import Darwin
#endif
import AgyCore

public enum PassphrasePrompt: Equatable, Sendable {
    case exportNew
    case importExisting
}

/// Reads passphrases without echoing on interactive terminals, or from piped stdin when non-interactive.
public enum PassphraseReader {
    public static func read(_ prompt: PassphrasePrompt) throws -> String {
        #if os(Windows)
        return try readWindows(prompt)
        #else
        return try readPOSIX(prompt)
        #endif
    }

    private static func writePrompt(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    #if os(Windows)
    private static func readWindows(_ prompt: PassphrasePrompt) throws -> String {
        let stdInputHandle = DWORD(bitPattern: -10) // STD_INPUT_HANDLE
        guard let handle = GetStdHandle(stdInputHandle), handle != INVALID_HANDLE_VALUE else {
            throw noInputError
        }
        var mode: DWORD = 0
        let isConsole = GetConsoleMode(handle, &mode)
        if isConsole {
            switch prompt {
            case .exportNew:
                let first = try readConsoleLine(
                    handle: handle,
                    originalMode: mode,
                    prompt: "请输入导出加密口令（至少 \(ExportBundle.minimumPassphraseLength) 位）："
                )
                try ExportBundle.validateExportPassphrase(first)
                let confirm = try readConsoleLine(
                    handle: handle,
                    originalMode: mode,
                    prompt: "请再次输入导出加密口令："
                )
                guard first == confirm else {
                    throw SwitcherError.message("两次输入的口令不一致，已取消导出。")
                }
                return first
            case .importExisting:
                let passphrase = try readConsoleLine(
                    handle: handle,
                    originalMode: mode,
                    prompt: "请输入导出文件解密口令："
                )
                try ExportBundle.validateImportPassphrase(passphrase)
                return passphrase
            }
        } else {
            let line = try readPipeLineWindows(handle: handle)
            switch prompt {
            case .exportNew:
                try ExportBundle.validateExportPassphrase(line)
            case .importExisting:
                try ExportBundle.validateImportPassphrase(line)
            }
            return line
        }
    }

    private static func readConsoleLine(handle: HANDLE, originalMode: DWORD, prompt: String) throws -> String {
        writePrompt(prompt)
        let silentMode = originalMode & ~DWORD(ENABLE_ECHO_INPUT)
        guard SetConsoleMode(handle, silentMode) else {
            throw SwitcherError.message("无法隐藏终端输入回显，已取消操作。")
        }
        defer {
            _ = SetConsoleMode(handle, originalMode)
            writePrompt("\n")
        }

        let maxUnits = ExportBundle.maximumPassphraseLength * 2 + 4
        var utf16 = [WCHAR]()
        var unit: WCHAR = 0
        while true {
            var readCount: DWORD = 0
            guard ReadConsoleW(handle, &unit, 1, &readCount, nil), readCount == 1 else {
                if utf16.isEmpty { throw noInputError }
                break
            }
            if unit == 0x000A { break }
            if unit == 0x000D { continue }
            guard utf16.count < maxUnits else {
                throw SwitcherError.message("口令长度超出上限。")
            }
            utf16.append(unit)
        }
        let result = String(decoding: utf16, as: UTF16.self)
        utf16.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            base.initializeMemory(as: UInt8.self, repeating: 0, count: buf.count)
        }
        return result
    }

    private static func readPipeLineWindows(handle: HANDLE) throws -> String {
        let maxBytes = ExportBundle.maximumPassphraseLength * 4 + 4
        var bytes = [UInt8]()
        defer {
            bytes.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                base.initializeMemory(as: UInt8.self, repeating: 0, count: buf.count)
            }
        }
        var byte: UInt8 = 0
        var sawAny = false
        while true {
            var readCount: DWORD = 0
            let ok = ReadFile(handle, &byte, 1, &readCount, nil)
            if !ok || readCount == 0 {
                if !sawAny { throw noInputError }
                break
            }
            sawAny = true
            if byte == 0x0A { break }
            if byte == 0x0D { continue }
            guard bytes.count < maxBytes else {
                throw SwitcherError.message("口令长度超出上限。")
            }
            bytes.append(byte)
        }
        guard let line = String(bytes: bytes, encoding: .utf8) else {
            throw SwitcherError.message("口令包含无效的 UTF-8 字符。")
        }
        return line
    }
    #else
    private static func readPOSIX(_ prompt: PassphrasePrompt) throws -> String {
        if isatty(STDIN_FILENO) != 0 {
            switch prompt {
            case .exportNew:
                let first = try readSilentTTYLine(
                    fd: STDIN_FILENO,
                    prompt: "请输入导出加密口令（至少 \(ExportBundle.minimumPassphraseLength) 位）："
                )
                try ExportBundle.validateExportPassphrase(first)
                let confirm = try readSilentTTYLine(
                    fd: STDIN_FILENO,
                    prompt: "请再次输入导出加密口令："
                )
                guard first == confirm else {
                    throw SwitcherError.message("两次输入的口令不一致，已取消导出。")
                }
                return first
            case .importExisting:
                let passphrase = try readSilentTTYLine(
                    fd: STDIN_FILENO,
                    prompt: "请输入导出文件解密口令："
                )
                try ExportBundle.validateImportPassphrase(passphrase)
                return passphrase
            }
        } else {
            let line = try readLineBytesPOSIX(fd: STDIN_FILENO)
            switch prompt {
            case .exportNew:
                try ExportBundle.validateExportPassphrase(line)
            case .importExisting:
                try ExportBundle.validateImportPassphrase(line)
            }
            return line
        }
    }

    private static func readSilentTTYLine(fd: Int32, prompt: String) throws -> String {
        var original = termios()
        guard tcgetattr(fd, &original) == 0 else {
            throw SwitcherError.message("无法读取终端配置以隐藏输入回显。")
        }
        var silent = original
        silent.c_lflag &= ~tcflag_t(ECHO)
        writePrompt(prompt)
        guard tcsetattr(fd, TCSANOW, &silent) == 0 else {
            throw SwitcherError.message("无法隐藏终端输入回显，已取消操作。")
        }
        defer {
            _ = tcsetattr(fd, TCSANOW, &original)
            writePrompt("\n")
        }
        return try readLineBytesPOSIX(fd: fd)
    }

    private static func readLineBytesPOSIX(fd: Int32) throws -> String {
        let maxBytes = ExportBundle.maximumPassphraseLength * 4 + 4
        var bytes = [UInt8]()
        defer {
            bytes.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                base.initializeMemory(as: UInt8.self, repeating: 0, count: buf.count)
            }
        }
        var byte: UInt8 = 0
        var sawAny = false
        while true {
            let count = Darwin.read(fd, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                throw SwitcherError.message("读取口令失败。")
            }
            if count == 0 {
                if !sawAny { throw noInputError }
                break
            }
            sawAny = true
            if byte == 0x0A { break }
            if byte == 0x0D { continue }
            guard bytes.count < maxBytes else {
                throw SwitcherError.message("口令长度超出上限。")
            }
            bytes.append(byte)
        }
        guard let line = String(bytes: bytes, encoding: .utf8) else {
            throw SwitcherError.message("口令包含无效的 UTF-8 字符。")
        }
        return line
    }
    #endif

    private static let noInputError = SwitcherError.message("无法读取口令：请在交互式终端中运行，或通过标准输入提供口令。")
}
