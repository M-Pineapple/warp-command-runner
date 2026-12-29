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
}
