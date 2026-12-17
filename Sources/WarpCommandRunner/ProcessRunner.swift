import Foundation
import Logging
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Shared process execution
//
// runProcess() spawns each child in its own POSIX process group
// (POSIX_SPAWN_SETPGROUP) with FD 0 redirected to /dev/null (so headless
// commands never steal bytes from the MCP stdio JSON-RPC stream), drains
// stdout/stderr concurrently off the Swift cooperative pool with a memory cap,
// and on timeout signals the entire process group (-pgid) with SIGTERM -> SIGKILL
// so compound commands and pipelines never hang drainGroup.wait() or leak
// orphaned grandchildren.

/// Result of a completed (or timed-out) process run.
struct ProcessRunnerResult {
    let stdout: String
    let stderr: String
    let exitCode: Int32
    /// True when the process was killed because it exceeded the timeout.
    let timedOut: Bool
    let stdoutTruncated: Bool
    let stderrTruncated: Bool

    init(
        stdout: String,
        stderr: String,
        exitCode: Int32,
        timedOut: Bool,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
    }
}

/// Small lock-protected box for values shared between GCD threads.
private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

/// Read a pipe FD until EOF, retrying reads interrupted by EINTR.
/// Always drains to EOF so the child never stalls on a full pipe, while
/// optionally capping in-memory retention at `maxBytes`.
func readPipeToEOF(fd: Int32, maxBytes: Int? = nil) -> (data: Data, truncated: Bool) {
    var data = Data()
    var truncated = false
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            if let limit = maxBytes {
                let remaining = limit - data.count
                if remaining > 0 {
                    let take = min(count, remaining)
                    data.append(contentsOf: buffer[0..<take])
                    if take < count { truncated = true }
                } else {
                    truncated = true
                }
            } else {
                data.append(contentsOf: buffer[0..<count])
            }
        } else if count < 0 && errno == EINTR {
            continue
        } else {
            return (data, truncated)
        }
    }
}

/// Read a FileHandle until EOF, retrying EINTR.
func readToEndOfFile(_ handle: FileHandle) -> Data {
    readPipeToEOF(fd: handle.fileDescriptor, maxBytes: nil).data
}

/// Default grace period between SIGTERM and SIGKILL on timeout.
private let killGracePeriod: TimeInterval = 0.5

/// Extract POSIX wait status into a shell-compatible exit code.
private func decodeWaitStatus(_ status: Int32) -> Int32 {
    let sig = status & 0x7f
    if sig == 0 {
        return (status >> 8) & 0xff
    }
    return 128 + sig
}

/// Build a null-terminated C string array; caller frees each non-nil entry.
private func makeCStringArray(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
    strings.map { strdup($0) } + [nil]
}

private func freeCStringArray(_ array: inout [UnsafeMutablePointer<CChar>?]) {
    for ptr in array {
        if let ptr { free(ptr) }
    }
    array.removeAll()
}

/// Spawn a child executable into its own POSIX process group (`pgid == pid`)
/// with stdin redirected to `/dev/null` and stdout/stderr either piped or
/// directed to `/dev/null`.
private func spawnInOwnProcessGroup(
    executablePath: String,
    arguments: [String],
    currentDirectory: String? = nil,
    environment: [String: String]? = nil,
    stdoutWriteFD: Int32? = nil,
    stderrWriteFD: Int32? = nil,
    closeInChildFDs: [Int32] = []
) throws -> pid_t {
    let devNull = open("/dev/null", O_RDWR)
    guard devNull >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
    }
    defer { close(devNull) }

    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }

    var spawnExecutable = executablePath
    var spawnArgv = [executablePath] + arguments

    if let dir = currentDirectory {
        #if os(macOS)
        let chdirRC = posix_spawn_file_actions_addchdir_np(&actions, dir)
        if chdirRC != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: chdirRC) ?? .ENOENT)
        }
        #else
        spawnExecutable = "/bin/sh"
        spawnArgv = ["/bin/sh", "-c", #"cd "$1" && shift && exec "$@""#, "_", dir, executablePath] + arguments
        #endif
    }

    posix_spawn_file_actions_adddup2(&actions, devNull, STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stdoutWriteFD ?? devNull, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stderrWriteFD ?? devNull, STDERR_FILENO)
    if devNull > STDERR_FILENO {
        posix_spawn_file_actions_addclose(&actions, devNull)
    }
    for fd in closeInChildFDs where fd > STDERR_FILENO {
        posix_spawn_file_actions_addclose(&actions, fd)
    }

    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
    posix_spawnattr_setpgroup(&attr, 0)

    let envDict = environment ?? ProcessInfo.processInfo.environment
    var cArgv = makeCStringArray(spawnArgv)
    var cEnvp = makeCStringArray(envDict.map { "\($0.key)=\($0.value)" })
    defer {
        freeCStringArray(&cArgv)
        freeCStringArray(&cEnvp)
    }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, spawnExecutable, &actions, &attr, &cArgv, &cEnvp)
    if rc != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .ENOEXEC)
    }
    return pid
}

/// Handle for a background child running in its own POSIX process group
/// (used by headless `execute_with_streaming`). Ensures atomic process-group
/// termination and reaping without leaking zombies or grandchildren.
final class ProcessGroupHandle: @unchecked Sendable {
    let pid: pid_t
    private let lock = NSLock()
    private var reaped = false
    private var cachedExitCode: Int32?

    init(
        executablePath: String,
        arguments: [String],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil
    ) throws {
        self.pid = try spawnInOwnProcessGroup(
            executablePath: executablePath,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            stdoutWriteFD: nil,
            stderrWriteFD: nil,
            closeInChildFDs: []
        )
    }

