import Foundation
import MCP
import WCRIdentity

/// Declarative JSON schema for a custom safety profile stored under
/// `<WCR_HOME>/safety-profiles/<name>.json`.
public struct SafetyProfileFile: Codable, Sendable {
    public var name: String?
    public var description: String?
    /// Built-in base profile to inherit from: `"standard"` (default) or `"read-only"`.
    public var extends: String?
    public var readOnly: Bool?
    public var allowedCommands: [String]?
    public var allowedPatterns: [String]?
    public var deniedCommands: [String]?
    public var deniedPatterns: [String]?
    public var allowedTools: [String]?
    public var deniedTools: [String]?

    public init(
        name: String? = nil,
        description: String? = nil,
        extends: String? = nil,
        readOnly: Bool? = nil,
        allowedCommands: [String]? = nil,
        allowedPatterns: [String]? = nil,
        deniedCommands: [String]? = nil,
        deniedPatterns: [String]? = nil,
        allowedTools: [String]? = nil,
        deniedTools: [String]? = nil
    ) {
        self.name = name
        self.description = description
        self.extends = extends
        self.readOnly = readOnly
        self.allowedCommands = allowedCommands
        self.allowedPatterns = allowedPatterns
        self.deniedCommands = deniedCommands
        self.deniedPatterns = deniedPatterns
        self.allowedTools = allowedTools
        self.deniedTools = deniedTools
    }
}

public enum SafetyProfileError: Swift.Error, LocalizedError, Equatable {
    case invalidName(String)
    case unknownProfile(String)
    case invalidJSON(String, String)
    case invalidBaseProfile(String)
    case invalidRegex(String, String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "Invalid safety profile name '\(name)'. Use letters, digits, hyphens, or underscores only."
        case .unknownProfile(let name):
            return "Unknown safety profile '\(name)'. Use 'standard', 'read-only', or add '\(name).json' under <WCR_HOME>/safety-profiles/."
        case .invalidJSON(let path, let detail):
            return "Failed to parse safety profile JSON at '\(path)': \(detail)"
        case .invalidBaseProfile(let base):
            return "Invalid 'extends' base profile '\(base)'. Use 'standard' or 'read-only'."
        case .invalidRegex(let pattern, let detail):
            return "Invalid regex pattern '\(pattern)' in safety profile: \(detail)"
        }
    }
}

/// Active declarative command and tool safety profile.
public struct SafetyProfile: Equatable, Sendable {
    public static let standardName = "standard"
    public static let readOnlyName = "read-only"

    public let name: String
    public let description: String
    public let readOnly: Bool
    public let allowedCommands: [String]
    public let allowedPatterns: [String]
    public let deniedCommands: [String]
    public let deniedPatterns: [String]
    public let allowedTools: Set<String>?
    public let deniedTools: Set<String>

    public init(
        name: String,
        description: String,
        readOnly: Bool,
        allowedCommands: [String] = [],
        allowedPatterns: [String] = [],
        deniedCommands: [String] = [],
        deniedPatterns: [String] = [],
        allowedTools: Set<String>? = nil,
        deniedTools: Set<String> = []
    ) {
        self.name = name
        self.description = description
        self.readOnly = readOnly
        self.allowedCommands = allowedCommands
        self.allowedPatterns = allowedPatterns
        self.deniedCommands = deniedCommands
        self.deniedPatterns = deniedPatterns
        self.allowedTools = allowedTools
        self.deniedTools = deniedTools
    }

    // MARK: - Tool classification (union covers all 40 registered MCP tools)

    public static let readOnlyToolNames: Set<String> = [
        "suggest_command",
        "preview_command",
        "get_command_output",
        "list_templates",
        "list_recent_commands",
        "self_check",
        "read_from_clipboard",
        "get_environment_context",
        "diff_environment",
        "list_workspace_profiles",
        "load_workspace_profile",
        "list_sessions",
        "list_file_watches",
        "list_ssh_profiles",
        "check_interactive",
        "shell_shim_status",
        "emit_warp_event",
    ]

