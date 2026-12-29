import Foundation
import WCRIdentity
import MCP
import Logging

/// Live execute_command path (no background monitoring — the prior monitoring
/// implementation triggered server crashes under concurrent dispatch).
///
/// Order of operations matters here:
/// 1. Validate + security checks (interactive detection, blocklist, length)
/// 2. Only then persist to history/analytics — previously the command was
///    recorded BEFORE the blocked-command check, so blocked commands showed
///    up in history as if they had executed.
/// 3. Dispatch to the terminal.
func handleExecuteCommandV2NoMonitoring(params: CallTool.Parameters, logger: Logger, config: Configuration) async throws -> CallTool.Result {
    guard let arguments = params.arguments,
          let command = arguments["command"],
          case .string(let commandString) = command else {
        return CallTool.Result(
            content: [.text("Missing or invalid 'command' parameter")],
            isError: true
        )
    }

    var workingDirectory: String?
    if let dir = arguments["working_directory"],
       case .string(let dirString) = dir,
       !dirString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        workingDirectory = (dirString as NSString).expandingTildeInPath
    }

    var executionModeArg: String?
    if let rawMode = arguments["execution_mode"] {
        guard case .string(let modeString) = rawMode else {
            return CallTool.Result(
                content: [.text("Invalid 'execution_mode' parameter: expected string ('headless' or 'terminal').")],
                isError: true
            )
        }
        executionModeArg = modeString
    }

    let executionMode: ExecutionMode
    do {
        executionMode = try config.resolveExecutionMode(argument: executionModeArg)
    } catch {
        return CallTool.Result(
            content: [.text(error.localizedDescription)],
            isError: true
        )
    }

    if executionMode == .terminal, !PlatformSupport.isMacOS {
        return CallTool.Result(
            content: [.text(PlatformSupport.needsMacOSMessage(for: params.name))],
            isError: true
        )
    }

    // --- Interactive command detection ---
    // Ported from the retired V2 handler: the live path never applied this
    // guard, so editors/REPLs/pagers would hang the capture script.
    let interactivityCheck = InteractiveCommandDetector.analyse(commandString)

    switch interactivityCheck.level {
    case .interactive:
        // Block interactive commands — they'll hang the runner
        logger.warning("Blocked interactive command: \(commandString)")
        let warning = InteractiveCommandDetector.formatWarning(interactivityCheck)
        return CallTool.Result(content: [.text(warning)], isError: true)

    case .cautious:
        // Log a warning but proceed
        logger.info("Cautious command detected: \(commandString) — \(interactivityCheck.explanation)")

    case .safe, .blocked:
        break
    }

    // --- Security checks (before anything is persisted) ---
    // Build the full command first so the blocklist sees exactly what will
    // run, including the cd prefix derived from working_directory.
    var fullCommand = commandString
    if let dir = workingDirectory {
        fullCommand = "cd \"\(escapeForDoubleQuotedShell(dir))\" && \(commandString)"
    }

    if config.isCommandBlocked(commandString) || config.isCommandBlocked(fullCommand, checkAllowlist: false) {
        let reason = config.commandDenialReason(commandString)
            ?? config.commandDenialReason(fullCommand, checkAllowlist: false)
            ?? "This command matches a blocked pattern."
        logger.warning("Blocked command attempted: \(fullCommand) — \(reason)")
        return CallTool.Result(
            content: [.text("🚫 Command blocked by security policy: \(reason)")],
            isError: true
        )
    }

    if commandString.count > config.security.maxCommandLength {
        return CallTool.Result(
            content: [.text("📏 Command too long. Maximum length: \(config.security.maxCommandLength) characters.")],
            isError: true
        )
    }

    // Validate working_directory before persisting to history/analytics.
    if executionMode == .headless, let dir = workingDirectory {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            return CallTool.Result(
                content: [.text("❌ Working directory does not exist or is not a directory: \(dir)")],
                isError: true
            )
        }
    }

    // Include caution warning if command was flagged
    let cautionPrefix: String
    if interactivityCheck.level == .cautious {
        cautionPrefix = InteractiveCommandDetector.formatWarning(interactivityCheck) + "\n\n"
    } else {
        cautionPrefix = ""
    }

    // Generate unique command ID and record in database
    let commandId = UUID().uuidString
    logger.info("Executing command with ID: \(commandId) (mode: \(executionMode.rawValue))")
    logger.info("Command: \(commandString)")

    // Avoid disk config reload + NSWorkspace IPC in headless mode.
    let preferredTerminal: TerminalConfig.TerminalType? =
        executionMode == .terminal ? (config.getPreferredTerminal() ?? TerminalConfig.getPreferredTerminal()) : nil
    let recordedTerminalLabel = preferredTerminal?.rawValue ?? "headless"
    let projectId = DatabaseManager.shared.detectProjectFromDirectory(workingDirectory ?? FileManager.default.currentDirectoryPath)

    let commandRecord = CommandRecord(
        id: commandId,
        command: commandString,
        directory: workingDirectory,
        terminalType: recordedTerminalLabel,
        projectId: projectId
    )

    _ = DatabaseManager.shared.saveCommand(commandRecord)

    // Record analytics event
    DatabaseManager.shared.recordAnalyticsEvent("command_executed", data: [
        "terminal": recordedTerminalLabel,
        "execution_mode": executionMode.rawValue,
        "has_project": projectId != nil
    ])

    if executionMode == .headless {
        return await executeCommandHeadless(
            commandId: commandId,
            commandString: commandString,
            workingDirectory: workingDirectory,
            cautionPrefix: cautionPrefix,
            logger: logger,
            config: config
        )
    }

    let activeTerminal = preferredTerminal ?? .terminal
    logger.info("Using terminal: \(activeTerminal.rawValue)")

    // Create the output capture script
    let scriptContent = createOutputCaptureScript(command: fullCommand, commandId: commandId)
    let tempScriptFile = TempFiles.scriptPath(commandId: commandId)

    do {
        try scriptContent.write(toFile: tempScriptFile, atomically: true, encoding: .utf8)
        // Make script executable
        try FileManager.default.setAttributes([.posixPermissions: TempFiles.scriptPOSIXPermissions], ofItemAtPath: tempScriptFile)
    } catch {
        logger.error("Failed to write script file: \(error)")
        return CallTool.Result(
            content: [.text("Failed to prepare command: \(error.localizedDescription)")],
            isError: true
        )
    }

    // Send to terminal using AppleScript (via the shared runner: concurrent
    // pipe drain + timeout, and no cooperative-pool blocking)
    let bashCommand = "bash \"\(escapeForDoubleQuotedShell(tempScriptFile))\""
    let appleScript = createAppleScript(for: activeTerminal, command: bashCommand)

    do {
        let dispatch = try await runProcess(
            executablePath: "/usr/bin/osascript",
            arguments: ["-e", appleScript],
            timeout: 30
        )

        if dispatch.timedOut {
            logger.error("osascript timed out dispatching to \(activeTerminal.rawValue)")
            return CallTool.Result(
                content: [.text("Failed to send command: AppleScript dispatch timed out after 30s (is \(activeTerminal.rawValue) responding?)")],
                isError: true
            )
        }

        if dispatch.exitCode == 0 {
            // Command sent successfully
            logger.info("Command sent to \(activeTerminal.rawValue)")

            let result = """
            \(cautionPrefix)✅ Command sent to \(activeTerminal.rawValue):
            \(commandString)

            📋 Command ID: \(commandId)

            💡 Command executes automatically. After it completes, use 'get_command_output' with ID: \(commandId)
            """

            return CallTool.Result(content: [.text(result)], isError: false)
        } else {
            let error = dispatch.stderr.isEmpty ? "Unknown error" : dispatch.stderr
            logger.error("Failed to send command to \(activeTerminal.rawValue): \(error)")

            // Provide helpful error message
            let installedTerminals = TerminalConfig.detectInstalledTerminals()
            var errorMessage = "Failed to send command to \(activeTerminal.rawValue): \(error)"

            if !installedTerminals.contains(activeTerminal) {
                errorMessage += "\n\n⚠️ \(activeTerminal.rawValue) is not installed."
                if !installedTerminals.isEmpty {
                    errorMessage += "\nAvailable terminals: \(installedTerminals.map { $0.rawValue }.joined(separator: ", "))"
                }
            }

            return CallTool.Result(
                content: [.text(errorMessage)],
                isError: true
            )
        }
    } catch {
        logger.error("Failed to send command: \(error)")
        return CallTool.Result(
            content: [.text("Failed to send command: \(error.localizedDescription)")],
            isError: true
        )
    }
}

