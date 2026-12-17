import Darwin
import Foundation

struct PeerFileLink: Equatable, Sendable {
    let path: String
    let line: Int?

    init?(_ url: URL) {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let scheme = parts.scheme, scheme.lowercased() != "file" {
            // Foundation parses a bare filename with a line suffix as a URL scheme.
            let rawPath = url.relativeString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? ""
            guard let location = Self.lineSuffix(in: rawPath),
                  let relative = URLComponents(string: String(rawPath[..<location.range.lowerBound])),
                  relative.scheme == nil, relative.host == nil, FilePreviewReader.acceptsPeerTextFile(relative.path) else {
                return nil
            }
            var fileParts = relative
            fileParts.fragment = parts.fragment
            parts = fileParts
            guard !parts.path.isEmpty, !parts.path.utf8.contains(0), parts.query == nil else { return nil }
            path = parts.path
            line = Self.fragmentLine(parts.fragment) ?? location.line
            return
        }
        let host = parts.host?.lowercased()
        guard parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
              host == nil || (parts.scheme != nil && (host == "" || host == "localhost")),
              !parts.path.isEmpty, !parts.path.utf8.contains(0),
              parts.scheme == nil || parts.path.hasPrefix("/") else { return nil }
        let filePath = parts.path
        let suffix = Self.lineSuffix(in: filePath)
        path = suffix.map { String(filePath[..<$0.range.lowerBound]) } ?? filePath
        line = Self.fragmentLine(parts.fragment) ?? suffix?.line
        if path.isEmpty { return nil }
    }

    private static func lineSuffix(in value: String) -> (range: Range<String.Index>, line: Int)? {
        guard let range = value.range(of: #":[0-9]+(?::[0-9]+)?$"#, options: .regularExpression),
              let first = value[range].split(separator: ":").first, let line = Int(first), line > 0 else { return nil }
        return (range, line)
    }

    private static func fragmentLine(_ fragment: String?) -> Int? {
        guard let fragment, fragment.first == "L",
              let line = Int(fragment.dropFirst().prefix(while: { $0.isASCII && $0.isNumber })), line > 0 else { return nil }
        return line
    }
}

struct FilePreviewResult: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case ok, not_found, forbidden, too_large, unsupported, error
    }

    let requestId: UUID
    let status: Status
    let name: String?
    let content: String?

    init(requestId: UUID, status: Status, name: String? = nil, content: String? = nil) {
        self.requestId = requestId
        self.status = status
        self.name = name
        self.content = content
    }
}

enum FilePreviewReader {
    static let maxBytes = 512 * 1024
    static let peerMaxBytes = 256 * 1024

    static func read(requestId: UUID, path: String, workspace: URL) -> FilePreviewResult {
        read(requestId: requestId, path: path, workspace: workspace, byteLimit: maxBytes, accepts: markdownExtension)
    }

    static func readPeer(requestId: UUID, path: String, directory: URL, workspace: URL) -> FilePreviewResult {
        guard !path.isEmpty, path.utf8.count <= 4_096, !path.utf8.contains(0) else {
            return FilePreviewResult(requestId: requestId, status: .unsupported)
        }
        let file = path.hasPrefix("/") ? path : directory.appendingPathComponent(path).path
        return read(requestId: requestId, path: file, workspace: workspace, byteLimit: peerMaxBytes, accepts: acceptsPeerTextFile)
    }

    private static func read(requestId: UUID, path: String, workspace: URL, byteLimit: Int,
                             accepts: (String) -> Bool) -> FilePreviewResult {
        func failure(_ status: FilePreviewResult.Status) -> FilePreviewResult {
            FilePreviewResult(requestId: requestId, status: status)
        }

        guard path.hasPrefix("/"), !path.utf8.contains(0),
              accepts(path) else {
            return failure(.unsupported)
        }
        guard let root = canonicalPath(workspace.path) else { return failure(.error) }
        guard let file = canonicalPath(path) else {
            switch errno {
            case EACCES, EPERM, ELOOP: return failure(.forbidden)
            case ENOENT, ENOTDIR: return failure(.not_found)
            default: return failure(.error)
            }
        }
        let prefix = root == "/" ? root : root + "/"
        guard file.hasPrefix(prefix) else { return failure(.forbidden) }
        guard accepts(file) else {
            return failure(.unsupported)
        }

        let relative = String(file.dropFirst(prefix.count))
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return failure(.unsupported) }
        var descriptor = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return failure(.error) }
        defer { close(descriptor) }
        for (index, component) in components.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC
                | (index < components.count - 1 ? O_DIRECTORY : O_NONBLOCK)
            let next = openat(descriptor, component, flags)
            guard next >= 0 else {
                switch errno {
                case ENOENT, ENOTDIR: return failure(.not_found)
                case EACCES, EPERM, ELOOP: return failure(.forbidden)
                default: return failure(.error)
                }
            }
            close(descriptor)
            descriptor = next
        }

        var statInfo = stat()
        guard fstat(descriptor, &statInfo) == 0 else { return failure(.error) }
        guard (statInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            return failure(.unsupported)
        }
        guard statInfo.st_size <= byteLimit else { return failure(.too_large) }
        var bytes = [UInt8](repeating: 0, count: byteLimit + 1)
        let capacity = bytes.count
        var count = 0
        while count < capacity {
            let amount = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress!.advanced(by: count), capacity - count)
            }
            if amount < 0 {
                if errno == EINTR { continue }
                return failure(.error)
            }
            if amount == 0 { break }
            count += amount
        }
        guard count <= byteLimit else { return failure(.too_large) }
        guard let content = String(bytes: bytes.prefix(count), encoding: .utf8) else {
            return failure(.unsupported)
        }
        return FilePreviewResult(requestId: requestId, status: .ok,
                                 name: URL(fileURLWithPath: path).lastPathComponent, content: content)
    }

    private static func markdownExtension(_ path: String) -> Bool {
        ["md", "markdown"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func acceptsPeerTextFile(_ path: String) -> Bool {
        let file = URL(fileURLWithPath: path)
        let name = file.lastPathComponent.lowercased()
        if name == ".env" || name.hasPrefix(".env.") || file.pathComponents.contains(".git") { return false }
        if ["readme", "license", "makefile", "dockerfile", "gemfile", "rakefile"].contains(name) { return true }
        return peerTextExtensions.contains(file.pathExtension.lowercased())
    }

    private static let peerTextExtensions: Set<String> = [
        "md", "markdown", "txt", "rst", "adoc", "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp",
        "rs", "go", "py", "rb", "java", "kt", "cs", "js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte",
        "html", "css", "scss", "sass", "less", "json", "jsonc", "yaml", "yml", "toml", "xml", "plist", "ini",
        "sql", "sh", "bash", "zsh", "fish", "csv", "tsv", "gradle", "cmake", "graphql", "proto", "diff", "patch",
    ]

    private static func canonicalPath(_ path: String) -> String? {
        path.withCString { input in
            guard let resolved = realpath(input, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }
}
