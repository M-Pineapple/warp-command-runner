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
// commands never steal bytes from the MCP stdio JSON-RPC stream), sets
// FD_CLOEXEC on all parent pipe FDs (preventing concurrent-spawn FD leaks),
// drains stdout/stderr concurrently off the Swift cooperative pool with a
// memory cap, and uses waitid(..., WNOWAIT) + synchronized SIGTERM/SIGKILL
// against -pgid so compound commands, pipelines, and backgrounded grandchildren
// cannot hang drainGroup.wait(), leak orphans, or trigger PID-reuse signals.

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

/// Synchronised watchdog/reap state for a single process group.
/// Keeps `reaped`, `timedOut`, and the grace-period `SIGKILL` work item under
/// one lock so `kill(-pid, ...)` can never fire after `waitpid` reaps `pid`.
private final class WatchdogState: @unchecked Sendable {
    private let lock = NSLock()
    private var reaped = false
    private var _timedOut = false
    private var graceItem: DispatchWorkItem?

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _timedOut
    }

    /// Fire initial timeout SIGTERM if not yet reaped, and schedule cancellable SIGKILL.
    func triggerTimeout(pid: pid_t, gracePeriod: TimeInterval) {
        lock.lock()
        guard !reaped else {
            lock.unlock()
            return
        }
        _timedOut = true
        _ = kill(-pid, SIGTERM)
        let killWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillActive = !self.reaped
            if stillActive {
                _ = kill(-pid, SIGKILL)
            }
            self.lock.unlock()
        }
        graceItem = killWork
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + gracePeriod, execute: killWork)
    }

    /// Send an immediate SIGKILL sweep to `-pid` while `pid` is still unreaped
    /// (for example when a backgrounded grandchild kept pipes open past timeout).
    func sweepGroupBeforeReap(pid: pid_t, markTimedOut: Bool) {
        lock.lock()
        guard !reaped else {
            lock.unlock()
            return
        }
        if markTimedOut {
            _timedOut = true
        }
        graceItem?.cancel()
        graceItem = nil
        _ = kill(-pid, SIGKILL)
        lock.unlock()
    }

    /// Cancel any pending grace SIGKILL and mark `pid` reaped before `waitpid`
    /// releases the PID back to the OS.
    func markReaping() {
        lock.lock()
        reaped = true
        graceItem?.cancel()
        graceItem = nil
        lock.unlock()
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

/// Create a pipe with FD_CLOEXEC set on both descriptors so concurrent spawns
/// cannot inherit another call's pipe ends.
private let pipeCreateLock = NSLock()

#if canImport(Glibc)
@_silgen_name("pipe2")
private func c_pipe2(_ fds: UnsafeMutablePointer<Int32>, _ flags: Int32) -> Int32

private func siginfoPid(_ info: siginfo_t) -> pid_t {
    info._sifields._sigchld.si_pid
}
#else
private func siginfoPid(_ info: siginfo_t) -> pid_t {
    info.si_pid
}
#endif

private func makeCloexecPipe() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    #if canImport(Glibc)
    guard c_pipe2(&fds, O_CLOEXEC) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
    }
    return (fds[0], fds[1])
    #else
    pipeCreateLock.lock()
    defer { pipeCreateLock.unlock() }
    guard pipe(&fds) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
    }
    if fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0 {
        let err = errno
        close(fds[0]); close(fds[1])
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EBADF)
    }
    return (fds[0], fds[1])
    #endif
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
/// with stdin redirected to `/dev/null`, non-target FDs closed on exec, and
/// stdout/stderr either piped or directed to `/dev/null`.
private func spawnInOwnProcessGroup(
    executablePath: String,
    arguments: [String],
    currentDirectory: String? = nil,
    environment: [String: String]? = nil,
    stdoutWriteFD: Int32? = nil,
    stderrWriteFD: Int32? = nil,
    closeInChildFDs: [Int32] = []
) throws -> pid_t {
    let devNull = open("/dev/null", O_RDWR | O_CLOEXEC)
    guard devNull >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
    }
    defer { close(devNull) }

    #if canImport(Darwin)
    var actions: posix_spawn_file_actions_t? = nil
    var attr: posix_spawnattr_t? = nil
    #else
    var actions = posix_spawn_file_actions_t()
    var attr = posix_spawnattr_t()
    #endif

    let initActionsRC = posix_spawn_file_actions_init(&actions)
    if initActionsRC != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: initActionsRC) ?? .ENOMEM)
    }
    defer { posix_spawn_file_actions_destroy(&actions) }

    let initAttrRC = posix_spawnattr_init(&attr)
    if initAttrRC != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: initAttrRC) ?? .ENOMEM)
    }
    defer { posix_spawnattr_destroy(&attr) }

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
        spawnArgv = ["/bin/sh", "-c", #"cd -- "$1" && shift && exec "$@""#, "_", dir, executablePath] + arguments
        #endif
    }

    // adddup2 clears FD_CLOEXEC on target descriptors 0, 1, 2 in the child.
    posix_spawn_file_actions_adddup2(&actions, devNull, STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stdoutWriteFD ?? devNull, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stderrWriteFD ?? devNull, STDERR_FILENO)
    if devNull > STDERR_FILENO {
        posix_spawn_file_actions_addclose(&actions, devNull)
    }
    for fd in closeInChildFDs where fd > STDERR_FILENO {
        posix_spawn_file_actions_addclose(&actions, fd)
    }

    #if os(macOS)
    let spawnFlags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
    #else
    let spawnFlags = Int16(POSIX_SPAWN_SETPGROUP)
    #endif
    posix_spawnattr_setflags(&attr, spawnFlags)
    posix_spawnattr_setpgroup(&attr, 0)

    let envDict = environment ?? ProcessInfo.processInfo.environment
    var cArgv = makeCStringArray(spawnArgv)
    var cEnvp = makeCStringArray(envDict.map { "\($0.key)=\($0.value)" })
    defer {
        freeCStringArray(&cArgv)
        freeCStringArray(&cEnvp)
    }

    var pid: pid_t = 0
    #if os(macOS)
    // Serialise with makeCloexecPipe on Darwin to eliminate the brief pipe()->fcntl() window.
    pipeCreateLock.lock()
    let rc = posix_spawn(&pid, spawnExecutable, &actions, &attr, &cArgv, &cEnvp)
    pipeCreateLock.unlock()
    #else
    let rc = posix_spawn(&pid, spawnExecutable, &actions, &attr, &cArgv, &cEnvp)
    #endif
    if rc != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .ENOEXEC)
    }
    return pid
}

