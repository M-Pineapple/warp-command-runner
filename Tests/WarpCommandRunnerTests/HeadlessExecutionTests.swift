import XCTest
import Foundation
import Logging
import MCP
@testable import WarpCommandRunner
@testable import WCRIdentity

final class HeadlessExecutionTests: XCTestCase {

    private let logger = Logger(label: "test.headless")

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

    func testResolveExecutionModePrecedenceArgOverEnvOverConfig() throws {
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
        let retrieved = await handleGetCommandOutput(
            params: CallTool.Parameters(name: "get_command_output", arguments: ["command_id": .string(commandId)]),
            logger: logger
        )
        let retrievedText = text(of: retrieved)
        XCTAssertTrue(retrievedText.contains("hello-headless"), retrievedText)
        XCTAssertTrue(retrievedText.contains("warn-line"), retrievedText)
        XCTAssertTrue(retrievedText.contains("Exit Code: 0"), retrievedText)

        // Clean up disk capture file written by headless execution.
        try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: commandId))
    }

    func testHeadlessExecuteCommandHonoursWorkingDirectoryAndRejectsMissingDir() async throws {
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
    }

    func testHeadlessExecuteCommandReportsNonZeroExitCodeAndEnforcesSecurityPolicies() async throws {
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
    }

    func testHeadlessExecuteCommandEnforcesTimeout() async throws {
        var config = Configuration.default
        config.output.captureTimeout = 1

        let result = try await handleExecuteCommandV2NoMonitoring(
            params: CallTool.Parameters(
                name: "execute_command",
                arguments: ["command": .string("sleep 5"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        XCTAssertEqual(result.isError, true)
        let body = text(of: result)
        XCTAssertTrue(body.contains("timed out"), body)
        XCTAssertTrue(body.contains("Exit Code: 124"), body)
        if let id = extractCommandId(from: body) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }
    }

    func testHeadlessAutoRetrieveReturnsImmediatelyWithoutSleep() async throws {
        let config = Configuration.default
        let start = Date()
        let result = try await handleExecuteWithAutoRetrieveEnhanced(
            params: CallTool.Parameters(
                name: "execute_with_auto_retrieve",
                arguments: ["command": .string("echo fast-auto"), "execution_mode": .string("headless")]
            ),
            logger: logger,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.isError, false)
        XCTAssertTrue(text(of: result).contains("fast-auto"))
        // Progressive AppleScript polling sleeps >= 2s; headless should return well under 1.5s.
        XCTAssertLessThan(elapsed, 1.5, "Headless auto-retrieve unexpectedly waited \(elapsed)s")
        if let id = extractCommandId(from: text(of: result)) {
            try? FileManager.default.removeItem(atPath: TempFiles.outputPath(commandId: id))
        }
    }

    func testHeadlessStreamingCapturesOutputAndExitCode() async throws {
        let config = Configuration.default
        let result = try await handleExecuteWithStreaming(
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
        XCTAssertEqual(result.isError, false)
        let body = text(of: result)
        XCTAssertTrue(body.contains("mode: headless"), body)
        XCTAssertTrue(body.contains("stream-line-1"), body)
        XCTAssertTrue(body.contains("stream-line-2"), body)
        XCTAssertTrue(body.contains("Exit Code: 0"), body)
    }

    func testTruncateOutputRespectsUTF8ScalarBoundaries() {
        let emoji = String(repeating: "😀", count: 5) // 20 bytes
        let truncated = truncateOutput(emoji, maxBytes: 10)
        XCTAssertTrue(truncated.hasPrefix("😀😀"))
        XCTAssertTrue(truncated.contains("[truncated at 10 bytes]"))
    }
}
