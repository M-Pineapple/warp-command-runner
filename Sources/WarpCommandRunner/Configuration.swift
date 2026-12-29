import Foundation
import WCRIdentity
import Logging

/// How shell execution tools dispatch commands.
public enum ExecutionMode: String, Codable, CaseIterable, Sendable {
    /// Direct zero-TCC subprocess execution via `/bin/bash` (no Accessibility or Automation prompts).
    case headless = "headless"
    /// Opt-in visible terminal tab keystroke routing via AppleScript (Warp, iTerm, Terminal).
    case terminal = "terminal"

    public static func parse(_ raw: String) -> ExecutionMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "headless", "direct", "pty", "subprocess":
            return .headless
        case "terminal", "warp", "keystroke", "applescript":
            return .terminal
        default:
            return nil
        }
    }
}

public enum ExecutionModeError: LocalizedError {
    case invalidMode(String)

    public var errorDescription: String? {
        switch self {
        case .invalidMode(let value):
            return "Invalid execution_mode '\(value)'. Use 'headless' (direct zero-TCC) or 'terminal' (visible Warp/terminal tab)."
        }
    }
}

/// Configuration structure for Warp Command Runner
public struct Configuration: Codable {
    public struct Terminal: Codable {
        public var preferred: String = "auto"
        public var fallbackOrder: [String] = ["Warp", "WarpPreview", "iTerm", "Terminal"]
        public var customPaths: [String: String] = [:]
        /// Default command execution mode: "headless" (zero-TCC) or "terminal" (AppleScript tab routing).
        public var executionMode: String = ExecutionMode.headless.rawValue

        public init() {}

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.preferred = try c.decodeIfPresent(String.self, forKey: .preferred) ?? "auto"
            self.fallbackOrder = try c.decodeIfPresent([String].self, forKey: .fallbackOrder) ?? ["Warp", "WarpPreview", "iTerm", "Terminal"]
            self.customPaths = try c.decodeIfPresent([String: String].self, forKey: .customPaths) ?? [:]
            self.executionMode = try c.decodeIfPresent(String.self, forKey: .executionMode) ?? ExecutionMode.headless.rawValue
        }