/// Truncate captured output to `maxBytes` UTF-8 bytes without splitting scalar boundaries.
func truncateOutput(_ text: String, maxBytes: Int) -> String {
    guard maxBytes > 0, text.utf8.count > maxBytes else { return text }
    var kept = ""
    var used = 0
    for scalar in text.unicodeScalars {
        let len = scalar.utf8.count
        if used + len > maxBytes { break }
        kept.unicodeScalars.append(scalar)
        used += len
    }
    return kept + "\n... [truncated at \(maxBytes) bytes]"
}

/// Direct zero-TCC subprocess execution path for `execute_command`.
private func executeCommandHeadless(
    commandId: String,
    commandString: String,
    workingDirectory: String?,
    cautionPrefix: String,
    logger: Logger,
    config: Configuration
) async -> CallTool.Result {
    let timeoutSeconds = max(config.output.captureTimeout, 1)
    let maxBytes = max(config.output.maxOutputSize, 1024)
    do {
        let runResult = try await runProcess(
            executablePath: "/bin/bash",
            arguments: ["-c", commandString],
            currentDirectory: workingDirectory,
            timeout: TimeInterval(timeoutSeconds),
            maxOutputBytes: maxBytes
        )

        let stdout = runResult.stdoutTruncated
            ? runResult.stdout + "\n... [truncated at \(maxBytes) bytes]"
            : truncateOutput(runResult.stdout, maxBytes: maxBytes)
        let stderr = runResult.stderrTruncated
            ? runResult.stderr + "\n... [truncated at \(maxBytes) bytes]"
            : truncateOutput(runResult.stderr, maxBytes: maxBytes)
        let completedAt = Date()
        let exitCode: Int32 = runResult.timedOut ? 124 : runResult.exitCode

        let execResult = CommandExecutionResult(
            commandId: commandId,
            command: commandString,
            output: stdout,
            error: stderr,
            exitCode: exitCode,
            timestamp: completedAt
        )
        await commandResultsStore.store(execResult)

        // Write disk capture JSON (mode 0600) so `get_command_output` works across restarts too.
        let outputPath = TempFiles.outputPath(commandId: commandId)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let jsonData = try? encoder.encode(execResult) {
            try? SecureFileIO.writeAtomicallyOwnerOnly(jsonData, to: URL(fileURLWithPath: outputPath))
        }

        _ = DatabaseManager.shared.updateCommand(
            commandId,
            stdout: stdout,
            stderr: stderr,
            exitCode: Int(exitCode),
            completedAt: completedAt
        )

        if runResult.timedOut {
            var body = """
            \(cautionPrefix)⏱️ Command timed out after \(timeoutSeconds)s (mode: headless):
            \(commandString)

            📋 Command ID: \(commandId)
            Exit Code: \(exitCode)
            """
            if !stdout.isEmpty {
                body += "\n\nPartial Output:\n\(stdout)"
            }
            if !stderr.isEmpty {
                body += "\n\nError Output:\n\(stderr)"
            }
            return CallTool.Result(content: [.text(body)], isError: true)
        }

        let icon = exitCode == 0 ? "✅" : "❌"
        var body = """
        \(cautionPrefix)\(icon) Command completed (mode: headless, zero-TCC):
        \(commandString)

        📋 Command ID: \(commandId)
        Exit Code: \(exitCode)

        Output:
        \(stdout.isEmpty ? "(no output)" : stdout)
        """
        if !stderr.isEmpty {
            body += "\n\nError Output:\n\(stderr)"
        }
        return CallTool.Result(content: [.text(body)], isError: false)
    } catch {
        logger.error("Failed to execute command headlessly: \(error)")
        let message = "Failed to execute command: \(error.localizedDescription)"
        _ = DatabaseManager.shared.updateCommand(
            commandId, stdout: "", stderr: message, exitCode: 1, completedAt: Date()
        )
        return CallTool.Result(content: [.text(message)], isError: true)
    }
}