/// Handle for a background child running in its own POSIX process group
/// (used by headless `execute_with_streaming`). Ensures atomic process-group
/// termination and reaping without leaking zombies, grandchildren, or
/// signalling recycled PIDs.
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
    /// Safe to call repeatedly: never signals after `pid` has been reaped.
    func terminateGroup(graceSeconds: TimeInterval = 0.25) {
        lock.lock()
        if reaped {
            lock.unlock()
            return
        }
        _ = kill(-pid, SIGTERM)
        lock.unlock()

        let deadline = Date().addingTimeInterval(graceSeconds)
        while Date() < deadline {
            lock.lock()
            if reaped {
                lock.unlock()
                return
            }
            var info = siginfo_t()
            let peek = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            let exitedNow = (peek == 0 && siginfoPid(info) == pid)
            let noChild = (peek < 0 && errno == ECHILD)
            if noChild {
                reaped = true
            }
            lock.unlock()
            if noChild { return }
            if exitedNow { break }
            usleep(20_000)
        }

        // Sweep any remaining grandchildren BEFORE waitpid releases `pid` back to OS.
        lock.lock()
        if reaped {
            lock.unlock()
            return
        }
        _ = kill(-pid, SIGKILL)
        reaped = true
        lock.unlock()

        var status: Int32 = 0
        while true {
            let res = waitpid(pid, &status, 0)
            if res < 0 && errno == EINTR { continue }
            if res == pid {
                lock.lock()
                cachedExitCode = decodeWaitStatus(status)
                lock.unlock()
            }
            break
        }
    }
}

