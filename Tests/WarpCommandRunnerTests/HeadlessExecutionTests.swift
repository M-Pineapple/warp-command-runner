import XCTest
import Foundation
import Logging
import MCP
@testable import WarpCommandRunner
@testable import WCRIdentity

final class HeadlessExecutionTests: XCTestCase {

    private let logger = Logger(label: "test.headless")
    private static var isolatedHome: URL!
    private static var previousWCRHome: String?
    private var previousExecutionModeEnv: String?

    override class func setUp() {
        super.setUp()
        previousWCRHome = ProcessInfo.processInfo.environment["WCR_HOME"]
        isolatedHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("wcr-headless-home-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
        setenv("WCR_HOME", isolatedHome.path, 1)
    }

    override class func tearDown() {
        if let prev = previousWCRHome {
            setenv("WCR_HOME", prev, 1)
        } else {
            unsetenv("WCR_HOME")
        }
        if let dir = isolatedHome {
            try? FileManager.default.removeItem(at: dir)
        }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        previousExecutionModeEnv = ProcessInfo.processInfo.environment["WCR_EXECUTION_MODE"]
        unsetenv("WCR_EXECUTION_MODE")
    }

    override func tearDown() {
        if let prevMode = previousExecutionModeEnv {
            setenv("WCR_EXECUTION_MODE", prevMode, 1)
        } else {
            unsetenv("WCR_EXECUTION_MODE")
        }
        super.tearDown()
    }

    private func text(of result: CallTool.Result) -> String {
        guard case .text(let value, _, _)? = result.content.first else { return "" }
        return value
    }

    // MARK: - Execution mode config & precedence

    func testExecutionModeParseAcceptsAliasesAndRejectsUnknown() {
        XCTAssertEqual(ExecutionMode.parse("headless"), .headless)
        XCTAssertEqual(ExecutionMode.parse("DIRECT"), .headless)
        XCTAssertEqual(ExecutionMode.parse("pty"), .headless)
        XCTAssertEqual(ExecutionMode.parse("terminal"), .terminal)
        XCTAssertEqual(ExecutionMode.parse("warp"), .terminal)
        XCTAssertEqual(ExecutionMode.parse("keystroke"), .terminal)
        XCTAssertNil(ExecutionMode.parse("bogus"))
    }

    func testLegacyTerminalConfigJSONWithoutExecutionModeDefaultsToHeadless() throws {
        let legacyJSON = #"{"terminal":{"preferred":"Warp","fallbackOrder":["Warp","Terminal"],"customPaths":{}}}"#
        let decoded = try JSONDecoder().decode(Configuration.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.terminal.preferred, "Warp")
        XCTAssertEqual(decoded.terminal.executionMode, "headless")
        XCTAssertEqual(try decoded.resolveExecutionMode(environment: [:]), .headless)
    }

    func testResolveExecutionModePrecedenceAndInvalidConfigRejection() throws {
        var config = Configuration.default
        config.terminal.executionMode = "terminal"

        XCTAssertEqual(try config.resolveExecutionMode(argument: nil, environment: [:]), .terminal)
        XCTAssertEqual(
            try config.resolveExecutionMode(argument: nil, environment: ["WCR_EXECUTION_MODE": "headless"]),
            .headless
        )
        XCTAssertEqual(
            try config.resolveExecutionMode(argument: "warp", environment: ["WCR_EXECUTION_MODE": "headless"]),
            .terminal
        )
        XCTAssertThrowsError(
            try config.resolveExecutionMode(argument: "invalid-mode", environment: [:])
        )
        XCTAssertThrowsError(
            try config.resolveExecutionMode(argument: nil, environment: ["WCR_EXECUTION_MODE": "invalid-env"])
        )
        config.terminal.executionMode = "terminl"
        XCTAssertThrowsError(
            try config.resolveExecutionMode(argument: nil, environment: [:])
        )
    }

    // MARK: - Zero-TCC headless execute_command

    func testHeadlessExecuteCommandCapturesStdoutStderrAndGetCommandOutput() async throws {
        let config = Configuration.default
        let params = CallTool.Parameters(
            name: "execute_command",
            arguments: [
                "command": .string("printf 'hello-headless'; echo 'warn-line' >&2"),
                "execution_mode": .string("headless"),
            ]
        )

        let result = try await handleExecuteCommandV2NoMonitoring(params: params, logger: logger, config: config)
        XCTAssertEqual(result.isError, false)
        let body = text(of: result)
        XCTAssertTrue(body.contains("mode: headless"), body)
        XCTAssertTrue(body.contains("hello-headless"), body)
        XCTAssertTrue(body.contains("warn-line"), body)
        XCTAssertTrue(body.contains("Exit Code: 0"), body)

        let commandId = try XCTUnwrap(extractCommandId(from: body))
        defer { try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: commandId)) }

