import Foundation

/// Small POSIX helpers for files that must not be readable by other users.
public enum SecureFile {
    public struct Failure: Error, CustomStringConvertible {
        public let operation: String
        public let code: Int32
        public var description: String { "\(operation): \(String(cString: strerror(code)))" }
    }

    /// Creates `directory` with mode 0700 when missing and tightens it to 0700 when it is ours and looser.
    public static func ensurePrivateDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard stat(directory.path, &info) == 0 else { throw Failure(operation: "stat \(directory.lastPathComponent)", code: errno) }
        if info.st_uid == geteuid(), info.st_mode & 0o777 != 0o700 {
            guard chmod(directory.path, 0o700) == 0 else { throw Failure(operation: "chmod \(directory.lastPathComponent)", code: errno) }
        }
    }

    /// Writes `data` to `url` atomically with mode 0600: a temporary file created 0600 in the same
    /// directory is fsynced and renamed over the destination, so readers never see a partial file and the
    /// content is never visible with looser permissions.
    public static func writePrivately(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(directory)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(operation: "create temporary file", code: errno) }
        var succeeded = false
        defer {
            close(fd)
            if !succeeded { unlink(temporary.path) }
        }
        guard fchmod(fd, 0o600) == 0 else { throw Failure(operation: "chmod temporary file", code: errno) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure(operation: "write", code: errno)
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else { throw Failure(operation: "fsync", code: errno) }
        guard rename(temporary.path, url.path) == 0 else { throw Failure(operation: "rename", code: errno) }
        succeeded = true
    }

    /// POSIX permission bits of `url` (e.g. `0o600`), or nil when it does not exist.
    public static func mode(of url: URL) -> mode_t? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return info.st_mode & 0o777
    }
}
