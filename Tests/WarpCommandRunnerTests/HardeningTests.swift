import XCTest
import Foundation
import Logging
import MCP
@testable import WarpCommandRunner
@testable import WCRIdentity

final class SSHHardeningTests: XCTestCase {

    private let logger = Logger(label: "test.ssh-hardening")

    func testBuildSSHArgumentsUsesEndOfOptionsAndLoginFlag() throws {
        let args = try buildSSHArguments(
            host: "example.com",
            username: "alice",
            command: "uptime",
            port: 2222,
            identityFile: nil,
            timeout: 15,
            verifyIdentityFileExists: false
        )
        XCTAssertTrue(args.contains("-l"))
        XCTAssertTrue(args.contains("--"))
        XCTAssertFalse(args.contains("alice@example.com"))
        let suffix = Array(args.suffix(5))
        XCTAssertEqual(suffix, ["-l", "alice", "--", "example.com", "uptime"])
        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
        XCTAssertTrue(args.contains("ConnectTimeout=15"))
    }

    func testBuildSSHArgumentsRejectsHostAndUsernameInjection() {
        for badUser in ["", "-oProxyCommand=id", "-l", "alice bob", "alice\nbob", "alice\tbob", "alice\u{7F}"] {
            XCTAssertThrowsError(
                try buildSSHArguments(host: "example.com", username: badUser, command: "ls", verifyIdentityFileExists: false),
                "Expected invalid username for \(badUser.debugDescription)"
            )
        }
        for badHost in ["", "-oProxyCommand=id", "evil@victim", "host name", "host\nname", "host\rname", "host\u{00}"] {
            XCTAssertThrowsError(
                try buildSSHArguments(host: badHost, username: "alice", command: "ls", verifyIdentityFileExists: false),
                "Expected invalid host for \(badHost.debugDescription)"
            )
        }
        for badPort in [0, -1, 65536] {
            XCTAssertThrowsError(
                try buildSSHArguments(host: "example.com", username: "alice", command: "ls", port: badPort, verifyIdentityFileExists: false),
                "Expected invalid port \(badPort)"
            )
        }
    }

    func testBuildRemoteSSHCommandQuotesDefaultDirectory() throws {
        XCTAssertEqual(try buildRemoteSSHCommand(command: "ls", defaultDirectory: nil), "ls")
        XCTAssertEqual(try buildRemoteSSHCommand(command: "ls", defaultDirectory: ""), "ls")
        XCTAssertEqual(try buildRemoteSSHCommand(command: "ls", defaultDirectory: "~"), "cd -- ~ && ls")
        XCTAssertEqual(
            try buildRemoteSSHCommand(command: "ls", defaultDirectory: "~/my app"),
            "cd -- ~/'my app' && ls"
        )
        XCTAssertEqual(
            try buildRemoteSSHCommand(command: "ls", defaultDirectory: "/var/www/my app"),
            "cd -- '/var/www/my app' && ls"
        )
        XCTAssertEqual(
            try buildRemoteSSHCommand(command: "ls", defaultDirectory: "-P"),
            "cd -- '-P' && ls"
        )
        XCTAssertThrowsError(
            try buildRemoteSSHCommand(command: "ls", defaultDirectory: "/tmp/a\u{00}b")
        )
    }

    func testQuotedDefaultDirectoryPreventsShellInjectionInRealBash() async throws {
        let hostileDirs = [
            "/tmp; echo INJECTED",
            "/tmp' && echo INJECTED && echo '",
            "$(echo INJECTED)",
            "`echo INJECTED`",
        ]
        for dir in hostileDirs {
            let cmd = try buildRemoteSSHCommand(command: "echo SAFE", defaultDirectory: dir)
            let result = try await runProcess(executablePath: "/bin/bash", arguments: ["-c", cmd], timeout: 10)
            XCTAssertFalse(
                result.stdout.contains("INJECTED"),
                "Hostile defaultDirectory executed payload for \(dir): stdout=\(result.stdout)"
            )
            XCTAssertNotEqual(result.exitCode, 0)
        }
    }

    func testSaveSSHProfileRejectsHostileHostAndUsername() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-ssh-sec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SSHProfileStore(profilesURL: dir.appendingPathComponent("ssh_profiles.json"))

        let badUser = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("bad-user"),
                    "host": .string("example.com"),
                    "username": .string("-oProxyCommand=id"),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(badUser.isError, true)

