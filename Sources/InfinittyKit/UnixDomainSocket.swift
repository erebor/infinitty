import Darwin
import Foundation

/// Bind a UNIX-domain socket so it is never world-readable between `bind` and
/// `chmod`. Default umask 022 otherwise leaves the path at 0755 in sticky `/tmp`.
enum UnixDomainSocket {
    static func bindListen(path: String, backlog: Int32 = 16) -> Int32? {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let filled = withUnsafeMutablePointer(to: &addr.sun_path) { tuple -> Bool in
            tuple.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                let bytes = Array(path.utf8)
                guard bytes.count < capacity else { return false }
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
                return true
            }
        }
        guard filled else {
            close(fd)
            return nil
        }

        let previousMask = umask(0o177)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        umask(previousMask)
        guard bound == 0, listen(fd, backlog) == 0 else {
            close(fd)
            unlink(path)
            return nil
        }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }
}
