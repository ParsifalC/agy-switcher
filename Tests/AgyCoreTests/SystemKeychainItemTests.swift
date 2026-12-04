#if os(macOS)
import Foundation
import Security
import XCTest
@testable import AgyCore
@testable import AgyPlatform

final class SystemKeychainItemTests: XCTestCase {
    private struct Invocation {
        let arguments: [String]
        let input: Data?
    }

    func testReadParsesQuotedHexAndEmptyStderrOutputs() throws {
        let cases: [(stderr: String, expected: Data)] = [
            ("password: \n", Data()),
            ("password: \"go-keyring-base64:eyJ0b2tlbiI6e319\"\n", Data("go-keyring-base64:eyJ0b2tlbiI6e319".utf8)),
            ("password: \"deadbeef01234567\"\n", Data("deadbeef01234567".utf8)),
            ("password: \"0x1234\"\n", Data("0x1234".utf8)),
            ("password: \"hello\"world\"\n", Data("hello\"world".utf8)),
            ("password: 0x0001FF800A0D  \"\\000\\001\\377\\200\\012\\015\"\n", Data([0x00, 0x01, 0xff, 0x80, 0x0a, 0x0d])),
            ("password: 0xE4B8ADE69687F09FA7AA \n", Data("中文🧪".utf8)),
            ("password: 0x616263\n", Data("abc".utf8))
        ]

        for (stderr, expected) in cases {
            var invocations: [Invocation] = []
            let item = SystemKeychainItem(service: "gemini", account: "antigravity") { args, input in
                invocations.append(Invocation(arguments: args, input: input))
                return .init(status: 0, stderr: Data(stderr.utf8))
            }

            XCTAssertEqual(try item.read(), expected)
            XCTAssertEqual(invocations.count, 1)
            XCTAssertEqual(invocations[0].arguments, ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-g"])
            XCTAssertNil(invocations[0].input)
        }
    }

    func testWriteDeletesThenAddsViaInteractiveStdinWithoutSecretsInArgv() throws {
        let asciiCredential = Data("go-keyring-base64:eyJhY2Nlc3MiOiJ0b2tlbiJ9".utf8)
        let binaryCredential = Data([0x00, 0x01, 0x0a, 0xff, 0x22, 0x5c])
        let samples: [(data: Data, expectedFlagPrefix: String)] = [
            (asciiCredential, "-w \"go-keyring-base64:eyJhY2Nlc3MiOiJ0b2tlbiJ9\""),
            (Data(), "-w \"\""),
            (binaryCredential, "-X 00010aff225c")
        ]

        for sample in samples {
            var invocations: [Invocation] = []
            let item = SystemKeychainItem(service: "gemini", account: "antigravity") { args, input in
                invocations.append(Invocation(arguments: args, input: input))
                return .init(status: invocations.count == 1 ? 44 : 0, stderr: Data())
            }

            try item.write(sample.data)

            XCTAssertEqual(invocations.count, 2)
            XCTAssertEqual(invocations[0].arguments, ["delete-generic-password", "-s", "gemini", "-a", "antigravity"])
            XCTAssertNil(invocations[0].input)
            XCTAssertEqual(invocations[1].arguments, ["-i"])
            let stdinText = try XCTUnwrap(invocations[1].input.flatMap { String(data: $0, encoding: .utf8) })
            XCTAssertEqual(
                stdinText,
                "add-generic-password -U -s \"gemini\" -a \"antigravity\" \(sample.expectedFlagPrefix)\n"
            )
            // Credentials never appear in argv.
            for call in invocations {
                let joined = call.arguments.joined(separator: " ")
                XCTAssertFalse(joined.contains("eyJhY2Nlc3Mi"))
                XCTAssertFalse(joined.contains("00010aff225c"))
            }
        }
    }

    func testMissingReadAndDeleteSucceedAndDeleteFailureAbortsWrite() throws {
        var readCalls = 0
        let missingItem = SystemKeychainItem(service: "gemini", account: "antigravity") { _, _ in
            readCalls += 1
            return .init(status: 44, stderr: Data("security: SecKeychainSearchCopyNext: not found\n".utf8))
        }

        XCTAssertNil(try missingItem.read())
        try missingItem.write(nil)
        XCTAssertEqual(readCalls, 2)

        var writeCalls = 0
        let deniedDeleteItem = SystemKeychainItem(service: "gemini", account: "antigravity") { _, _ in
            writeCalls += 1
            return .init(status: 128, stderr: Data("delete-generic-password: returned -128\n".utf8))
        }
        XCTAssertThrowsError(try deniedDeleteItem.write(Data("secret".utf8))) { error in
            XCTAssertTrue(error.localizedDescription.contains(String(errSecUserCanceled)))
        }
        // Must not call add after a non-44 delete failure.
        XCTAssertEqual(writeCalls, 1)
    }

    func testExitCodesAndReturnedStatusMapToKeychainErrors() throws {
        let cases: [(exitCode: Int32, stderr: String, expectedStatus: OSStatus)] = [
            (128, "", errSecUserCanceled),
            (51, "", errSecAuthFailed),
            (36, "", errSecInteractionNotAllowed),
            (206, "", errSecParam),
            (1, "add-generic-password: returned -25308\n", errSecInteractionNotAllowed),
            (1, "add-generic-password: returned -128\n", errSecUserCanceled)
        ]

        for entry in cases {
            let item = SystemKeychainItem(service: "gemini", account: "antigravity") { _, _ in
                .init(status: entry.exitCode, stderr: Data(entry.stderr.utf8))
            }
            XCTAssertThrowsError(try item.read()) { error in
                XCTAssertTrue(
                    error.localizedDescription.contains(String(entry.expectedStatus)),
                    "Expected \(entry.expectedStatus) in \(error.localizedDescription)"
                )
            }
        }
    }

    func testOversizedWriteAndInvalidIdentifiersFailBeforeRunningCommand() throws {
        var calls = 0
        let item = SystemKeychainItem(service: "gemini", account: "antigravity") { _, _ in
            calls += 1
            return .init(status: 0, stderr: Data())
        }

        // Larger than security -i's 4096-byte line buffer.
        XCTAssertThrowsError(try item.write(Data(repeating: 0x41, count: 4096)))
        XCTAssertThrowsError(try item.write(Data(repeating: 0xff, count: 2100)))
        XCTAssertThrowsError(try item.write(Data(repeating: 0x41, count: CredentialSnapshot.maximumItemSize + 1)))
        XCTAssertEqual(calls, 0)

        let newlineService = SystemKeychainItem(service: "bad\nservice", account: "acct") { _, _ in
            calls += 1
            return .init(status: 0, stderr: Data())
        }
        XCTAssertThrowsError(try newlineService.write(Data("ok".utf8)))
        XCTAssertEqual(calls, 0)

        let nulAccount = SystemKeychainItem(service: "svc", account: "bad\0acct") { _, _ in
            calls += 1
            return .init(status: 0, stderr: Data())
        }
        XCTAssertThrowsError(try nulAccount.read())
        XCTAssertThrowsError(try nulAccount.write(nil))
        XCTAssertEqual(calls, 0)
    }

    func testMalformedStderrOutputsAreRejected() throws {
        let malformed = [
            "",
            "no password line here\n",
            "password: unquoted\n",
            "password: \"\n",
            "password: 0x\n",
            "password: 0x1\n",
            "password: 0xZZ\n",
            "password: \"a\"\npassword: \"b\"\n",
            "password: \"" + String(repeating: "a", count: CredentialSnapshot.maximumItemSize + 1) + "\"\n"
        ]

        for output in malformed {
            let item = SystemKeychainItem(service: "gemini", account: "antigravity") { _, _ in
                .init(status: 0, stderr: Data(output.utf8))
            }
            XCTAssertThrowsError(try item.read(), "Should reject: \(output.prefix(40))")
        }
    }

    func testIsolatedKeychainRoundTripsAllPayloadsAndHealsLegacyACL() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-switcher-kc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychainURL = directory.appendingPathComponent("test.keychain-db")
        let password = UUID().uuidString

        defer {
            _ = try? Self.runSecurity(["delete-keychain", keychainURL.path])
            try? FileManager.default.removeItem(at: directory)
        }

        XCTAssertEqual(try Self.runSecurity(["create-keychain", "-p", password, keychainURL.path]).status, 0)
        XCTAssertEqual(try Self.runSecurity(["unlock-keychain", "-p", password, keychainURL.path]).status, 0)

        let service = "synthetic-gemini"
        let account = "synthetic-antigravity"
        let item = SystemKeychainItem(
            service: service,
            account: account,
            keychainPath: keychainURL.path,
            runCommand: SystemKeychainItem.execute
        )

        // 1. Missing item returns nil and delete is idempotent.
        XCTAssertNil(try item.read())
        try item.write(nil)

        // 2. Round-trip realistic Antigravity credentials, special ASCII, empty, and binary data.
        let samples: [Data] = [
            Data(),
            Data("go-keyring-base64:".utf8) + Data(repeating: UInt8(ascii: "A"), count: 3500),
            Data(#"{"token":{"access_token":"a\"b\\c'd $e `f #g;h|i","refresh_token":"r1"},"id_token_email":"u@example.com"}"#.utf8),
            Data("deadbeef01234567".utf8),
            Data("0x1234".utf8),
            Data("\"".utf8),
            Data("中文凭据 🧪\r\n".utf8),
            Data((0...255).map { UInt8($0) })
        ]
        for sample in samples {
            try item.write(sample)
            XCTAssertEqual(try item.read(), sample, "Failed round-trip for \(sample.count)-byte sample")
        }

        // 3. Simulate a legacy item whose ACL trusts another binary (/usr/bin/true, not /usr/bin/security).
        try item.write(nil)
        XCTAssertEqual(
            try Self.runSecurity([
                "add-generic-password", "-s", service, "-a", account,
                "-w", "legacy-token", "-T", "/usr/bin/true", keychainURL.path
            ]).status,
            0
        )
        let beforeDump = try Self.runSecurity(["dump-keychain", "-a", keychainURL.path])
        XCTAssertEqual(beforeDump.status, 0)
        let beforeACL = String(decoding: beforeDump.stdout, as: UTF8.self)
        XCTAssertTrue(beforeACL.contains("/usr/bin/true"))
        XCTAssertFalse(beforeACL.contains("/usr/bin/security"))

        // Writing through SystemKeychainItem must heal the ACL to /usr/bin/security.
        let healedToken = "go-keyring-base64:eyJ0b2tlbiI6eyJhY2Nlc3NfdG9rZW4iOiJoZWFsZWQifX0="
        try item.write(Data(healedToken.utf8))
        let afterDump = try Self.runSecurity(["dump-keychain", "-a", keychainURL.path])
        XCTAssertEqual(afterDump.status, 0)
        let afterACL = String(decoding: afterDump.stdout, as: UTF8.self)
        XCTAssertTrue(afterACL.contains("/usr/bin/security"))
        XCTAssertFalse(afterACL.contains("/usr/bin/true"))

        // 4. Antigravity's /usr/bin/security find-generic-password -w reads exact bytes immediately.
        let agyRead = try Self.runSecurity(["find-generic-password", "-s", service, "-a", account, "-w", keychainURL.path])
        XCTAssertEqual(agyRead.status, 0)
        XCTAssertEqual(agyRead.stdout, Data((healedToken + "\n").utf8))

        // 5. Antigravity refreshing the token via `security -i` is readable by SystemKeychainItem immediately.
        let refreshedToken = "go-keyring-base64:eyJ0b2tlbiI6eyJhY2Nlc3NfdG9rZW4iOiJyZWZyZXNoZWQifX0="
        let agyWrite = try Self.runSecurity(
            ["-i"],
            input: Data("add-generic-password -U -s \"\(service)\" -a \"\(account)\" -w \"\(refreshedToken)\" \"\(keychainURL.path)\"\n".utf8)
        )
        XCTAssertEqual(agyWrite.status, 0)
        XCTAssertEqual(try item.read(), Data(refreshedToken.utf8))

        // 6. Oversized write fails before mutating the existing credential.
        XCTAssertThrowsError(try item.write(Data(repeating: 0x42, count: 4096)))
        XCTAssertEqual(try item.read(), Data(refreshedToken.utf8))

        // 7. Special service/account names round-trip cleanly.
        let specialItem = SystemKeychainItem(
            service: #"svc-账户-"q"\end"#,
            account: "acct-🧪-'q' space",
            keychainPath: keychainURL.path,
            runCommand: SystemKeychainItem.execute
        )
        try specialItem.write(Data("special-ok".utf8))
        XCTAssertEqual(try specialItem.read(), Data("special-ok".utf8))
        try specialItem.write(nil)
        XCTAssertNil(try specialItem.read())

        // 8. Delete removes the main item cleanly.
        try item.write(nil)
        XCTAssertNil(try item.read())
    }

    private struct RawOutput {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private static func runSecurity(_ arguments: [String], input: Data? = nil) throws -> RawOutput {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = input == nil ? nil : Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardInput = stdin ?? FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        if let stdin, let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        let outData = try stdout.fileHandleForReading.readToEnd() ?? Data()
        let errData = try stderr.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return RawOutput(status: process.terminationStatus, stdout: outData, stderr: errData)
    }
}
#endif