        let badHost = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("bad-host"),
                    "host": .string("evil@victim"),
                    "username": .string("alice"),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(badHost.isError, true)
    }

    func testSaveSSHProfileParsesNumericAndStringPortsAndValidatesRange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-ssh-port-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("ssh_profiles.json")
        let store = SSHProfileStore(profilesURL: storeURL)

        // Integer port persists and survives reload from disk
        let savedInt = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("int-port"),
                    "host": .string("example.com"),
                    "username": .string("alice"),
                    "port": .int(2222),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(savedInt.isError, false)
        let reloaded = SSHProfileStore(profilesURL: storeURL)
        let reloadedProfile = await reloaded.getByName("int-port")
        XCTAssertEqual(reloadedProfile?.port, 2222)

        // Double and string ports
        let savedDouble = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("double-port"),
                    "host": .string("example.com"),
                    "username": .string("alice"),
                    "port": .double(2200.0),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(savedDouble.isError, false)
        let doubleProfile = await store.getByName("double-port")
        XCTAssertEqual(doubleProfile?.port, 2200)

        let savedString = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("string-port"),
                    "host": .string("example.com"),
                    "username": .string("alice"),
                    "port": .string("2201"),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(savedString.isError, false)
        let stringProfile = await store.getByName("string-port")
        XCTAssertEqual(stringProfile?.port, 2201)

        // Updating an existing profile with a numeric port
        let updatedInt = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("int-port"),
                    "host": .string("example.com"),
                    "username": .string("alice"),
                    "port": .int(2223),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(updatedInt.isError, false)
        let updatedProfile = await store.getByName("int-port")
        XCTAssertEqual(updatedProfile?.port, 2223)

        // Omitting port defaults to 22
        let defaultPort = await handleSaveSSHProfile(
            params: CallTool.Parameters(
                name: "save_ssh_profile",
                arguments: [
                    "name": .string("default-port"),
                    "host": .string("example.com"),
                    "username": .string("alice"),
                ]
            ),
            logger: logger,
            store: store
        )
        XCTAssertEqual(defaultPort.isError, false)
        let defaultProfile = await store.getByName("default-port")
        XCTAssertEqual(defaultProfile?.port, 22)

        // Out-of-range and non-numeric ports fail explicitly
        let badPorts: [Value] = [.int(0), .int(-1), .int(65536), .string("abc"), .bool(true)]
        for badPort in badPorts {
            let res = await handleSaveSSHProfile(
                params: CallTool.Parameters(
                    name: "save_ssh_profile",
                    arguments: [
                        "name": .string("bad-port"),
                        "host": .string("example.com"),
                        "username": .string("alice"),
                        "port": badPort,
                    ]
                ),
                logger: logger,
                store: store
            )
            XCTAssertEqual(res.isError, true, "Expected invalid port error for \(badPort)")

            let execRes = await handleSSHExecute(
                params: CallTool.Parameters(
                    name: "ssh_execute",
                    arguments: [
                        "host": .string("example.com"),
                        "username": .string("alice"),
                        "command": .string("uptime"),
                        "port": badPort,
                    ]
                ),
                logger: logger,
                config: .default,
                store: store
            )
            XCTAssertEqual(execRes.isError, true, "Expected ssh_execute invalid port error for \(badPort)")
        }
    }
}

final class SecureFileIOTests: XCTestCase {

    func testWriteAtomicallyOwnerOnlyCreatesAndOverwritesWith0600AndNoLeftoverTemp() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-secio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("oauth-store.json")
        try SecureFileIO.writeAtomicallyOwnerOnly(Data("{\"first\":1}".utf8), to: target)

        let firstAttrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((firstAttrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "{\"first\":1}")

        // Atomic overwrite retains 0600 and new content
        try SecureFileIO.writeAtomicallyOwnerOnly(Data("{\"second\":2}".utf8), to: target)
        let secondAttrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((secondAttrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "{\"second\":2}")

        // No leftover temp sibling files
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(entries, ["oauth-store.json"])
    }

    func testWriteAtomicallyOwnerOnlyReplacesSymlinkWithoutModifyingTarget() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-secio-sym-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let victim = dir.appendingPathComponent("victim.txt")
        try "original".write(to: victim, atomically: true, encoding: .utf8)

        let link = dir.appendingPathComponent("store.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)

        try SecureFileIO.writeAtomicallyOwnerOnly(Data("replacement".utf8), to: link)

        // Victim file must be untouched
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "original")
        // Destination path must now be a regular 0600 file containing replacement data
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual((attrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "replacement")
    }

    func testOAuthServiceUsesSecureFileIOAtomically() throws {
        let src = try RemoteHTTPBindPinTests.loadPinnedSource("Sources/WarpCommandRunner/Remote/OAuthService.swift")
        XCTAssertTrue(src.contains("SecureFileIO.writeAtomicallyOwnerOnly"))
        XCTAssertFalse(src.contains("data.write(to: storeURL"))
        XCTAssertFalse(src.contains("setAttributes([.posixPermissions: 0o600]"))
    }
}

final class FileWatcherParsingTests: XCTestCase {

