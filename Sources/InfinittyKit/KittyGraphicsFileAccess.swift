import Darwin
import Foundation

/// Kitty `t=f` / `t=t` file transmission. Paths are resolved *before* any
/// prefix check so `/tmp/../Users/...` cannot read or delete outside temp.
enum KittyGraphicsFileAccess {
    static func isTrustedTemporaryFile(at path: String) -> Bool {
        resolvedTrustedURL(for: path) != nil
    }

    static func readFile(
        at path: String,
        deleteAfter: Bool,
        maxBytes: Int
    ) -> Data? {
        guard let url = resolvedTrustedURL(for: path) else { return nil }
        let fd = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size > 0, size <= maxBytes else { return nil }

        var data = Data(count: size)
        let readCount = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return read(fd, base, size)
        }
        guard readCount == size else { return nil }

        if deleteAfter {
            var fdInfo = stat()
            var pathInfo = stat()
            if fstat(fd, &fdInfo) == 0,
               url.path.withCString({ stat($0, &pathInfo) }) == 0,
               fdInfo.st_dev == pathInfo.st_dev,
               fdInfo.st_ino == pathInfo.st_ino {
                unlink(url.path)
            }
        }
        return data
    }

    private static func resolvedTrustedURL(for path: String) -> URL? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        let resolved = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let resolvedPath = resolved.path
        return trustedRoots().contains(where: { root in
            resolvedPath == root || resolvedPath.hasPrefix(root + "/")
        }) ? resolved : nil
    }

    private static func trustedRoots() -> [String] {
        let fileManager = FileManager.default
        var roots = [
            URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().standardizedFileURL.path,
            URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().standardizedFileURL.path,
            URL(fileURLWithPath: "/private/var/folders").resolvingSymlinksInPath()
                .standardizedFileURL.path,
            fileManager.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
        ]
        if let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpdir.isEmpty {
            roots.append(
                URL(fileURLWithPath: tmpdir).resolvingSymlinksInPath().standardizedFileURL.path)
        }
        return roots
    }
}
