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
        defer { close(parent) }

        // Walk from an open directory so a symlink swap cannot redirect mkdir outside the workspace.
        let components = canonicalPath.split(separator: "/") + (subdirectory?.split(separator: "/") ?? [])
        for component in components {
            let next = openat(parent, String(component), flags)
            guard next >= 0 else { throw Failure.unavailableParent }
            close(parent)
            parent = next
        }
        guard mkdirat(parent, name, 0o755) == 0 else {
            let code = errno
            throw code == EEXIST ? Failure.alreadyExists : Failure.creationFailed(code)
        }
        let parentURL = subdirectory.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
        let folder = parentURL.appendingPathComponent(name, isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.path else { throw Failure.unavailableParent }
        return folder
    }
}