/// Run an external process safely in its own POSIX process group.
///
/// - Stdin is redirected to `/dev/null` (never reads MCP JSON-RPC stdin).
/// - All parent pipe FDs use `FD_CLOEXEC` (no concurrent-spawn FD inheritance).
/// - Pipes are drained concurrently with optional memory cap (no 64 KB deadlock).
/// - The wait happens on a GCD thread, never the Swift cooperative pool.
/// - `timeout` (seconds) sends SIGTERM, then SIGKILL to the entire process group
///   (`-pid`) before reaping `pid` (no PID-reuse hazard, no backgrounded-grandchild hang).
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
    let outPipe = try makeCloexecPipe()
    let errPipe: (readFD: Int32, writeFD: Int32)
    do {
        errPipe = try makeCloexecPipe()
    } catch {
        close(outPipe.readFD); close(outPipe.writeFD)
        throw error
    }

    let pid: pid_t
    do {
        pid = try spawnInOwnProcessGroup(
            executablePath: executablePath,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            stdoutWriteFD: outPipe.writeFD,
            stderrWriteFD: errPipe.writeFD,
            closeInChildFDs: [outPipe.readFD, outPipe.writeFD, errPipe.readFD, errPipe.writeFD]
        )
    } catch {
        close(outPipe.readFD); close(outPipe.writeFD)
        close(errPipe.readFD); close(errPipe.writeFD)
        throw error
    }

    // Close write ends in the parent immediately so EOF arrives once child group exits.
    close(outPipe.writeFD)
    close(errPipe.writeFD)

    let outReadFD = outPipe.readFD
    let errReadFD = errPipe.readFD
    let startTime = Date()

    let stdoutBox = Locked((data: Data(), truncated: false))
    let stderrBox = Locked((data: Data(), truncated: false))
    let watchdogState = WatchdogState()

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

    // Timeout watchdog: signal the ENTIRE process group (-pid) while `pid` is unreaped.
    var watchdog: DispatchWorkItem?
    if let timeout = timeout, timeout > 0 {
        let item = DispatchWorkItem {
            watchdogState.triggerTimeout(pid: pid, gracePeriod: killGracePeriod)
        }
        watchdog = item
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)
    }

    // Wait for leader exit WITHOUT reaping (`WNOWAIT`) so `pid` cannot be
    // recycled while we finish draining or sweeping backgrounded grandchildren.
    var info = siginfo_t()
    while true {
        let res = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
        if res < 0 && errno == EINTR { continue }
        break
    }

    if watchdogState.timedOut {
        // Timeout already fired: sweep any surviving grandchildren now so pipes close immediately.
        watchdog?.cancel()
        watchdogState.sweepGroupBeforeReap(pid: pid, markTimedOut: true)
        drainGroup.wait()
    } else if let timeout = timeout, timeout > 0 {
        // Leader exited before timeout, but a backgrounded grandchild (e.g. `sleep 30 &`)
        // might still hold stdout/stderr pipe FDs open. Wait only up to the remaining budget.
        let elapsed = Date().timeIntervalSince(startTime)
        let remaining = max(0.0, timeout - elapsed)
        let drainOutcome = drainGroup.wait(timeout: .now() + remaining)
        watchdog?.cancel()
        if drainOutcome == .timedOut {
            watchdogState.sweepGroupBeforeReap(pid: pid, markTimedOut: true)
            drainGroup.wait()
        }
    } else {
        watchdog?.cancel()
        drainGroup.wait()
    }

    // Cancel any pending grace SIGKILL and lock out future signals BEFORE waitpid
    // releases `pid` back to the OS.
    watchdogState.markReaping()
    var status: Int32 = 0
    while true {
        let res = waitpid(pid, &status, 0)
        if res < 0 && errno == EINTR { continue }
        break
    }

    let out = stdoutBox.value
    let err = stderrBox.value
    return ProcessRunnerResult(
        stdout: String(decoding: out.data, as: UTF8.self),
        stderr: String(decoding: err.data, as: UTF8.self),
        exitCode: decodeWaitStatus(status),
        timedOut: watchdogState.timedOut,
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated
    )
}
