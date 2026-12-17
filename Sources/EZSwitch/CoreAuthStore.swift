import Darwin
import Foundation

/// 私有凭据目录：目录 0700、文件 0600、属主必须是当前用户。
///
/// - 目录本身若是符号链接（或不是目录）直接拒绝；文件用 `openat(O_NOFOLLOW)` 打开，不跟随符号链接。
/// - 读取要求：普通文件、属主为当前用户、无 group/other 权限、单一硬链接、不超过 1 MiB。
/// - 写入：同目录 `O_EXCL` 临时文件(0600) → fsync → `renameat` 原子替换；rename 会替换而不是写穿
///   同名符号链接。
/// - 已存在但权限过宽/属主不对的目录或文件一律抛 `.unsafeStorage`，绝不静默 chmod 非本模块创建的内容；
///   请使用专用子目录（如 `…/EZSwitch/auth`），由本类创建。
struct CoreAuthPrivateDirectory: Sendable {
    static let maxFileBytes = 1 << 20
    /// B 端（或本机客户端）默认的单凭据文件名。
    static let clientCredentialName = "core-credential.json"

    let url: URL

    private init(url: URL) { self.url = url }

    /// 创建（如需）并校验。父目录按需创建，叶子目录以 0700 创建。
    static func openOrCreate(_ url: URL) throws -> CoreAuthPrivateDirectory {
        let path = url.path
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            throw CoreAuthError.storage("create parent directory: \(error.localizedDescription)")
        }
        var created = false
        if Darwin.mkdir(path, 0o700) == 0 {
            created = true
        } else if errno != EEXIST {
            throw CoreAuthError.storage("mkdir errno \(errno)")
        }
        let directory = CoreAuthPrivateDirectory(url: URL(fileURLWithPath: path, isDirectory: true))
        // 仅对本次新建的目录抹平 umask；既有目录必须自己已是 0700。
        try directory.withDirectory(fixPermissions: created) { _ in }
        return directory
    }

    /// 只读打开；目录不存在返回 nil。
    static func open(_ url: URL) throws -> CoreAuthPrivateDirectory? {
        let path = url.path
        var info = stat()
        if Darwin.lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw CoreAuthError.storage("lstat errno \(errno)")
        }
        let directory = CoreAuthPrivateDirectory(url: URL(fileURLWithPath: path, isDirectory: true))
        try directory.withDirectory(fixPermissions: false) { _ in }
        return directory
    }

    // MARK: 文件操作

    func readFile(_ name: String) throws -> Data? {
        try Self.validate(name: name)
        return try withDirectory(fixPermissions: false) { directoryFD in
            let fd = Darwin.openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                switch errno {
                case ENOENT: return nil
                case ELOOP: throw CoreAuthError.unsafeStorage("\(name) is a symlink")
                default: throw CoreAuthError.storage("open \(name) errno \(errno)")
                }
            }
            defer { Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else { throw CoreAuthError.storage("fstat \(name) errno \(errno)") }
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
                throw CoreAuthError.unsafeStorage("\(name) is not a regular file")
            }
            guard info.st_uid == geteuid() else { throw CoreAuthError.unsafeStorage("\(name) not owned by current user") }
            guard (info.st_mode & 0o077) == 0 else { throw CoreAuthError.unsafeStorage("\(name) permissions too open") }
            guard info.st_nlink == 1 else { throw CoreAuthError.unsafeStorage("\(name) has multiple hard links") }
            guard info.st_size <= Self.maxFileBytes else { throw CoreAuthError.unsafeStorage("\(name) too large") }

            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw CoreAuthError.storage("read \(name) errno \(errno)")
                }
                if count == 0 { break }
                result.append(buffer, count: count)
                guard result.count <= Self.maxFileBytes else { throw CoreAuthError.unsafeStorage("\(name) too large") }
            }
            return result
        }
    }

    func writeFile(_ name: String, _ data: Data) throws {
        try Self.validate(name: name)
        try withDirectory(fixPermissions: false) { directoryFD in
            let temporary = ".\(name).\(CoreAuthEncoding.base64URL(CoreAuthRandom.bytes(9))).tmp"
            let fd = Darwin.openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CoreAuthError.storage("create temp file errno \(errno)") }
            var fdOpen = true
            var committed = false
            defer {
                if fdOpen { Darwin.close(fd) }
                if !committed { _ = Darwin.unlinkat(directoryFD, temporary, 0) }
            }
            guard Darwin.fchmod(fd, 0o600) == 0 else { throw CoreAuthError.storage("fchmod errno \(errno)") }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw CoreAuthError.storage("write errno \(errno)")
                    }
                    offset += written
                }
            }
            guard Darwin.fsync(fd) == 0 else { throw CoreAuthError.storage("fsync errno \(errno)") }
            fdOpen = false
            guard Darwin.close(fd) == 0 else { throw CoreAuthError.storage("close errno \(errno)") }
            guard Darwin.renameat(directoryFD, temporary, directoryFD, name) == 0 else {
                throw CoreAuthError.storage("rename errno \(errno)")
            }
            committed = true
            _ = Darwin.fsync(directoryFD)
        }
    }

    func removeFile(_ name: String) throws {
        try Self.validate(name: name)
        try withDirectory(fixPermissions: false) { directoryFD in
            if Darwin.unlinkat(directoryFD, name, 0) != 0, errno != ENOENT {
                throw CoreAuthError.storage("unlink \(name) errno \(errno)")
            }
        }
    }

    // MARK: 凭据便捷方法（B 端存放自己的 token；本机客户端存放/读取 local 凭据）

    func loadCredential(named name: String = Self.clientCredentialName) throws -> CoreAuthCredential? {
        guard let data = try readFile(name) else { return nil }
        do {
            let credential = try CoreAuthJSON.decode(CoreAuthCredential.self, from: data)
            try credential.validate()
            return credential
        } catch let error as CoreAuthError {
            throw error
        } catch {
            throw CoreAuthError.malformed("credential file \(name)")
        }
    }

    func saveCredential(_ credential: CoreAuthCredential, named name: String = Self.clientCredentialName) throws {
        try credential.validate()
        try writeFile(name, try CoreAuthJSON.encode(credential))
    }

    // MARK: 内部

    private static func validate(name: String) throws {
        guard (1...64).contains(name.utf8.count), name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw CoreAuthError.storage("invalid file name")
        }
    }

    private func withDirectory<T>(fixPermissions: Bool, _ body: (Int32) throws -> T) throws -> T {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ELOOP, ENOTDIR: throw CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")
            default: throw CoreAuthError.storage("open directory errno \(errno)")
            }
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { throw CoreAuthError.storage("fstat directory errno \(errno)") }
        guard info.st_uid == geteuid() else { throw CoreAuthError.unsafeStorage("auth directory not owned by current user") }
        if fixPermissions {
            guard Darwin.fchmod(fd, 0o700) == 0 else { throw CoreAuthError.storage("fchmod directory errno \(errno)") }
            info.st_mode = (info.st_mode & ~0o777) | 0o700
        }
        guard (info.st_mode & 0o077) == 0 else { throw CoreAuthError.unsafeStorage("auth directory permissions too open") }
        return try body(fd)
    }
}