        let retrieved = await handleGetCommandOutput(
            params: CallTool.Parameters(name: "get_command_output", arguments: ["command_id": .string(commandId)]),
            logger: logger
        )
        let retrievedText = text(of: retrieved)
        XCTAssertTrue(retrievedText.contains("hello-headless"), retrievedText)
        XCTAssertTrue(retrievedText.contains("warn-line"), retrievedText)
        XCTAssertTrue(retrievedText.contains("Exit Code: 0"), retrievedText)
    }

    func testHeadlessCommandGetsDevNullStdinAndDoesNotHang() async throws {
        var config = Configuration.default
        config.output.captureTimeout = 5
        let start = Date()
        let result = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("cat"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.isError, false)
        XCTAssertLessThan(elapsed, 2.0, "cat should receive immediate EOF on /dev/null stdin")
        XCTAssertTrue(text(of: result).contains("Exit Code: 0"))
        if let id = extractCommandId(from: text(of: result)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }
    }

    func testHeadlessExecuteCommandHonoursWorkingDirectoryAndTildeAndRejectsMissingDirBeforePersist() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wcr-headless-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let config = Configuration.default
        let okParams = CallTool.Parameters(
            name: "execute_command",
            arguments: [
                "command": .string("pwd -P"),
                "working_directory": .string(tmpDir.path),
                "execution_mode": .string("headless"),
            ]
        )
        let okResult = try await handleExecuteCommandV2NoMonitoring(params: okParams, logger: logger, config: config)
        XCTAssertEqual(okResult.isError, false)
        let expectedPath = tmpDir.resolvingSymlinksInPath().path
        XCTAssertTrue(text(of: okResult).contains(expectedPath), text(of: okResult))
        if let id = extractCommandId(from: text(of: okResult)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }

        // Tilde expansion
        let tildeResult = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: [
                    "command": .string("pwd -P"),
                    "working_directory": .string("~"),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(tildeResult.isError, false)
        let homePath = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        XCTAssertTrue(text(of: tildeResult).contains(homePath), text(of: tildeResult))
        if let id = extractCommandId(from: text(of: tildeResult)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }

        // Missing working directory must fail BEFORE persisting a command record.
        let beforeCount = DatabaseManager.shared.commandCount()
        let badParams = CallTool.Parameters(
            name: "execute_command",
            arguments: [
                "command": .string("pwd"),
                "working_directory": .string(tmpDir.path + "/does-not-exist"),
                "execution_mode": .string("headless"),
            ]
        )
        let badResult = try await handleExecuteCommandV2NoMonitoring(params: badParams, logger: logger, config: config)
        XCTAssertEqual(badResult.isError, true)
        XCTAssertTrue(text(of: badResult).contains("Working directory does not exist"))
        XCTAssertEqual(DatabaseManager.shared.commandCount(), beforeCount)
    }

    func testHeadlessExecuteCommandEnforcesSecurityAndValidationPolicies() async throws {
        let config = Configuration.default

        let nonZero = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("echo fail-out; exit 7"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(nonZero.isError, false)
        XCTAssertTrue(text(of: nonZero).contains("Exit Code: 7"))
        XCTAssertTrue(text(of: nonZero).contains("fail-out"))
        if let id = extractCommandId(from: text(of: nonZero)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }

        let blocked = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("rm -rf /"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(blocked.isError, true)
        XCTAssertTrue(text(of: blocked).contains("blocked"))

        let interactive = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("vim notes.txt"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(interactive.isError, true)
        XCTAssertTrue(text(of: interactive).contains("INTERACTIVE COMMAND DETECTED"))

        let invalidMode = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("echo hi"), "execution_mode": .string("teleport")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(invalidMode.isError, true)
        XCTAssertTrue(text(of: invalidMode).contains("Invalid execution_mode"))

        let nonStringMode = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("echo hi"), "execution_mode": .int(123)]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(nonStringMode.isError, true)
        XCTAssertTrue(text(of: nonStringMode).contains("expected string"))
    }

    func testHeadlessCompoundCommandTimeoutKillsProcessGroupWithoutHangingPipe() async throws {
        var config = Configuration.default
        config.output.captureTimeout = 1

        let start = Date()
        let result = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: [
                    "command": .string("sleep 30; printf '%s%s' NEVER _RAN"),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.isError, true)
        XCTAssertLessThan(elapsed, 6.0, "Compound command timeout hung drainGroup for \(elapsed)s")
        let body = text(of: result)
        XCTAssertTrue(body.contains("timed out"), body)
        XCTAssertTrue(body.contains("Exit Code: 124"), body)
        XCTAssertFalse(body.contains("NEVER_RAN"), body)
        if let id = extractCommandId(from: body) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }
    }

    func testHeadlessAutoRetrieveReturnsImmediatelyEvenWhenCommandContainsCommandIDPattern() async throws {
        let config = Configuration.default
        let start = Date()
        let result = try await handleExecuteWithAutoRetrieveEnhanced(
            params: CallTool.Parameters(
                name: "execute_with_auto_retrieve",
                arguments: [
                    "command": .string("echo 'Command ID: DEAD-BEEF fast-auto'"),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.isError, false)
        XCTAssertTrue(text(of: result).contains("fast-auto"))
        XCTAssertLessThan(elapsed, 1.5, "Headless auto-retrieve unexpectedly waited \(elapsed)s")
        if let id = extractCommandId(from: text(of: result)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }
    }

    func testHeadlessStreamingCapturesOutputEnforcesInteractiveAndTerminatesProcessGroupOnTimeout() async throws {
        let config = Configuration.default

        let ok = try await handleExecuteWithStreaming(
            params: CallTool.Parameters(
                name: "execute_with_streaming",
                arguments: [
                    "command": .string("echo stream-line-1; echo stream-line-2"),
                    "update_interval": .int(1),
                    "max_duration": .int(10),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(ok.isError, false)
        let okBody = text(of: ok)
        XCTAssertTrue(okBody.contains("mode: headless"), okBody)
        XCTAssertTrue(okBody.contains("stream-line-1"), okBody)
        XCTAssertTrue(okBody.contains("stream-line-2"), okBody)
        XCTAssertTrue(okBody.contains("Exit Code: 0"), okBody)

        // Interactive command rejected up front in streaming mode
        let interactive = try await handleExecuteWithStreaming(
            params: CallTool.Parameters(
                name: "execute_with_streaming",
                arguments: ["command": .string("vim notes.txt"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(interactive.isError, true)
        XCTAssertTrue(text(of: interactive).contains("INTERACTIVE COMMAND DETECTED"))

        // Streaming timeout kills process group and leaves no leftover/recreated stream files
        let start = Date()
        let timedOut = try await handleExecuteWithStreaming(
            params: CallTool.Parameters(
                name: "execute_with_streaming",
                arguments: [
                    "command": .string("echo tick; sleep 30; echo never"),
                    "update_interval": .int(1),
                    "max_duration": .int(1),
                    "execution_mode": .string("headless"),
                ]
            ),
            logger: logger,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(timedOut.isError, true)
        XCTAssertLessThan(elapsed, 4.0)
        XCTAssertTrue(text(of: timedOut).contains("Exit Code: 124"), text(of: timedOut))
        try await Task.sleep(nanoseconds: 250_000_000)
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: TempFiles.directoryPath)) ?? []
        XCTAssertFalse(leftover.contains { $0.contains("stream") }, "Orphan stream files remained: \(leftover)")
    }

    func testSelfCheckSurfacesInvalidExecutionModeEnv() async {
        setenv("WCR_EXECUTION_MODE", "bogus-mode", 1)
        let bad = await handleSelfCheck(
            params: CallTool.Parameters(name: "self_check", arguments: [:]),
            logger: logger
        )
        XCTAssertEqual(bad.isError, true)
        XCTAssertTrue(text(of: bad).contains("Invalid execution_mode"), text(of: bad))

        setenv("WCR_EXECUTION_MODE", "headless", 1)
        let good = await handleSelfCheck(
            params: CallTool.Parameters(name: "self_check", arguments: [:]),
            logger: logger
        )
        XCTAssertEqual(good.isError, false)
        XCTAssertTrue(text(of: good).contains("headless"), text(of: good))
    }

    func testBackgroundedGrandchildDoesNotBypassTimeoutAndConcurrentSpawnsDoNotInheritPipeFDs() async throws {
        // Backgrounded grandchild (`sleep 30 &`) holds stdout open after bash exits;
        // runProcess must sweep the process group at the timeout rather than hanging 30s.
        let bgStart = Date()
        let bgResult = try await runProcess(
            executablePath: "/bin/bash",
            arguments: ["-c", "sleep 30 & echo launched"],
            timeout: 1.0
        )
        let bgElapsed = Date().timeIntervalSince(bgStart)
        XCTAssertTrue(bgResult.timedOut)
        XCTAssertTrue(bgResult.stdout.contains("launched"))
        XCTAssertLessThan(bgElapsed, 4.0, "Backgrounded grandchild bypassed timeout (\(bgElapsed)s)")

        // Overlapping slow + fast concurrent spawns must not inherit each other's pipe FDs.
        async let slow = runProcess(
            executablePath: "/bin/bash",
            arguments: ["-c", "sleep 2; echo slow-done"],
            timeout: 5.0
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        let fastStart = Date()
        let fastResult = try await runProcess(
            executablePath: "/bin/bash",
            arguments: ["-c", "echo fast-done"],
            timeout: 5.0
        )
        let fastElapsed = Date().timeIntervalSince(fastStart)
        XCTAssertEqual(fastResult.exitCode, 0)
        XCTAssertTrue(fastResult.stdout.contains("fast-done"))
        XCTAssertLessThan(fastElapsed, 1.2, "Fast spawn waited on overlapping slow spawn's FD (\(fastElapsed)s)")

        let slowResult = try await slow
        XCTAssertEqual(slowResult.exitCode, 0)
        XCTAssertTrue(slowResult.stdout.contains("slow-done"))
    }

    func testTruncateOutputRespectsUTF8ScalarBoundaries() {
        let emoji = String(repeating: "😀", count: 5) // 20 bytes
        let truncated = truncateOutput(emoji, maxBytes: 10)
        XCTAssertTrue(truncated.hasPrefix("😀😀"))
        XCTAssertTrue(truncated.contains("[truncated at 10 bytes]"))
    }
}
