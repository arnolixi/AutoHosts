import Foundation
import Darwin

/// Used only with fixed system locations by the helper. Tests use an isolated directory.
struct FileTransaction {
    let hosts: URL
    let backups: URL

    func read() throws -> Data {
        let fd = open(hosts.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= HostsDocument.limit else {
            throw HostsError("hosts 不是可安全更新的普通文件。")
        }
        let data = try handle.read(upToCount: HostsDocument.limit + 1) ?? Data()
        guard data.count <= HostsDocument.limit else { throw HostsError("hosts 文件过大。") }
        return data
    }

    func apply(_ request: ApplyRequest) throws -> Data {
        let before = try read()
        let after = try HostsDocument(before).render(request)
        guard after != before else { return before }
        try prepareBackups()
        // Key the undo snapshot by the resulting file. A failed write cannot consume the current undo.
        let undo = backups.appendingPathComponent(digest(after))
        try before.write(to: undo, options: .atomic)
        try replace(before: before, after: after, validUntil: request.validUntil)
        if let files = try? FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent != undo.lastPathComponent && file.lastPathComponent.count == 64 {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return after
    }

    func restore(expected: String, validUntil: Date? = nil) throws -> Data {
        let current = try read()
        guard digest(current) == expected else { throw HostsError("hosts 已发生变化，请重新载入。") }
        let undo = backups.appendingPathComponent(expected)
        guard FileManager.default.fileExists(atPath: undo.path) else {
            throw HostsError("当前版本没有可恢复的备份。若文件已由其他工具修改，请先检查其内容。")
        }
        let before = try Data(contentsOf: undo)
        _ = try HostsDocument(before)
        try replace(before: current, after: before, validUntil: validUntil)
        return before
    }

    private func prepareBackups() throws {
        if mkdir(backups.path, 0o700) != 0 && errno != EEXIST { throw posixError() }
        var info = stat()
        guard lstat(backups.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw HostsError("备份目录权限异常。") }
    }

    private func replace(before: Data, after: Data, validUntil: Date?) throws {
        let original = open(hosts.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard original >= 0 else { throw posixError() }
        defer { close(original) }
        var old = stat()
        guard fstat(original, &old) == 0, old.st_mode & S_IFMT == S_IFREG, old.st_nlink == 1 else {
            throw HostsError("hosts 文件类型或链接数异常。")
        }
        var template = Array(hosts.deletingLastPathComponent().appendingPathComponent(".autohosts.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw posixError() }
        let temp = String(cString: template)
        defer { close(fd); unlink(temp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: after)
        guard fcopyfile(original, fd, nil, UInt32(COPYFILE_METADATA)) == 0 else { throw posixError() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw posixError() }
        if metadata.st_uid != old.st_uid || metadata.st_gid != old.st_gid {
            guard fchown(fd, old.st_uid, old.st_gid) == 0 else { throw posixError() }
        }
        guard fchmod(fd, old.st_mode & 0o7777) == 0, fsync(fd) == 0 else { throw posixError() }
        var current = stat()
        guard try read() == before, lstat(hosts.path, &current) == 0, current.st_ino == old.st_ino,
              current.st_dev == old.st_dev else { throw HostsError("写入前检测到外部修改，请重新载入。") }
        if let validUntil, Date() >= validUntil { throw HostsError("请求已超时，请重试。") }
        guard rename(temp, hosts.path) == 0 else { throw posixError() }
    }
    private func posixError() -> Error { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