        private enum CodingKeys: String, CodingKey {
            case preferred, fallbackOrder, customPaths, executionMode
        }
    }
    
    public struct Security: Codable {
        public var profile: String = SafetyProfile.standardName
        public var allowedCommands: [String] = []
        public var allowedPatterns: [String] = []
        public var blockedCommands: [String] = [
            "rm -rf /",
            ":(){ :|:& };:",
            "dd if=/dev/random of=/dev/sda",
            "mkfs.ext4 /dev/sda",
            "chmod -R 777 /",
            "chown -R"
        ]
        public var blockedPatterns: [String] = [
            ".*>/dev/sda.*",
            ".*format.*disk.*",
            ".*delete.*system.*"
        ]
        public var requireConfirmation: [String] = [
            "sudo",
            "rm -rf",
            "git push --force",
            "npm publish",
            "pod trunk push"
        ]
        public var maxCommandLength: Int = 1000

        public init() {}

        public init(from decoder: Decoder) throws {
            let defaults = Security()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? defaults.profile
            self.allowedCommands = try c.decodeIfPresent([String].self, forKey: .allowedCommands) ?? defaults.allowedCommands
            self.allowedPatterns = try c.decodeIfPresent([String].self, forKey: .allowedPatterns) ?? defaults.allowedPatterns
            self.blockedCommands = try c.decodeIfPresent([String].self, forKey: .blockedCommands) ?? defaults.blockedCommands
            self.blockedPatterns = try c.decodeIfPresent([String].self, forKey: .blockedPatterns) ?? defaults.blockedPatterns
            self.requireConfirmation = try c.decodeIfPresent([String].self, forKey: .requireConfirmation) ?? defaults.requireConfirmation
            self.maxCommandLength = try c.decodeIfPresent(Int.self, forKey: .maxCommandLength) ?? defaults.maxCommandLength
        }

        private enum CodingKeys: String, CodingKey {
            case profile, allowedCommands, allowedPatterns
            case blockedCommands, blockedPatterns, requireConfirmation, maxCommandLength
        }
    }
    
    public struct Output: Codable {
        public var captureTimeout: Int = 60
        public var maxOutputSize: Int = 1048576 // 1MB
        public var timestampFormat: String = "yyyy-MM-dd HH:mm:ss"
        public var colorOutput: Bool = true
    }
    
    public struct History: Codable {
        public var enabled: Bool = true
        public var maxEntries: Int = 10000
        public var retentionDays: Int = 90
        public var databasePath: String?
    }
    
    public struct Logging: Codable {
        public var level: String = "info"
        public var filePath: String?
        public var maxFileSize: Int = 10485760 // 10MB
        public var rotateCount: Int = 5
    }

    public struct Notifications: Codable {
        public var enabled: Bool = true
        public var soundEnabled: Bool = true
        public var showOnSuccess: Bool = false
        public var showOnFailure: Bool = true
        public var minimumDuration: TimeInterval = 10
    }

    public struct Workspace: Codable {
        public var autoDetectProfiles: Bool = true
        public var profilesPath: String?
    }

    public struct FileWatching: Codable {
        public var maxWatchers: Int = 5
        public var defaultDebounce: TimeInterval = 2.0
        public var autoExpireMinutes: Int = 60
    }

    public struct SSHConfig: Codable {
        public var defaultTimeout: Int = 30
        public var profilesPath: String?
        public var allowPasswordAuth: Bool = false
    }

    public struct InteractiveDetection: Codable {
        public var enabled: Bool = true
        public var customPatterns: [String] = []
    }

    /// Opt-in Streamable HTTP for phone / cloud MCP hosts.
    /// Binds loopback only. The user supplies their own public HTTPS URL
    /// (Cloudflare tunnel, Tailscale Funnel, or a reverse proxy they control).
    public struct Remote: Codable {
        /// Loopback bind. Never listen on 0.0.0.0.
        public var listenPort: Int = 8741
        /// Public origin the user created, e.g. `https://mcp.example.com`.
        /// Used as the OAuth issuer and in metadata. No trailing slash.
        public var publicBaseURL: String?
        /// Warp-routing tools (keystroke / front-tab) stay off unless the user
        /// turns this on. Remote callers should use `execute_pipeline`.
        public var allowKeystrokeTools: Bool = false
        /// Reserved. Parsed from config but not yet enforced (no Mac prompt).
        public var requireMacApproval: Bool = false
    }

    public var terminal: Terminal = Terminal()
    public var security: Security = Security()
    public var output: Output = Output()
    public var history: History = History()
    public var logging: Logging = Logging()
    public var notifications: Notifications = Notifications()
    public var workspace: Workspace = Workspace()
    public var fileWatching: FileWatching = FileWatching()
    public var ssh: SSHConfig = SSHConfig()
    public var interactiveDetection: InteractiveDetection = InteractiveDetection()
    public var remote: Remote = Remote()
    public var port: Int = 9876
    public var autoUpdate: Bool = true
    /// Runtime-resolved safety profile (excluded from CodingKeys / config.json).
    public var activeSafetyProfile: SafetyProfile? = nil

    /// Default configuration
    public static var `default`: Configuration {
        return Configuration()
    }

    public init() {}

    /// Custom decoder added in v6.0.1 to tolerate older on-disk config.json
    /// files that predate one or more top-level schema fields. The
    /// auto-synthesized Codable init uses `decode` (not `decodeIfPresent`)
    /// for every property and fails hard on the first missing key — even
    /// when the property has a Swift-level default value. This decoder
    /// uses `decodeIfPresent ?? <default>` for each top-level field, so
    /// missing keys silently fall back to the in-code defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.terminal = try c.decodeIfPresent(Terminal.self, forKey: .terminal) ?? Terminal()
        self.security = try c.decodeIfPresent(Security.self, forKey: .security) ?? Security()
        self.output = try c.decodeIfPresent(Output.self, forKey: .output) ?? Output()
        self.history = try c.decodeIfPresent(History.self, forKey: .history) ?? History()
        self.logging = try c.decodeIfPresent(Logging.self, forKey: .logging) ?? Logging()
        self.notifications = try c.decodeIfPresent(Notifications.self, forKey: .notifications) ?? Notifications()
        self.workspace = try c.decodeIfPresent(Workspace.self, forKey: .workspace) ?? Workspace()
        self.fileWatching = try c.decodeIfPresent(FileWatching.self, forKey: .fileWatching) ?? FileWatching()
        self.ssh = try c.decodeIfPresent(SSHConfig.self, forKey: .ssh) ?? SSHConfig()
        self.interactiveDetection = try c.decodeIfPresent(InteractiveDetection.self, forKey: .interactiveDetection) ?? InteractiveDetection()
        self.remote = try c.decodeIfPresent(Remote.self, forKey: .remote) ?? Remote()
        self.port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 9876
        self.autoUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? true
    }

    private enum CodingKeys: String, CodingKey {
        case terminal, security, output, history, logging
        case notifications, workspace, fileWatching, ssh
        case interactiveDetection, remote, port, autoUpdate
    }
}

