#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Cross-platform POSIX helpers for owner-only file creation and atomic writes
/// without a world-readable umask window before `chmod`.
enum SecureFileIO {

    /// Write `data` to a private `O_CREAT | O_EXCL | O_NOFOLLOW` temp file
    /// created directly with `mode` (default `0600`), `fchmod`, `fsync`, close,
    /// and atomically `rename(2)` it onto `url`.
    static func writeAtomicallyOwnerOnly(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let tmpPath = tmpURL.path

        let fd = openPOSIX(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            throw posixError()
        }

        var closed = false
        var renamed = false
        defer {
            if !closed {
                _ = closePOSIX(fd)
            }
            if !renamed {
                _ = unlinkPOSIX(tmpPath)
            }
        }

        guard fchmodPOSIX(fd, mode) == 0 else {
            throw posixError()
        }

        try writeAll(fd: fd, data: data)

        while fsyncPOSIX(fd) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw posixError(err)
        }

        closed = true
        if closePOSIX(fd) != 0 {
            throw posixError()
        }

        guard renamePOSIX(tmpPath, url.path) == 0 else {
            throw posixError()
        }
        renamed = true
    }

    /// Append `data` to `url`, creating it directly with `mode` (default `0600`)
    /// and refusing to follow a symlink at the destination path (`O_NOFOLLOW`).
    static func appendOwnerOnly(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fd = openPOSIX(url.path, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            throw posixError()
        }
        defer {
            _ = closePOSIX(fd)
        }

        try writeAll(fd: fd, data: data)
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            let total = rawBuffer.count
            while offset < total {
                let written = writePOSIX(fd, baseAddress.advanced(by: offset), total - offset)
                if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw posixError(err)
                }
                if written == 0 {
                    throw POSIXError(.EIO)
                }
                offset += written
            }
        }
    }

    private static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func openPOSIX(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.open(path, flags, mode)
        #else
        return Glibc.open(path, flags, mode)
        #endif
    }

    private static func closePOSIX(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }

    private static func writePOSIX(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buf, count)
        #else
        return Glibc.write(fd, buf, count)
        #endif
    }

    private static func fsyncPOSIX(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.fsync(fd)
        #else
        return Glibc.fsync(fd)
        #endif
    }

    private static func fchmodPOSIX(_ fd: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.fchmod(fd, mode)
        #else
        return Glibc.fchmod(fd, mode)
        #endif
    }

    private static func renamePOSIX(_ old: String, _ new: String) -> Int32 {
        #if canImport(Darwin)
        return Darwin.rename(old, new)
        #else
        return Glibc.rename(old, new)
        #endif
    }

    private static func unlinkPOSIX(_ path: String) -> Int32 {
        #if canImport(Darwin)
        return Darwin.unlink(path)
        #else
        return Glibc.unlink(path)
        #endif
    }
}