    public static let commandExecutionToolNames: Set<String> = [
        "execute_command",
        "execute_with_auto_retrieve",
        "execute_pipeline",
        "execute_with_streaming",
        "execute_and_parse",
        "run_template",
        "ssh_execute",
    ]

    public static let mutatingToolNames: Set<String> = [
        "save_template",
        "delete_template",
        "copy_to_clipboard",
        "set_notification_preference",
        "capture_environment",
        "save_workspace_profile",
        "delete_workspace_profile",
        "open_terminal_tab",
        "send_to_session",
        "close_session",
        "cleanup_sessions",
        "add_file_watch",
        "remove_file_watch",
        "save_ssh_profile",
        "delete_ssh_profile",
        "focus_warp_session",
    ]

    private static let destructiveMutatingToolNames: Set<String> = [
        "delete_template",
        "delete_workspace_profile",
        "delete_ssh_profile",
        "close_session",
        "cleanup_sessions",
        "remove_file_watch",
        "send_to_session",
        "add_file_watch",
    ]

    private static let nonIdempotentMutatingToolNames: Set<String> = [
        "open_terminal_tab",
        "send_to_session",
        "cleanup_sessions",
        "add_file_watch",
    ]

    // MARK: - Built-in profiles

    public static let standard = SafetyProfile(
        name: standardName,
        description: "Default execution profile with blocklist and destructive-delete guards.",
        readOnly: false
    )

    public static let readOnlyAllowedCommands: [String] = [
        "git status", "git diff", "git log", "git show", "git rev-parse",
        "git describe", "git ls-files", "git ls-tree", "git blame", "git shortlog",
        "git grep", "git merge-base", "git cat-file", "git rev-list",
        "git branch", "git tag", "git remote", "git stash list", "git stash show",
        "git config", "git --version",
        "ls", "ll", "la", "pwd", "cd", "cat", "head", "tail", "wc", "file", "stat",
        "readlink", "realpath", "du", "df", "find", "rg", "grep", "egrep", "fgrep",
        "tree", "sort", "uniq", "cut", "tr", "jq", "diff", "cmp", "comm",
        "shasum", "sha256sum", "md5", "md5sum", "cksum",
        "which", "whereis", "type", "env", "printenv", "uname", "whoami", "id",
        "hostname", "date", "uptime", "ps", "echo", "printf", "true", "false",
        "dirname", "basename", "nl", "rev", "fold", "fmt", "column",
        "strings", "hexdump", "xxd", "od",
        "swift test", "swift --version", "swift package describe",
        "swift package dump-package", "swift package show-dependencies",
        "xcodebuild -version", "xcodebuild -list",
        "cargo check", "cargo test", "cargo --version",
        "go test", "go version",
        "node --version", "node -v", "npm --version",
        "python3 --version",
    ]

    public static let readOnly = SafetyProfile(
        name: readOnlyName,
        description: "Read-only inspection profile allowing curated inspection commands and refusing mutating tools.",
        readOnly: true,
        allowedCommands: readOnlyAllowedCommands,
        deniedTools: mutatingToolNames
    )

    // MARK: - Resolution

    public static func profilesDirectory(configDirectory: URL = AppPaths.configDirectory) -> URL {
        configDirectory.appendingPathComponent("safety-profiles", isDirectory: true)
    }

    private static func normalizeName(_ rawName: String) -> String {
        let lowered = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "readonly" ? readOnlyName : lowered
    }