/// Configuration manager for loading and saving config
public class ConfigurationManager {
    private static var configDirectory: URL { AppPaths.configDirectory }
    private static var configFile: URL { configDirectory.appendingPathComponent("config.json") }
    
    private var configuration: Configuration
    private let logger: Logger?
    
    public init(logger: Logger? = nil) {
        self.logger = logger
        self.configuration = ConfigurationManager.load(logger: logger)
    }
    
    /// Get current configuration
    public var current: Configuration {
        return configuration
    }
    
    /// Load configuration from disk
    public static func load(logger: Logger? = nil) -> Configuration {
        // Ensure config directory exists
        AppPaths.ensureConfigDirectory(at: configDirectory)
        
        // Check if config file exists
        if FileManager.default.fileExists(atPath: configFile.path) {
            do {
                let data = try Data(contentsOf: configFile)
                let decoder = JSONDecoder()
                let config = try decoder.decode(Configuration.self, from: data)
                logger?.info("Configuration loaded from \(configFile.path)")
                return config
            } catch {
                logger?.error("Failed to load configuration: \(error)")
                logger?.info("Using default configuration")
            }
        } else {
            logger?.info("No configuration file found, using defaults")
            // Create default config file
            let defaultConfig = Configuration.default
            try? save(configuration: defaultConfig, logger: logger)
        }
        
        return Configuration.default
    }
    
    /// Save configuration to disk
    public static func save(configuration: Configuration, logger: Logger? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(configuration)
        
        try data.write(to: configFile)
        logger?.info("Configuration saved to \(configFile.path)")
    }
    
    /// Update configuration
    public func update(_ block: (inout Configuration) -> Void) throws {
        block(&configuration)
        try ConfigurationManager.save(configuration: configuration, logger: logger)
    }
    
    /// Get configuration directory path
    public static var configDirectoryPath: String {
        return configDirectory.path
    }
    
    /// Initialize configuration with example file
    public static func initializeWithExample(logger: Logger? = nil) throws {
        let exampleConfig = Configuration.default
        
        // Add some example customizations
        var config = exampleConfig
        config.terminal.preferred = "Warp"
        config.security.blockedCommands.append("custom-dangerous-command")
        config.output.timestampFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        
        try save(configuration: config, logger: logger)
        
        // Also create an example file
        let exampleFile = configDirectory.appendingPathComponent("config.example.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: exampleFile)
        
        logger?.info("Created example configuration at \(exampleFile.path)")
    }
    
    /// Validate configuration
    public func validate() -> [String] {
        var errors: [String] = []
        
        // Validate terminal
        if configuration.terminal.fallbackOrder.isEmpty {
            errors.append("Terminal fallback order cannot be empty")
        }
        if ExecutionMode.parse(configuration.terminal.executionMode) == nil {
            errors.append("Terminal executionMode must be 'headless' or 'terminal'")
        }
        
        // Validate security
        if configuration.security.maxCommandLength < 10 {
            errors.append("Maximum command length must be at least 10 characters")
        }
        do {
            _ = try configuration.resolveSafetyProfile()
        } catch {
            errors.append("Safety profile error: \(error.localizedDescription)")
        }
        for pattern in configuration.security.blockedPatterns {
            if (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)) == nil {
                errors.append("Invalid security.blockedPatterns regex: '\(pattern)'")
            }
        }
        for pattern in configuration.security.allowedPatterns {
            if (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)) == nil {
                errors.append("Invalid security.allowedPatterns regex: '\(pattern)'")
            }
        }
        