    func testParseFileWatchRuleAcceptsNumericAndStringDebounceAndDefaultsToTwo() throws {
        let dbl = try parseFileWatchRule(from: [
            "path": .string("/tmp"),
            "command": .string("swift test"),
            "debounce_seconds": .double(0.5),
        ]).get()
        XCTAssertEqual(dbl.debounceSeconds, 0.5)

        let intVal = try parseFileWatchRule(from: [
            "path": .string("/tmp"),
            "command": .string("swift test"),
            "debounce_seconds": .int(5),
        ]).get()
        XCTAssertEqual(intVal.debounceSeconds, 5.0)

        let strVal = try parseFileWatchRule(from: [
            "path": .string("/tmp"),
            "command": .string("swift test"),
            "debounce_seconds": .string("1.25"),
        ]).get()
        XCTAssertEqual(strVal.debounceSeconds, 1.25)

        let defaultVal = try parseFileWatchRule(from: [
            "path": .string("/tmp"),
            "command": .string("swift test"),
        ]).get()
        XCTAssertEqual(defaultVal.debounceSeconds, 2.0)
    }

    func testParseFileWatchRuleRejectsNegativeAndNonNumericDebounce() {
        for bad: Value in [.double(-1.0), .int(-3), .string("abc"), .bool(true)] {
            let result = parseFileWatchRule(from: [
                "path": .string("/tmp"),
                "command": .string("swift test"),
                "debounce_seconds": bad,
            ])
            if case .success = result {
                XCTFail("Expected invalid debounce_seconds failure for \(bad)")
            }
        }
    }

    #if os(macOS)
    func testHandleAddFileWatchHonoursNumericDebounce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = Logger(label: "test.watch")
        let res = await handleAddFileWatch(
            params: CallTool.Parameters(
                name: "add_file_watch",
                arguments: [
                    "path": .string(dir.path),
                    "command": .string("echo hi"),
                    "debounce_seconds": .double(0.75),
                ]
            ),
            logger: logger
        )
        XCTAssertEqual(res.isError, false)
        if case .text(let body, _, _)? = res.content.first {
            XCTAssertTrue(body.contains("Debounce: 0.75s"), body)
        }
        await FileWatcher.shared.removeAll()
    }
    #endif
}

final class WarpLaunchConfigTests: XCTestCase {

    func testRenderUsesAppIdentityVersion() {
        let profile = WorkspaceProfile(
            name: "demo",
            directory: "/tmp/demo",
            defaultCommands: ["swift test"],
            environmentVars: [:],
            terminalPreference: "Warp",
            createdAt: Date(),
            lastUsed: Date()
        )
        let yaml = WarpLaunchConfig.render(profile: profile)
        XCTAssertTrue(yaml.contains("v\(AppIdentity.version)"), yaml)
        XCTAssertFalse(yaml.contains("v6.0"), yaml)
    }

    func testYamlScalarQuotesEdgeCasesAndEscapesCRLF() {
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("normal-value"), "normal-value")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("-flag"), "\"-flag\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("---"), "\"---\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("..."), "\"...\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar(":key"), "\":key\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("key:"), "\"key:\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("a\rb"), "\"a\\rb\"")
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("a\r\nb"), "\"a\\r\\nb\"")
        XCTAssertFalse(WarpLaunchConfig.yamlScalar("a\r\nb").contains("\r"))
        XCTAssertFalse(WarpLaunchConfig.yamlScalar("a\r\nb").contains("\n"))
        XCTAssertEqual(WarpLaunchConfig.yamlScalar("a\u{00}b"), "\"a\\u0000b\"")
    }
}

final class RemoteAuditLogTests: XCTestCase {

    func testAppendCreates0600PreservesLinesAndRefusesSymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("remote-audit.log")
        RemoteAuditLog.append(tool: "execute_pipeline", allowed: true, detail: "first", to: logURL)
        let attrs1 = try FileManager.default.attributesOfItem(atPath: logURL.path)
        XCTAssertEqual((attrs1[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)

        RemoteAuditLog.append(tool: "ssh_execute", allowed: false, detail: "second", to: logURL)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: logURL.path)
        XCTAssertEqual((attrs2[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("first"))
        XCTAssertTrue(lines[1].contains("second"))

        // Refuses to follow a symlink (O_NOFOLLOW)
        let victim = dir.appendingPathComponent("victim.log")
        try "keep".write(to: victim, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        RemoteAuditLog.append(tool: "test", allowed: true, detail: "should-not-write", to: link)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep")
    }

    func testRemotePolicyUsesSecureFileIOAppendOwnerOnly() throws {
        let src = try RemoteHTTPBindPinTests.loadPinnedSource("Sources/WarpCommandRunner/Remote/RemotePolicy.swift")
        XCTAssertTrue(src.contains("SecureFileIO.appendOwnerOnly"))
        XCTAssertFalse(src.contains("line.write(to: fileURL"))
    }
}