    /// Non-blocking poll; returns `true` while the leader process has not exited.
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        if reaped { return false }
        var status: Int32 = 0
        let res = waitpid(pid, &status, WNOHANG)
        if res == pid || (res < 0 && errno == ECHILD) {
            reaped = true
            cachedExitCode = res == pid ? decodeWaitStatus(status) : -1
            return false
        }
        return true
    }

    var exitCode: Int32? {
        _ = isRunning
        lock.lock()
        defer { lock.unlock() }
        return cachedExitCode
    }

    /// Terminate the entire process group (`-pid`) with SIGTERM then SIGKILL,
    /// and reap the leader so no zombie or orphan grandchildren remain.
    func terminateGroup(graceSeconds: TimeInterval = 0.25) {
        _ = kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(graceSeconds)
        while Date() < deadline {
            if !isRunning {
                // Still sweep any remaining background members of the group.
                _ = kill(-pid, SIGKILL)
                return
            }
            usleep(20_000)
        }
        _ = kill(-pid, SIGKILL)
        lock.lock()
        let alreadyReaped = reaped
        lock.unlock()
        if !alreadyReaped {
            var status: Int32 = 0
            while true {
                let res = waitpid(pid, &status, 0)
                if res < 0 && errno == EINTR { continue }
                lock.lock()
                reaped = true
                if res == pid {
                    cachedExitCode = decodeWaitStatus(status)
                }
                lock.unlock()
                break
            }
        }
    }
}

/// Run an external process safely in its own POSIX process group.
///
/// - Stdin is redirected to `/dev/null` (never reads MCP JSON-RPC stdin).
/// - Pipes are drained concurrently with optional memory cap (no 64 KB deadlock).
/// - The wait happens on a GCD thread, never the Swift cooperative pool.
/// - `timeout` (seconds) sends SIGTERM, then SIGKILL to the entire process group (`-pid`).
///
/// Throws only if the process fails to launch.
func runProcess(
    executablePath: String,
    arguments: [String],
    currentDirectory: String? = nil,
    environment: [String: String]? = nil,
    timeout: TimeInterval? = nil,
    maxOutputBytes: Int? = nil
) async throws -> ProcessRunnerResult {
    return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try runProcessBlocking(
                    executablePath: executablePath,
                    arguments: arguments,
                    currentDirectory: currentDirectory,
                    environment: environment,
                    timeout: timeout,
                    maxOutputBytes: maxOutputBytes
                )
                continuation.resume(returning: result)
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Blocking core of runProcess. Safe to call from a GCD thread or other
/// non-cooperative context; never call this directly from an async handler.
func runProcessBlocking(
    executablePath: String,
    arguments: [String],
    currentDirectory: String? = nil,
    environment: [String: String]? = nil,
    timeout: TimeInterval? = nil,
    maxOutputBytes: Int? = nil
) throws -> ProcessRunnerResult {
    var outFds: [Int32] = [-1, -1]
    var errFds: [Int32] = [-1, -1]
    guard pipe(&outFds) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
    }
    guard pipe(&errFds) == 0 else {
        let err = errno
        close(outFds[0]); close(outFds[1])
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EMFILE)
    }

    let pid: pid_t
    do {
        pid = try spawnInOwnProcessGroup(
            executablePath: executablePath,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            stdoutWriteFD: outFds[1],
            stderrWriteFD: errFds[1],
            closeInChildFDs: [outFds[0], outFds[1], errFds[0], errFds[1]]
        )
    } catch {
        close(outFds[0]); close(outFds[1])
        close(errFds[0]); close(errFds[1])
        throw error
    }

    // Close write ends in the parent immediately so EOF arrives once child group exits.
    close(outFds[1])
    close(errFds[1])

    let outReadFD = outFds[0]
    let errReadFD = errFds[0]

    let stdoutBox = Locked((data: Data(), truncated: false))
    let stderrBox = Locked((data: Data(), truncated: false))
    let timedOut = Locked(false)
    let exited = Locked(false)

    // Drain both pipes concurrently so the child can never block on a full pipe buffer.
    let drainGroup = DispatchGroup()
    drainGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer { close(outReadFD); drainGroup.leave() }
        stdoutBox.value = readPipeToEOF(fd: outReadFD, maxBytes: maxOutputBytes)
    }
    drainGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer { close(errReadFD); drainGroup.leave() }
        stderrBox.value = readPipeToEOF(fd: errReadFD, maxBytes: maxOutputBytes)
    }

    // Timeout watchdog: signal the ENTIRE process group (-pid) so grandchildren
    // cannot survive and keep pipe write FDs open.
    var watchdog: DispatchWorkItem?
    if let timeout = timeout, timeout > 0 {
        let item = DispatchWorkItem {
            guard !exited.value else { return }
            timedOut.value = true
            _ = kill(-pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + killGracePeriod) {
                // Always send SIGKILL to the process group if timeout fired to sweep
                // any grandchild that ignored SIGTERM even if the leader exited.
                _ = kill(-pid, SIGKILL)
            }
        }
        watchdog = item
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)
    }

    var status: Int32 = 0
    while true {
        let res = waitpid(pid, &status, 0)
        if res < 0 && errno == EINTR { continue }
        break
    }
    exited.value = true
    watchdog?.cancel()

    if timedOut.value {
        // Ensure no grandchild holds stdout/stderr pipe FDs open past the timeout.
        _ = kill(-pid, SIGKILL)
    }

    drainGroup.wait()

    let out = stdoutBox.value
    let err = stderrBox.value
    return ProcessRunnerResult(
        stdout: String(decoding: out.data, as: UTF8.self),
        stderr: String(decoding: err.data, as: UTF8.self),
        exitCode: decodeWaitStatus(status),
        timedOut: timedOut.value,
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated
    )
}