        // Validate output
        if configuration.output.captureTimeout < 1 {
            errors.append("Capture timeout must be at least 1 second")
        }
        
        if configuration.output.maxOutputSize < 1024 {
            errors.append("Maximum output size must be at least 1KB")
        }
        
        // Validate history
        if configuration.history.retentionDays < 0 {
            errors.append("Retention days cannot be negative")
        }
        
        // Validate port
        if configuration.port < 1024 || configuration.port > 65535 {
            errors.append("Port must be between 1024 and 65535")
        }

        if configuration.remote.listenPort < 1024 || configuration.remote.listenPort > 65535 {
            errors.append("remote.listenPort must be between 1024 and 65535")
        }
        if let base = configuration.remote.publicBaseURL, !base.isEmpty {
            if let url = URL(string: base), let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty {
                if scheme != "https" {
                    errors.append("remote.publicBaseURL must be https (the URL Grok / ChatGPT / Claude will call)")
                }
            } else {
                errors.append("remote.publicBaseURL is not a valid URL")
            }
        }

        // Validate file watching
        if configuration.fileWatching.maxWatchers < 1 || configuration.fileWatching.maxWatchers > 50 {
            errors.append("Max file watchers must be between 1 and 50")
        }
        if configuration.fileWatching.defaultDebounce < 0.1 {
            errors.append("File watcher debounce must be at least 0.1 seconds")
        }
        if configuration.fileWatching.autoExpireMinutes < 1 {
            errors.append("File watcher auto-expire must be at least 1 minute")
        }

        // Validate SSH
        if configuration.ssh.defaultTimeout < 5 || configuration.ssh.defaultTimeout > 300 {
            errors.append("SSH timeout must be between 5 and 300 seconds")
        }

        // Validate notifications
        if configuration.notifications.minimumDuration < 0 {
            errors.append("Notification minimum duration cannot be negative")
        }

        return errors
    }
}

/// Extension for accessing configuration in command handlers
extension Configuration {
    /// Resolve effective safety profile: `--profile` arg > `WCR_PROFILE` env > `config.security.profile`.
    public func resolveSafetyProfile(
        argument: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        profilesDirectory: URL = SafetyProfile.profilesDirectory()
    ) throws -> SafetyProfile {
        if let arg = argument?.trimmingCharacters(in: .whitespacesAndNewlines), !arg.isEmpty {
            return try SafetyProfile.resolve(name: arg, profilesDirectory: profilesDirectory)
        }
        if let env = environment["WCR_PROFILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return try SafetyProfile.resolve(name: env, profilesDirectory: profilesDirectory)
        }
        if let active = activeSafetyProfile {
            return active
        }
        return try SafetyProfile.resolve(name: security.profile, profilesDirectory: profilesDirectory)
    }

    /// Evaluate a command against blocklists, profile denylist, and (when `checkAllowlist`
    /// is true) read-only hazard guards and allowlist rules. Fails closed if the configured
    /// safety profile cannot be resolved.
    public func commandDenialReason(_ rawCommand: String, checkAllowlist: Bool = true) -> String? {
        let profile: SafetyProfile
        if let active = activeSafetyProfile {
            profile = active
        } else {
            do {
                profile = try SafetyProfile.resolve(name: security.profile)
            } catch {
                return "Command blocked: \(error.localizedDescription)"
            }
        }
        return profile.evaluateCommand(rawCommand, security: security, checkAllowlist: checkAllowlist)
    }

    /// Check if a command is blocked by security policy or the active safety profile.
    public func isCommandBlocked(_ rawCommand: String, checkAllowlist: Bool = true) -> Bool {
        return commandDenialReason(rawCommand, checkAllowlist: checkAllowlist) != nil
    }
    
