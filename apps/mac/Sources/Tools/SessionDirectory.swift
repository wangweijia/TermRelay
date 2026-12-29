import Darwin
import Foundation

enum SessionDirectory {
    enum Failure: LocalizedError {
        case invalidName, unavailableParent, alreadyExists, creationFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidName: "请输入单个有效的文件夹名称，不能包含 /、\\ 或使用 .、..。"
            case .unavailableParent: "上级目录不存在、不可访问，或路径中包含符号链接。"
            case .alreadyExists: "同名文件或文件夹已存在；请选择已有目录或使用其他名称。"
            case .creationFailed(let code):
                "无法创建文件夹：\(NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)"
            }
        }
    }

    static func createFolder(_ name: String, in root: URL, subdirectory: String? = nil) throws -> URL {
        guard RemoteSessionStart.isValidFolderName(name) else { throw Failure.invalidName }
        let parent = try openDirectory(in: root, subdirectory: subdirectory)
        defer { close(parent) }
        guard mkdirat(parent, name, 0o755) == 0 else {
            let code = errno
            throw code == EEXIST ? Failure.alreadyExists : Failure.creationFailed(code)
        }
        let parentURL = subdirectory.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
        let folder = parentURL.appendingPathComponent(name, isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.path else { throw Failure.unavailableParent }
        return folder
    }

    static func subdirectories(in root: URL, at subdirectory: String?) throws -> [String] {
        let fd = try openDirectory(in: root, subdirectory: subdirectory)
        guard let directory = fdopendir(fd) else {
            close(fd)
            throw Failure.unavailableParent
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw Failure.unavailableParent }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }), !name.hasPrefix("."), RemoteSessionStart.isValidFolderName(name),
               !name.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }),
               RemoteSessionStart.isValidSubdirectory(subdirectory.map { $0 + "/" + name } ?? name) else { continue }
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                names.append(name)
            }
        }
        return Array(names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(250))
    }

    private static func openDirectory(in root: URL, subdirectory: String?) throws -> Int32 {
        if let subdirectory, !RemoteSessionStart.isValidSubdirectory(subdirectory) {
            throw Failure.unavailableParent
        }
        guard let resolvedRoot = realpath(root.path, nil) else { throw Failure.unavailableParent }
        defer { free(resolvedRoot) }
        let canonicalPath = String(cString: resolvedRoot)
        // Foundation aliases /private/var and /private/tmp to paths with symlink components.
        guard URL(fileURLWithPath: canonicalPath).standardizedFileURL.path == root.standardizedFileURL.path else {
            throw Failure.unavailableParent
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { throw Failure.unavailableParent }

        // Walk from an open directory so a symlink swap cannot redirect mkdir outside the workspace.
        let components = canonicalPath.split(separator: "/") + (subdirectory?.split(separator: "/") ?? [])
        for component in components {
            let next = openat(parent, String(component), flags)
            close(parent)
            guard next >= 0 else { throw Failure.unavailableParent }
            parent = next
        }
        return parent
    }
}