    private static func isValidProfileName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    }

    private static func validateRegex(_ pattern: String) throws {
        do {
            _ = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        } catch {
            throw SafetyProfileError.invalidRegex(pattern, error.localizedDescription)
        }
    }

    /// Resolve a safety profile by name: checks `<profilesDirectory>/<name>.json`
    /// first, then built-ins (`standard`, `read-only`).
    public static func resolve(
        name rawName: String,
        profilesDirectory: URL = SafetyProfile.profilesDirectory()
    ) throws -> SafetyProfile {
        let normalized = normalizeName(rawName)
        guard isValidProfileName(normalized) else {
            throw SafetyProfileError.invalidName(rawName)
        }

        let fileURL = profilesDirectory.appendingPathComponent("\(normalized).json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data: Data
            let decoded: SafetyProfileFile
            do {
                data = try Data(contentsOf: fileURL)
                decoded = try JSONDecoder().decode(SafetyProfileFile.self, from: data)
            } catch {
                throw SafetyProfileError.invalidJSON(fileURL.path, error.localizedDescription)
            }

            let base: SafetyProfile
            if let rawBase = decoded.extends?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBase.isEmpty {
                switch normalizeName(rawBase) {
                case standardName: base = .standard
                case readOnlyName: base = .readOnly
                default: throw SafetyProfileError.invalidBaseProfile(rawBase)
                }
            } else {
                base = .standard
            }

            let allowedPatterns = base.allowedPatterns + (decoded.allowedPatterns ?? [])
            let deniedPatterns = base.deniedPatterns + (decoded.deniedPatterns ?? [])
            for pattern in allowedPatterns + deniedPatterns {
                try validateRegex(pattern)
            }

            let isReadOnly = decoded.readOnly ?? base.readOnly
            let resolvedDeniedTools = base.deniedTools.union(decoded.deniedTools ?? [])
            let resolvedAllowedTools = decoded.allowedTools.map { Set($0) } ?? base.allowedTools

            return SafetyProfile(
                name: normalized,
                description: decoded.description ?? base.description,
                readOnly: isReadOnly,
                allowedCommands: base.allowedCommands + (decoded.allowedCommands ?? []),
                allowedPatterns: allowedPatterns,
                deniedCommands: base.deniedCommands + (decoded.deniedCommands ?? []),
                deniedPatterns: deniedPatterns,
                allowedTools: resolvedAllowedTools,
                deniedTools: resolvedDeniedTools
            )
        }

        switch normalized {
        case standardName: return .standard
        case readOnlyName: return .readOnly
        default: throw SafetyProfileError.unknownProfile(rawName)
        }
    }

    // MARK: - Tool enforcement & MCP annotations

    public func toolDenialReason(for toolName: String) -> String? {
        if deniedTools.contains(toolName) {
            return "Tool '\(toolName)' is refused by safety profile '\(name)' (explicitly denied)."
        }
        if let allowed = allowedTools, !allowed.contains(toolName) {
            return "Tool '\(toolName)' is refused by safety profile '\(name)' (not in allowedTools)."
        }
        if readOnly && Self.mutatingToolNames.contains(toolName) {
            return "Tool '\(toolName)' is refused by safety profile '\(name)' (read-only profile blocks mutating tools)."
        }
        return nil
    }

    public static func annotations(for toolName: String, safetyProfile: SafetyProfile) -> Tool.Annotations {
        if readOnlyToolNames.contains(toolName) {
            return Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        }
        if commandExecutionToolNames.contains(toolName) {
            if safetyProfile.readOnly {
                return Tool.Annotations(
                    readOnlyHint: true,
                    destructiveHint: false,
                    idempotentHint: false,
                    openWorldHint: toolName == "ssh_execute"
                )
            }
            return Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        }
        let isDestructive = destructiveMutatingToolNames.contains(toolName)
        let isIdempotent = !nonIdempotentMutatingToolNames.contains(toolName)
        return Tool.Annotations(
            readOnlyHint: false,
            destructiveHint: isDestructive,
            idempotentHint: isIdempotent,
            openWorldHint: false
        )
    }

    // MARK: - Command evaluation

    /// Evaluate a shell command against blocklists, profile denylist, and (when
    /// `checkAllowlist` is true) read-only hazard guards and allowlist rules.
    /// Returns `nil` when allowed, or a human-readable refusal reason when denied.
    public func evaluateCommand(
        _ rawCommand: String,
        security: Configuration.Security,
        checkAllowlist: Bool = true
    ) -> String? {
        let folded = rawCommand.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")

        if Configuration.isRecursiveForceRemoveOfRoot(folded) {
            return "Blocked by built-in destructive delete guard (profile '\(name)')."
        }

        for blocked in security.blockedCommands {
            if folded.contains(blocked) {
                return "Blocked by security.blockedCommands rule '\(blocked)' (profile '\(name)')."
            }
        }
        for denied in deniedCommands {
            if folded.contains(denied) {
                return "Blocked by safety profile '\(name)' denylist rule '\(denied)'."
            }
        }

        for pattern in security.blockedPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let range = NSRange(location: 0, length: folded.utf16.count)
                if regex.firstMatch(in: folded, options: [], range: range) != nil {
                    return "Blocked by security.blockedPatterns regex '\(pattern)' (profile '\(name)')."
                }
            }
        }
        for pattern in deniedPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let range = NSRange(location: 0, length: folded.utf16.count)
                if regex.firstMatch(in: folded, options: [], range: range) != nil {
                    return "Blocked by safety profile '\(name)' denylist pattern '\(pattern)'."
                }
            }
        }

        guard checkAllowlist else { return nil }

        let effectiveAllowedCommands = allowedCommands + security.allowedCommands
        let effectiveAllowedPatterns = allowedPatterns + security.allowedPatterns

        if readOnly {
            if let hazard = Self.scanReadOnlyShellHazards(rawCommand) {
                return "Refused by read-only safety profile '\(name)': \(hazard)"
            }
        }

        guard readOnly || !effectiveAllowedCommands.isEmpty || !effectiveAllowedPatterns.isEmpty else {
            return nil
        }

        let segments: [String]
        switch Self.splitShellSegments(rawCommand) {
        case .success(let list):
            segments = list
        case .failure(let error):
            return "Refused by safety profile '\(name)': \(error.message)"
        }

        guard !segments.isEmpty else {
            return "Refused by safety profile '\(name)': empty command."
        }

        let parsedAllowRules = effectiveAllowedCommands.map { Self.tokenizeShellSegment($0) }.filter { !$0.isEmpty }
        let compiledAllowRegexes: [NSRegularExpression] = effectiveAllowedPatterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: .caseInsensitive)
        }

        for segment in segments {
            let rawTokens = Self.tokenizeShellSegment(segment)
            let tokens = Self.stripBenignRedirectionTokens(rawTokens)
            guard !tokens.isEmpty else { continue }

            if readOnly {
                if let argDenial = Self.evaluateReadOnlyArguments(tokens) {
                    return "Refused by read-only safety profile '\(name)': \(argDenial)"
                }
            }

            let normalizedForMatch = Self.normalizeGitGlobalFlagsForMatch(tokens)
            let matchedCommandRule = parsedAllowRules.contains { ruleTokens in
                Self.matchesCommandPrefix(tokens: normalizedForMatch, ruleTokens: ruleTokens)
            }
            let matchedPattern = compiledAllowRegexes.contains { regex in
                let range = NSRange(location: 0, length: segment.utf16.count)
                return regex.firstMatch(in: segment, options: [], range: range) != nil
            }

            if !matchedCommandRule && !matchedPattern {
                return "Command '\(segment)' is not allowed by safety profile '\(name)' (not in allowlist)."
            }
        }

        return nil
    }

    // MARK: - Shell parsing helpers

    private struct ParseMessageError: Error {
        let message: String
    }

    /// Reject shell constructs that can mutate state or execute arbitrary
    /// nested commands under read-only profiles.
    static func scanReadOnlyShellHazards(_ rawCommand: String) -> String? {
        let chars = Array(rawCommand)
        var i = 0
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        func isBoundary(_ idx: Int) -> Bool {
            guard idx < chars.count else { return true }
            let ch = chars[idx]
            return ch.isWhitespace || ch == ";" || ch == "|" || ch == "&" || ch == "\n"
        }

        func matchDevNullRedirect(afterGreaterAt idx: Int) -> Int? {
            var j = idx + 1
            // Must not be >>, >|, or <>
            if j < chars.count && (chars[j] == ">" || chars[j] == "|") { return nil }
            while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
            let devNull = Array("/dev/null")
            guard j + devNull.count <= chars.count else { return nil }
            for k in 0..<devNull.count {
                if chars[j + k] != devNull[k] { return nil }
            }
            let end = j + devNull.count
            return isBoundary(end) ? end : nil
        }

        while i < chars.count {
            let ch = chars[i]

            if inSingleQuote {
                if ch == "'" { inSingleQuote = false }
                i += 1
                continue
            }

            if escaped {
                escaped = false
                i += 1
                continue
            }

            if inDoubleQuote {
                if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDoubleQuote = false
                } else if ch == "`" {
                    return "backtick command substitution is not permitted."
                } else if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                    return "command substitution '$()' is not permitted."
                }
                i += 1
                continue
            }

            // Unquoted context
            if ch == "\\" {
                escaped = true
                i += 1
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                i += 1
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                i += 1
                continue
            }
            if ch == "`" {
                return "backtick command substitution is not permitted."
            }
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                return "command substitution '$()' is not permitted."
            }
            if ch == "<" && i + 1 < chars.count && chars[i + 1] == "(" {
                return "process substitution '<()' is not permitted."
            }
            if ch == ">" && i + 1 < chars.count && chars[i + 1] == "(" {
                return "process substitution '>()' is not permitted."
            }
            if ch == "(" || ch == ")" {
                return "subshell grouping is not permitted."
            }
            if ch == "<" && i + 1 < chars.count && chars[i + 1] == ">" {
                return "read-write redirection '<>' is not permitted."
            }
            if ch == "&" {
                if i + 1 < chars.count && chars[i + 1] == "&" {
                    i += 2
                    continue
                }
                if i + 1 < chars.count && chars[i + 1] == ">" {
                    if let end = matchDevNullRedirect(afterGreaterAt: i + 1) {
                        i = end
                        continue
                    }
                    return "output redirection '&>' is not permitted."
                }
                return "background execution '&' is not permitted."
            }
            if ch == ">" {
                // Check benign fd-dup: 2>&1, 1>&2, >&2
                let prevChar: Character? = i > 0 ? chars[i - 1] : nil
                let prevPrevBoundary = i <= 1 || isBoundary(i - 2)
                if i + 2 < chars.count && chars[i + 1] == "&" && isBoundary(i + 3) {
                    let target = chars[i + 2]
                    if prevChar == "2" && prevPrevBoundary && target == "1" {
                        i += 3
                        continue
                    }
                    if prevChar == "1" && prevPrevBoundary && target == "2" {
                        i += 3
                        continue
                    }
                    if (prevChar == nil || isBoundary(i - 1)) && target == "2" {
                        i += 3
                        continue
                    }
                }
                // Check benign /dev/null redirects: 2>/dev/null, 1>/dev/null, >/dev/null
                let fdAllowed = (prevChar == nil || isBoundary(i - 1))
                    || ((prevChar == "1" || prevChar == "2") && prevPrevBoundary)
                if fdAllowed, let end = matchDevNullRedirect(afterGreaterAt: i) {
                    i = end
                    continue
                }
                return "output redirection '>' is not permitted."
            }
            i += 1
        }

        if inSingleQuote || inDoubleQuote {
            return "unclosed quote in command."
        }
        if escaped {
            return "trailing backslash escape in command."
        }
        return nil
    }

    private static func splitShellSegments(_ rawCommand: String) -> Result<[String], ParseMessageError> {
        let chars = Array(rawCommand)
        var segments: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        var i = 0

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                segments.append(trimmed)
            }
            current = ""
        }

        while i < chars.count {
            let ch = chars[i]
            if inSingleQuote {
                if ch == "'" { inSingleQuote = false }
                current.append(ch)
                i += 1
                continue
            }
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if inDoubleQuote {
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inDoubleQuote = false }
                current.append(ch)
                i += 1
                continue
            }

            if ch == "\\" {
                escaped = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == ";" || ch == "\n" {
                flush()
                i += 1
                continue
            }
            if ch == "|" {
                flush()
                if i + 1 < chars.count && chars[i + 1] == "|" {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if ch == "&" && i + 1 < chars.count && chars[i + 1] == "&" {
                flush()
                i += 2
                continue
            }
            current.append(ch)
            i += 1
        }

        if inSingleQuote || inDoubleQuote {
            return .failure(ParseMessageError(message: "unclosed quote in command."))
        }
        if escaped {
            return .failure(ParseMessageError(message: "trailing backslash escape in command."))
        }
        flush()
        return .success(segments)
    }

    static func tokenizeShellSegment(_ segment: String) -> [String] {
        let chars = Array(segment)
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        for ch in chars {
            if inSingleQuote {
                if ch == "'" { inSingleQuote = false }
                else { current.append(ch) }
                continue
            }
            if escaped {
                current.append(ch)
                inToken = true
                escaped = false
                continue
            }
            if inDoubleQuote {
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inDoubleQuote = false }
                else { current.append(ch) }
                continue
            }
            if ch == "\\" {
                escaped = true
                inToken = true
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                inToken = true
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                inToken = true
                continue
            }
            if ch.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
                continue
            }
            current.append(ch)
            inToken = true
        }
        if inToken {
            tokens.append(current)
        }
        return tokens
    }

    private static let standaloneBenignRedirects: Set<String> = [
        "2>&1", "1>&2", ">&2", "2>/dev/null", "1>/dev/null", ">/dev/null", "&>/dev/null"
    ]
    private static let splitBenignRedirectPrefixes: Set<String> = [
        "2>", "1>", ">", "&>"
    ]

    private static func stripBenignRedirectionTokens(_ tokens: [String]) -> [String] {
        var result: [String] = []
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if standaloneBenignRedirects.contains(tok) {
                i += 1
                continue
            }
            if splitBenignRedirectPrefixes.contains(tok), i + 1 < tokens.count, tokens[i + 1] == "/dev/null" {
                i += 2
                continue
            }
            result.append(tok)
            i += 1
        }
        return result
    }

    private static func matchesCommandPrefix(tokens: [String], ruleTokens: [String]) -> Bool {
        guard tokens.count >= ruleTokens.count else { return false }
        return Array(tokens.prefix(ruleTokens.count)) == ruleTokens
    }

    /// Strip only safe git global flags (`--no-pager`, `-C <dir>`) before the
    /// subcommand so `git -C repo status` matches `git status`. Never strips `-c`.
    private static func normalizeGitGlobalFlagsForMatch(_ tokens: [String]) -> [String] {
        guard let first = tokens.first, (first as NSString).lastPathComponent == "git" else {
            return tokens
        }
        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--no-pager" {
                i += 1
            } else if tok == "-C", i + 1 < tokens.count {
                i += 2
            } else {
                break
            }
        }
        return [first] + Array(tokens[i...])
    }

    private static func evaluateReadOnlyArguments(_ tokens: [String]) -> String? {
        guard let rawCmd = tokens.first else { return nil }
        let cmd = (rawCmd as NSString).lastPathComponent

        switch cmd {
        case "find":
            let forbidden: Set<String> = [
                "-delete", "-exec", "-execdir", "-ok", "-okdir",
                "-fls", "-fprint", "-fprint0", "-fprintf",
            ]
            if let hit = tokens.dropFirst().first(where: { forbidden.contains($0) }) {
                return "'find \(hit)' is not permitted in read-only mode."
            }

        case "rg":
            for arg in tokens.dropFirst() {
                if arg == "--pre" || arg.hasPrefix("--pre=") || arg == "--pre-glob" || arg.hasPrefix("--pre-glob=") {
                    return "'rg \(arg)' is not permitted in read-only mode."
                }
            }

        case "sort":
            for arg in tokens.dropFirst() {
                if arg == "-o" || arg == "--output" || arg.hasPrefix("--output=") {
                    return "'sort \(arg)' is not permitted in read-only mode."
                }
                if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("o") {
                    return "'sort \(arg)' is not permitted in read-only mode."
                }
            }

        case "env":
            if tokens.count > 1 {
                return "'env' with arguments is not permitted in read-only mode."
            }

        case "git":
            return evaluateReadOnlyGitArguments(tokens)

        default:
            break
        }
        return nil
    }

    private static func evaluateReadOnlyGitArguments(_ tokens: [String]) -> String? {
        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--no-pager" {
                i += 1
            } else if tok == "-C" {
                guard i + 1 < tokens.count else {
                    return "'git -C' is missing a directory argument."
                }
                i += 2
            } else if tok == "-c" || (tok.hasPrefix("-c") && tok != "--color") {
                return "'git -c' config overrides are not permitted in read-only mode."
            } else if tok.hasPrefix("--exec-path") || tok.hasPrefix("--git-dir") || tok.hasPrefix("--work-tree") {
                return "'git \(tok)' is not permitted in read-only mode."
            } else {
                break
            }
        }
        guard i < tokens.count else { return nil }
        let sub = tokens[i]
        let rest = Array(tokens[(i + 1)...])

        switch sub {
        case "diff", "log", "show":
            for arg in rest {
                if arg == "--output" || arg.hasPrefix("--output=") || arg == "--ext-diff" || arg == "--textconv" {
                    return "'git \(sub) \(arg)' is not permitted in read-only mode."
                }
            }

        case "branch":
            let allowedFlags: Set<String> = [
                "-a", "--all", "-r", "--remotes", "-v", "-vv", "-l", "--list",
                "--show-current", "--contains", "--no-contains", "--merged",
                "--no-merged", "--points-at", "--sort", "--format", "--color",
                "--no-color", "--abbrev",
            ]
            let takesValue: Set<String> = [
                "--contains", "--no-contains", "--merged", "--no-merged",
                "--points-at", "--sort", "--format", "--abbrev",
            ]
            var listingMode = rest.isEmpty
            var j = 0
            while j < rest.count {
                let arg = rest[j]
                if arg == "--list" || arg == "-l" || arg == "--show-current"
                    || arg == "-a" || arg == "--all" || arg == "-r" || arg == "--remotes"
                    || arg == "-v" || arg == "-vv"
                    || arg.hasPrefix("--contains") || arg.hasPrefix("--no-contains")
                    || arg.hasPrefix("--merged") || arg.hasPrefix("--no-merged")
                    || arg.hasPrefix("--points-at") {
                    listingMode = true
                }
                if arg.hasPrefix("-") {
                    let flagName = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
                    guard allowedFlags.contains(flagName) else {
                        return "'git branch \(arg)' is not permitted in read-only mode."
                    }
                    if !arg.contains("="), takesValue.contains(flagName) {
                        j += 1
                    }
                } else if !listingMode {
                    return "'git branch' creation/modification is not permitted in read-only mode."
                }
                j += 1
            }

        case "tag":
            if !rest.isEmpty && !rest.contains("-l") && !rest.contains("--list") {
                return "'git tag' only allows listing (-l/--list) in read-only mode."
            }
            let forbidden: Set<String> = ["-d", "--delete", "-a", "--annotate", "-s", "--sign", "-f", "--force", "-m", "-F"]
            if let hit = rest.first(where: { forbidden.contains($0) }) {
                return "'git tag \(hit)' is not permitted in read-only mode."
            }

        case "remote":
            if let first = rest.first {
                let allowed: Set<String> = ["-v", "--verbose", "show", "get-url"]
                if !allowed.contains(first) {
                    return "'git remote \(first)' is not permitted in read-only mode."
                }
            }

        case "config":
            let readFlags: Set<String> = ["--get", "--get-all", "--list", "-l"]
            let writeFlags: Set<String> = [
                "--unset", "--unset-all", "--replace-all", "--add",
                "--edit", "-e", "--rename-section", "--remove-section",
            ]
            if let hit = rest.first(where: { writeFlags.contains($0) }) {
                return "'git config \(hit)' is not permitted in read-only mode."
            }
            if !rest.contains(where: { readFlags.contains($0) }) {
                return "'git config' requires --get, --get-all, --list, or -l in read-only mode."
            }

        default:
            break
        }

        return nil
    }
}