    /// Built-in check for destructive deletes aimed at `/` or the home folder:
    /// `rm` with recursive + force flags (any order, spelling, quoting or
    /// `\rm` escaping) and `find … -delete` / `find … -exec rm`. Targets are
    /// normalised (`/..`, `/tmp/../`, `~`, `$HOME`, `${HOME}`). The blocklist
    /// is a speed bump against mistakes, not a security boundary.
    static func isRecursiveForceRemoveOfRoot(_ command: String) -> Bool {
        let separators: Set<String> = [";", "&&", "||", "|", "&", ";;"]
        let spaced = command.replacingOccurrences(
            of: "([;&|]+)", with: " $1 ", options: .regularExpression
        )
        // Drop shell quoting and escapes: r''m, "rm", \rm all become rm.
        let tokens = spaced.split(whereSeparator: { $0.isWhitespace }).map {
            String($0).replacingOccurrences(of: "[\\\\'\"]", with: "", options: .regularExpression)
        }
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            let name = (tok as NSString).lastPathComponent
            if name == "rm" || name == "find" {
                var recursive = false, force = false, deletes = false, dangerous = false
                var j = i + 1
                while j < tokens.count, !separators.contains(tokens[j]) {
                    let a = tokens[j]
                    if name == "rm" {
                        if a == "--recursive" { recursive = true }
                        else if a == "--force" { force = true }
                        else if a.hasPrefix("-"), !a.hasPrefix("--") {
                            if a.contains("r") || a.contains("R") { recursive = true }
                            if a.contains("f") { force = true }
                        }
                    } else if a == "-delete" || a == "rm" || a.hasSuffix("/rm") {
                        deletes = true
                    }
                    if isDangerousDeleteTarget(a) { dangerous = true }
                    j += 1
                }
                if name == "rm", recursive && force && dangerous { return true }
                if name == "find", deletes && dangerous { return true }
                i = j
            }
            i += 1
        }
        return false
    }

    /// `/`, `/*`, `//`, `/..`, `/tmp/../..`, `~`, `~/`, `~/*`, `$HOME`, `${HOME}/`.
    static func isDangerousDeleteTarget(_ raw: String) -> Bool {
        var t = raw
        for home in ["${HOME}", "$HOME", "~"] where t == home || t.hasPrefix(home + "/") {
            t = "/HOME" + t.dropFirst(home.count)
            break
        }
        guard t.hasPrefix("/") else { return false }
        var parts: [Substring] = []
        for comp in t.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == "." || comp == "*" || comp == ".*" { continue }
            if comp == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(comp)
        }
        if parts.isEmpty { return true }
        return raw != t && parts == ["HOME"]
    }

    /// Check if a command requires confirmation
    public func requiresConfirmation(_ command: String) -> Bool {
        for pattern in security.requireConfirmation {
            if command.contains(pattern) {
                return true
            }
        }
        return false
    }
    
    /// Resolve effective execution mode: per-call arg > WCR_EXECUTION_MODE env > config.terminal.executionMode.
    public func resolveExecutionMode(
        argument: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ExecutionMode {
        if let arg = argument?.trimmingCharacters(in: .whitespacesAndNewlines), !arg.isEmpty {
            guard let parsed = ExecutionMode.parse(arg) else {
                throw ExecutionModeError.invalidMode(arg)
            }
            return parsed
        }
        if let env = environment["WCR_EXECUTION_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            guard let parsed = ExecutionMode.parse(env) else {
                throw ExecutionModeError.invalidMode(env)
            }
            return parsed
        }
        guard let parsed = ExecutionMode.parse(terminal.executionMode) else {
            throw ExecutionModeError.invalidMode(terminal.executionMode)
        }
        return parsed
    }

    /// Get preferred terminal type
    public func getPreferredTerminal() -> TerminalConfig.TerminalType? {
        if terminal.preferred == "auto" {
            return nil // Use auto-detection
        }
        
        return TerminalConfig.TerminalType.allCases.first { 
            $0.rawValue.lowercased() == terminal.preferred.lowercased() 
        }
    }
}
