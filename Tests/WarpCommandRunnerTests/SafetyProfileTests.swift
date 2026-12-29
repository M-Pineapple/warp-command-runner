import XCTest
import Foundation
import Logging
import MCP
@testable import WarpCommandRunner
@testable import WCRIdentity

final class SafetyProfileTests: XCTestCase {

    private let logger = Logger(label: "test.safety-profile")

    private func text(of result: CallTool.Result) -> String {
        guard case .text(let value, _, _)? = result.content.first else { return "" }
        return value
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Tool classification coverage

    func testToolClassificationCoversAllRegisteredToolsDisjointly() {
        let allRegistered = Set(registeredMCPTools().map(\.name))
        let ro = SafetyProfile.readOnlyToolNames
        let cmd = SafetyProfile.commandExecutionToolNames
        let mut = SafetyProfile.mutatingToolNames

        XCTAssertEqual(allRegistered.count, 40)
        XCTAssertEqual(ro.count, 17)
        XCTAssertEqual(cmd.count, 7)
        XCTAssertEqual(mut.count, 16)
        XCTAssertTrue(ro.isDisjoint(with: cmd))
        XCTAssertTrue(ro.isDisjoint(with: mut))
        XCTAssertTrue(cmd.isDisjoint(with: mut))
        XCTAssertEqual(ro.union(cmd).union(mut), allRegistered)
    }

    // MARK: - Built-in read-only profile

    func testReadOnlyProfileAllowsInspectionCommands() {
        var config = Configuration.default
        config.activeSafetyProfile = .readOnly

        let allowed = [
            "git status",
            "git log -n 5",
            "git diff",
            "git branch --show-current",
            "ls -la",
            "rg \"foo\" Sources/",
            "swift test",
            "find . -name '*.swift'",
            "cd \"/tmp\" && git status",
            "rg foo | sort | head -n 5",
            "git status 2>&1",
            "ls 2>/dev/null",
        ]
        for cmd in allowed {
            XCTAssertNil(config.commandDenialReason(cmd), "Expected allowed under read-only: \(cmd)")
        }
    }

    func testReadOnlyProfileBlocksMutationsAndShellHazards() {
        var config = Configuration.default
        config.activeSafetyProfile = .readOnly

        let blocked = [
            "rm -rf ./build",
            "touch x",
            "git push",
            "git commit -m x",
            "git branch -D x",
            "git -c core.pager=sh log",
            "git diff --output=x",
            "find . -delete",
            "find . -exec rm {} +",
            "rg --pre=sh x",
            "sort -o x",
            "env rm x",
            "echo x > out.txt",
            "echo x >> out.txt",
            "echo $(rm x)",
            "echo \"$(rm x)\"",
            "echo `rm x`",
            "cat <(rm x)",
            "ls; rm x",
            "ls && touch x",
            "ls 'unclosed",
        ]
        for cmd in blocked {
            XCTAssertNotNil(config.commandDenialReason(cmd), "Expected blocked under read-only: \(cmd)")
        }
    }

    func testStandardProfilePreservesDefaultBehavior() {
        var config = Configuration.default
        config.activeSafetyProfile = .standard

        XCTAssertTrue(config.isCommandBlocked("rm -rf /"))
        XCTAssertFalse(config.isCommandBlocked("rm -rf ./build"))
        XCTAssertFalse(config.isCommandBlocked("ls -la"))
    }

    func testSecurityAllowedCommandsWorksUnderStandardAndIgnoresSyntheticCdPrefix() async throws {
        var config = Configuration.default
        config.activeSafetyProfile = .standard
        config.security.allowedCommands = ["echo"]

        let tmp = try makeTempDir("wcr-allow-cd")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let ok = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: [
                    "command": .string("echo allowed-ok"),
                    "working_directory": .string(tmp.path),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(ok.isError, false, text(of: ok))
        if let id = extractCommandId(from: text(of: ok)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }

        let denied = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: [
                    "command": .string("ls -la"),
                    "working_directory": .string(tmp.path),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(denied.isError, true)
        XCTAssertTrue(text(of: denied).contains("not in allowlist"), text(of: denied))
    }

    // MARK: - Custom JSON profiles

    func testCustomProfileExtendsReadOnlyAndDenylistOverridesAllowlist() throws {
        let dir = try makeTempDir("wcr-profiles")
        defer { try? FileManager.default.removeItem(at: dir) }

        let customJSON = """
        {
          "description": "Custom CI inspection profile",
          "extends": "read-only",
          "allowedCommands": ["custom-inspect"],
          "allowedPatterns": ["^make check$"],
          "deniedCommands": ["git show"],
          "deniedPatterns": [".*secret.*"],
          "deniedTools": ["ssh_execute"]
        }
        """
        try customJSON.write(to: dir.appendingPathComponent("ci-ro.json"), atomically: true, encoding: .utf8)

        let profile = try SafetyProfile.resolve(name: "ci-ro", profilesDirectory: dir)
        XCTAssertEqual(profile.name, "ci-ro")
        XCTAssertTrue(profile.readOnly)
        XCTAssertNil(profile.evaluateCommand("custom-inspect --json", security: .init()))
        XCTAssertNil(profile.evaluateCommand("make check", security: .init()))
        XCTAssertNotNil(profile.evaluateCommand("git show HEAD", security: .init()))
        XCTAssertNotNil(profile.evaluateCommand("cat my_secret.txt", security: .init()))
        XCTAssertNotNil(profile.toolDenialReason(for: "ssh_execute"))
    }

    func testStandaloneCustomProfileWithAllowedTools() throws {
        let dir = try makeTempDir("wcr-profiles-standalone")
        defer { try? FileManager.default.removeItem(at: dir) }

        let customJSON = """
        {
          "readOnly": false,
          "allowedCommands": ["echo"],
          "allowedTools": ["execute_command", "self_check"]
        }
        """
        try customJSON.write(to: dir.appendingPathComponent("narrow.json"), atomically: true, encoding: .utf8)

        let profile = try SafetyProfile.resolve(name: "narrow", profilesDirectory: dir)
        XCTAssertNil(profile.evaluateCommand("echo ok", security: .init()))
        XCTAssertNotNil(profile.evaluateCommand("ls", security: .init()))
        XCTAssertNil(profile.toolDenialReason(for: "execute_command"))
        XCTAssertNil(profile.toolDenialReason(for: "self_check"))
        XCTAssertNotNil(profile.toolDenialReason(for: "list_templates"))
    }

    func testInvalidProfileNamesJSONAndRegexesRejected() throws {
        let dir = try makeTempDir("wcr-profiles-bad")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertThrowsError(try SafetyProfile.resolve(name: "../evil", profilesDirectory: dir))
        XCTAssertThrowsError(try SafetyProfile.resolve(name: "a/b", profilesDirectory: dir))
        XCTAssertThrowsError(try SafetyProfile.resolve(name: "missing", profilesDirectory: dir))

        try "{not json".write(to: dir.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try SafetyProfile.resolve(name: "broken", profilesDirectory: dir))

        try "{\"deniedPatterns\":[\"[unclosed\"]}".write(
            to: dir.appendingPathComponent("badregex.json"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertThrowsError(try SafetyProfile.resolve(name: "badregex", profilesDirectory: dir))
    }

    // MARK: - Precedence, legacy decoding, fail-closed

    func testSafetyProfilePrecedenceAndFailClosed() throws {
        var config = Configuration.default
        config.security.profile = "read-only"

        XCTAssertEqual(try config.resolveSafetyProfile(argument: nil, environment: [:]).name, "read-only")
        XCTAssertEqual(
            try config.resolveSafetyProfile(argument: nil, environment: ["WCR_PROFILE": "standard"]).name,
            "standard"
        )
        XCTAssertEqual(
            try config.resolveSafetyProfile(argument: "read-only", environment: ["WCR_PROFILE": "standard"]).name,
            "read-only"
        )

        var badConfig = Configuration.default
        badConfig.security.profile = "nonexistent-profile-xyz"
        let reason = badConfig.commandDenialReason("ls")
        XCTAssertNotNil(reason)
        XCTAssertTrue(badConfig.isCommandBlocked("ls"))
    }

    func testLegacyConfigJSONWithoutProfileOrAllowedPatternsDecodesToDefaults() throws {
        let legacyJSON = #"{"security":{"blockedCommands":["badcmd"],"maxCommandLength":500}}"#
        let decoded = try JSONDecoder().decode(Configuration.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.security.profile, "standard")
        XCTAssertEqual(decoded.security.allowedPatterns, [])
        XCTAssertEqual(decoded.security.blockedCommands, ["badcmd"])
        XCTAssertEqual(decoded.security.maxCommandLength, 500)
    }

    // MARK: - MCP tool annotations

    func testMCPToolAnnotationsReflectActiveProfile() throws {
        let standardTools = registeredMCPTools(safetyProfile: .standard)
        let readOnlyTools = registeredMCPTools(safetyProfile: .readOnly)

        XCTAssertEqual(standardTools.count, 40)
        XCTAssertEqual(readOnlyTools.count, 40)

        for tool in standardTools {
            XCTAssertFalse(tool.annotations.isEmpty, "Missing annotations for \(tool.name)")
        }
        for tool in readOnlyTools {
            XCTAssertFalse(tool.annotations.isEmpty, "Missing annotations for \(tool.name)")
        }

        for name in ["execute_command", "execute_pipeline", "ssh_execute"] {
            let std = try XCTUnwrap(standardTools.first { $0.name == name })
            XCTAssertEqual(std.annotations.readOnlyHint, false, name)
            XCTAssertEqual(std.annotations.destructiveHint, true, name)

            let ro = try XCTUnwrap(readOnlyTools.first { $0.name == name })
            XCTAssertEqual(ro.annotations.readOnlyHint, true, name)
            XCTAssertEqual(ro.annotations.destructiveHint, false, name)
        }

        let suggest = try XCTUnwrap(readOnlyTools.first { $0.name == "suggest_command" })
        XCTAssertEqual(suggest.annotations.readOnlyHint, true)
        XCTAssertEqual(suggest.annotations.destructiveHint, false)
    }

    // MARK: - End-to-end handler checks under read-only profile

    func testHandlersReturnClearRefusalReasonsUnderReadOnlyProfile() async throws {
        let isolatedHome = try makeTempDir("wcr-ro-home")
        let previousHome = ProcessInfo.processInfo.environment["WCR_HOME"]
        setenv("WCR_HOME", isolatedHome.path, 1)
        defer {
            if let previousHome {
                setenv("WCR_HOME", previousHome, 1)
            } else {
                unsetenv("WCR_HOME")
            }
            try? FileManager.default.removeItem(at: isolatedHome)
        }

        var config = Configuration.default
        config.activeSafetyProfile = .readOnly

        let exec = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("touch should-not-run"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(exec.isError, true)
        XCTAssertTrue(text(of: exec).contains("read-only"), text(of: exec))

        let pipeline = try await handleExecutePipeline(
            params: CallTool.Parameters(
                name: "execute_pipeline",
                arguments: ["steps": .array([.object(["command": .string("touch should-not-run")])])]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(pipeline.isError, true)
        XCTAssertTrue(text(of: pipeline).contains("read-only"), text(of: pipeline))

        let stream = try await handleExecuteWithStreaming(
            params: CallTool.Parameters(
                name: "execute_with_streaming",
                arguments: ["command": .string("touch should-not-run"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(stream.isError, true)
        XCTAssertTrue(text(of: stream).contains("read-only"), text(of: stream))

        let parsed = try await handleExecuteAndParse(
            params: CallTool.Parameters(
                name: "execute_and_parse",
                arguments: ["command": .string("touch should-not-run")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(parsed.isError, true)
        XCTAssertTrue(text(of: parsed).contains("read-only"), text(of: parsed))

        let sshDir = try makeTempDir("wcr-ssh-ro")
        defer { try? FileManager.default.removeItem(at: sshDir) }
        let sshStore = SSHProfileStore(profilesURL: sshDir.appendingPathComponent("ssh_profiles.json"))
        let ssh = await handleSSHExecute(
            params: CallTool.Parameters(
                name: "ssh_execute",
                arguments: [
                    "host": .string("example.com"),
                    "username": .string("alice"),
                    "command": .string("touch should-not-run"),
                ]
            ),
            logger: logger,
            config: config,
            store: sshStore
        )
        XCTAssertEqual(ssh.isError, true)
        XCTAssertTrue(text(of: ssh).contains("read-only"), text(of: ssh))

        let check = await handleSelfCheck(
            params: CallTool.Parameters(name: "self_check", arguments: [:]),
            logger: logger,
            config: config
        )
        XCTAssertTrue(text(of: check).contains("Safety Profile"), text(of: check))
        XCTAssertTrue(text(of: check).contains("read-only"), text(of: check))
    }
}
