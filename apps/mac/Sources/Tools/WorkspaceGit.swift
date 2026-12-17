import CryptoKit
import Darwin
import Foundation

struct WorkspaceGitTarget: Codable, Equatable, Sendable {
    let branch: String
    let remote: String
    let ref: String

    var displayName: String { "\(remote)/\(ref.dropFirst("refs/heads/".count))" }
}

struct WorkspaceGitFile: Codable, Identifiable, Sendable {
    let path: String
    let code: String
    var id: String { path }
    var staged: Bool { code != "??" && code.first != "." }
    var unstaged: Bool { code != "??" && code.last != "." }
    var conflicted: Bool { ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(code) }
    var canStage: Bool { !conflicted && (unstaged || code == "??") }
}

struct WorkspaceGitSnapshot: Codable, Sendable {
    var branch = ""
    var upstream: String?
    var ahead: Int?
    var behind: Int?
    var target: WorkspaceGitTarget?
    var fetchState: String?
    var stageAll: Bool?
    var remotes: [String]?
    var localBranches: [String]?
    var remoteBranches: [String]?
    var branchesTruncated: Bool?
    var commitToken: String?
    var files: [WorkspaceGitFile] = []
    var truncated = false

    private var hasConflicts: Bool { files.contains(where: \.conflicted) }
    var canStageAll: Bool { !hasConflicts && (truncated || files.contains(where: \.canStage)) }
    var canCommit: Bool { !hasConflicts && commitToken != nil }
}

struct WorkspaceGitRequest: Decodable, Sendable {
    let requestId: String
    let workspaceId: String
    let action: WorkspaceGitAction

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try fields.decode(String.self, forKey: .requestId)
        workspaceId = try fields.decode(String.self, forKey: .workspaceId)
        switch try fields.decode(String.self, forKey: .action) {
        case "status":
            let fetch = try fields.decodeIfPresent(Bool.self, forKey: .fetch)
            let stageAll = try fields.decodeIfPresent(Bool.self, forKey: .stageAll) == true
            action = fetch != nil || stageAll ? .overview(fetch: fetch ?? false, stageAll: stageAll) : .status
        case "diff": action = .diff(try fields.decode(String.self, forKey: .path),
                                    staged: try fields.decode(Bool.self, forKey: .staged))
        case "stage": action = .stage(try fields.decode(String.self, forKey: .path))
        case "stage_all": action = .stageAll
        case "unstage": action = .unstage(try fields.decode(String.self, forKey: .path))
        case "commit": action = .commit(
            try fields.decode(String.self, forKey: .message),
            token: try fields.decode(String.self, forKey: .commitToken)
        )
        case "pull": action = .pull(try fields.decode(WorkspaceGitTarget.self, forKey: .target))
        case "push": action = .push(try fields.decode(WorkspaceGitTarget.self, forKey: .target))
        default: throw WorkspaceGitError.failed
        }
    }

    private enum CodingKeys: String, CodingKey {
        case requestId, workspaceId, action, fetch, stageAll, path, staged, target, message, commitToken
    }
}

enum WorkspaceGitAction: Codable, Sendable {
    case status, overview(fetch: Bool, stageAll: Bool = false), diff(String, staged: Bool)
    case stage(String), stageAll, unstage(String), commit(String, token: String)
    case pull(WorkspaceGitTarget), push(WorkspaceGitTarget)

    var writes: Bool {
        switch self {
        case .stage, .stageAll, .unstage, .commit, .pull, .push: true
        default: false
        }
    }
}

struct WorkspaceGitOutput: Codable, Sendable {
    var snapshot: WorkspaceGitSnapshot?
    var diff: String?
    var root: URL?
}

enum WorkspaceGitError: String, Error, LocalizedError, Codable, Sendable {
    case forbidden, busy, timeout, failed
    case notRepository = "not_repository"
    case targetChanged = "target_changed"
    case stagedChangesChanged = "staged_changes_changed"
    case tooLarge = "too_large"

    var errorDescription: String? {
        switch self {
        case .forbidden: "该 Git 操作不适用于当前项目或路径。"
        case .notRepository: "未找到 Git 仓库，或仓库根目录已变化。"
        case .busy: "仓库正在执行 Git 操作，请稍后刷新。"
        case .targetChanged: "分支或上游已变化，请刷新后重试。"
        case .stagedChangesChanged: "分支或暂存内容已变化，请刷新并重新确认提交。"
        case .tooLarge: "Git 输出超出显示限制，请在终端查看。"
        case .timeout: "Git 操作超时，请先刷新状态再重试。"
        case .failed: "Git 操作失败。请在终端检查 Git、认证或分支状态。"
        }
    }
}

actor WorkspaceGit {
    private var activeRoots: Set<String> = []
    private var jobs: [UUID: @Sendable () async -> Void] = [:]
    private var stopping = false

    static func openRepositoryRoots(for directories: Set<URL>) async -> [URL: Set<URL>] {
        await Task.detached(priority: .utility) {
            var roots: [URL: Set<URL>] = [:]
            for directory in directories {
                if let root = try? repositoryRoot(directory, requireRoot: false) {
                    roots[root, default: []].insert(directory)
                }
            }
            return roots
        }.value
    }

    func run(
        _ action: WorkspaceGitAction, in directory: URL, requireRoot: Bool = false, expectedRoot: URL? = nil
    ) async throws -> WorkspaceGitOutput {
        guard !stopping else { throw WorkspaceGitError.failed }
        guard jobs.count < 4 else { throw WorkspaceGitError.busy }
        let id = UUID()
        defer { jobs.removeValue(forKey: id) }
        let resolving = Task.detached(priority: .utility) {
            try Self.repositoryRoot(directory, requireRoot: requireRoot)
        }
        track(resolving, id: id)
        let root = try await resolving.value
        if let expectedRoot, root.path != expectedRoot.path { throw WorkspaceGitError.notRepository }
        guard !stopping else { throw WorkspaceGitError.failed }
        guard activeRoots.insert(root.path).inserted else { throw WorkspaceGitError.busy }
        defer { activeRoots.remove(root.path) }
        let operation = Task.detached(priority: .utility) {
            // Recheck the worktree binding before running any operation.
            let currentRoot = try Self.repositoryRoot(expectedRoot == nil ? root : directory, requireRoot: expectedRoot == nil)
            guard currentRoot.path == root.path else { throw WorkspaceGitError.notRepository }
            return try Self.execute(action, root: root)
        }
        track(operation, id: id)
        return try await operation.value
    }

    func stop() async {
        stopping = true
        for cancel in Array(jobs.values) { await cancel() }
    }

    private func track<Value: Sendable>(_ task: Task<Value, any Error>, id: UUID) {
        jobs[id] = {
            task.cancel()
            _ = await task.result
        }
    }

    private static func repositoryRoot(_ directory: URL, requireRoot: Bool) throws -> URL {
        let resolved = directory.standardizedFileURL.resolvingSymlinksInPath()
        if requireRoot && resolved.path != directory.standardizedFileURL.path { throw WorkspaceGitError.notRepository }
        let output: Data
        do {
            output = try GitProcess.run(["rev-parse", "--show-toplevel"], in: resolved)
        } catch GitProcess.Exit.nonzero(128) {
            throw WorkspaceGitError.notRepository
        } catch is GitProcess.Exit {
            throw WorkspaceGitError.failed
        }
        guard output.last == 10, let path = String(bytes: output.dropLast(), encoding: .utf8),
              path.hasPrefix("/") else { throw WorkspaceGitError.failed }
        let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        if requireRoot && root.path != resolved.path { throw WorkspaceGitError.notRepository }
        return root
    }

    private static func execute(_ action: WorkspaceGitAction, root: URL) throws -> WorkspaceGitOutput {
        do {
            switch action {
            case .status, .overview:
                var fetchState: String?
                if case .overview(fetch: true, stageAll: _) = action {
                    fetchState = try fetchRemotes(in: root)
                }
                var snapshot = try status(in: root)
                if snapshot.upstream != nil { snapshot.target = try target(in: root) }
                if case .overview(_, let stageAll) = action {
                    snapshot.stageAll = stageAll ? true : nil
                    snapshot.fetchState = fetchState
                    snapshot.remotes = try remoteNames(in: root)
                    let local = try branchNames(prefix: "refs/heads/", in: root)
                    let remote = try branchNames(prefix: "refs/remotes/", in: root)
                    snapshot.localBranches = local.names
                    snapshot.remoteBranches = remote.names
                    snapshot.branchesTruncated = local.truncated || remote.truncated
                    snapshot.commitToken = try stagedToken(in: root)
                }
                return WorkspaceGitOutput(snapshot: snapshot, root: root)
            case .diff(let path, let staged):
                try validatePath(path)
                let data = try GitProcess.run(
                    ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--submodule=short",
                     "--ignore-submodules=dirty"] + (staged ? ["--cached"] : []) + ["--", path],
                    in: root, limit: 128 * 1024
                )
                let diff = String(decoding: data, as: UTF8.self)
                guard diff.utf8.count <= 128 * 1024 else { throw WorkspaceGitError.tooLarge }
                return WorkspaceGitOutput(diff: diff)
            case .stage(let path), .unstage(let path):
                try validatePath(path)
                guard let file = try status(in: root, path: path).files.first(where: { $0.path == path }),
                      !file.conflicted else { throw WorkspaceGitError.stagedChangesChanged }
                if case .stage = action {
                    _ = try GitProcess.run(["add", "--", path], in: root)
                } else {
                    _ = try GitProcess.run(["reset", "--quiet", "--", path], in: root)
                }
                return WorkspaceGitOutput()
            case .stageAll:
                guard try GitProcess.run(["ls-files", "--unmerged", "-z"], in: root).isEmpty else {
                    throw WorkspaceGitError.stagedChangesChanged
                }
                _ = try GitProcess.run(["add", "--all"], in: root, seconds: 25)
                return WorkspaceGitOutput()
            case .commit(let message, let token):
                guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !message.contains("\0"), message.unicodeScalars.count <= 4096 else {
                    throw WorkspaceGitError.forbidden
                }
                guard try stagedToken(in: root) == token else { throw WorkspaceGitError.stagedChangesChanged }
                _ = try GitProcess.run(["commit", "-m", message], in: root, seconds: 25)
                return WorkspaceGitOutput()
            case .pull(let expected), .push(let expected):
                guard let actual = try target(in: root), actual == expected else {
                    throw WorkspaceGitError.targetChanged
                }
                let args: [String]
                if case .pull = action {
                    args = ["pull", "--ff-only", "--no-rebase", "--no-autostash", "--no-recurse-submodules",
                            "--", actual.remote, actual.ref]
                } else {
                    args = ["-c", "remote.\(actual.remote).mirror=false", "push", "--no-force", "--no-follow-tags",
                            "--recurse-submodules=no", "--", actual.remote, "\(actual.branch):\(actual.ref)"]
                }
                _ = try GitProcess.run(args, in: root, seconds: 25)
                return WorkspaceGitOutput()
            }
        } catch is GitProcess.Exit {
            throw WorkspaceGitError.failed
        }
    }

    private static func validatePath(_ path: String) throws {
        guard path.utf8.count <= 4096, !path.contains("\0"),
              path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw WorkspaceGitError.forbidden
        }
    }

    private static func status(in root: URL, path: String? = nil) throws -> WorkspaceGitSnapshot {
        let args = ["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--no-renames",
                    "--untracked-files=all", "--ignore-submodules=dirty"]
        return try parseStatus(GitProcess.run(args + (path.map { ["--", $0] } ?? []), in: root, limit: 512 * 1024))
    }

    private static func fetchRemotes(in root: URL) throws -> String {
        guard try !GitProcess.run(["remote"], in: root, limit: 128 * 1024).isEmpty else { return "no_remotes" }
        do {
            _ = try GitProcess.run(["fetch", "--all", "--prune", "--no-prune-tags", "--no-recurse-submodules", "--no-auto-maintenance"],
                                   in: root, limit: 128 * 1024, seconds: 25)
            return "updated"
        } catch {
            try Task.checkCancellation()
            return "failed"
        }
    }

    private static func remoteNames(in root: URL) throws -> [String] {
        try GitProcess.run(["remote"], in: root, limit: 128 * 1024).split(separator: 10)
            .compactMap { $0.count <= 512 ? String(data: $0, encoding: .utf8) : nil }
            .prefix(100).map { $0 }
    }

    private static func branchNames(prefix: String, in root: URL) throws -> (names: [String], truncated: Bool) {
        let data = try GitProcess.run(["for-each-ref", "--count=101", "--format=%(refname)%00%(symref)", prefix],
                                      in: root, limit: 512 * 1024)
        let rows = data.split(separator: 10)
        let names = rows.compactMap { row -> String? in
            let fields = row.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 2, fields[1].isEmpty, let ref = String(data: fields[0], encoding: .utf8),
                  ref.hasPrefix(prefix) else { return nil }
            let name = String(ref.dropFirst(prefix.count))
            return name.utf8.count <= 512 ? name : nil
        }
        return (Array(names.prefix(100)), rows.count == 101)
    }

    private static func stagedToken(in root: URL) throws -> String? {
        let status = try GitProcess.run(
            ["diff", "--cached", "--raw", "--no-abbrev", "-z", "--no-renames", "--no-ext-diff", "--no-textconv",
             "--ignore-submodules=none"], in: root, limit: 512 * 1024
        )
        guard !status.isEmpty else { return nil }
        let branch: Data
        do {
            branch = try GitProcess.run(["symbolic-ref", "--quiet", "HEAD"], in: root)
        } catch GitProcess.Exit.nonzero(1) { return nil }
        let head: Data
        do {
            head = try GitProcess.run(["rev-parse", "--verify", "--quiet", "HEAD"], in: root)
        } catch GitProcess.Exit.nonzero(1) { head = Data() }
        return SHA256.hash(data: branch + head + status).map { String(format: "%02x", $0) }.joined()
    }

    private static func target(in root: URL) throws -> WorkspaceGitTarget? {
        let head: Data
        do {
            head = try GitProcess.run(["symbolic-ref", "--quiet", "HEAD"], in: root)
        } catch GitProcess.Exit.nonzero(1) {
            return nil
        }
        guard let branch = String(data: head.dropLast(), encoding: .utf8), head.last == 10,
              branch.hasPrefix("refs/heads/"), branch.utf8.count <= 1024 else { return nil }
        let row = try GitProcess.run(
            ["for-each-ref", "--format=%(refname)%00%(upstream:remotename)%00%(upstream:remoteref)", "--", branch],
            in: root
        )
        for line in row.split(separator: 10) {
            let fields = line.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 3, String(data: fields[0], encoding: .utf8) == branch,
                  let remote = String(data: fields[1], encoding: .utf8), !remote.isEmpty, remote != ".",
                  !remote.hasPrefix("-"), remote.utf8.count <= 1024,
                  let ref = String(data: fields[2], encoding: .utf8), ref.hasPrefix("refs/heads/"),
                  ref.utf8.count <= 1024 else { continue }
            // An unrecognized remote operand is treated as a URL by Git.
            let configured = try GitProcess.run(["remote"], in: root)
            if configured.split(separator: 10).contains(Data(remote.utf8)) {
                return WorkspaceGitTarget(branch: branch, remote: remote, ref: ref)
            }
        }
        return nil
    }

    private static func parseStatus(_ data: Data) -> WorkspaceGitSnapshot {
        var result = WorkspaceGitSnapshot()
        var pathBytes = 0
        for record in data.split(separator: 0) {
            guard let text = String(data: record, encoding: .utf8) else {
                result.truncated = true
                continue
            }
            if text.hasPrefix("# branch.head ") {
                result.branch = String(text.dropFirst(14).prefix(1024))
            } else if text.hasPrefix("# branch.upstream ") {
                result.upstream = String(text.dropFirst(18).prefix(2048))
            } else if text.hasPrefix("# branch.ab ") {
                let counts = text.dropFirst(12).split(separator: " ")
                if counts.count == 2 {
                    result.ahead = Int(counts[0].dropFirst())
                    result.behind = Int(counts[1].dropFirst())
                }
            } else if text.hasPrefix("1 ") || text.hasPrefix("u ") || text.hasPrefix("? ") {
                let maxSplits = text.hasPrefix("1 ") ? 8 : text.hasPrefix("u ") ? 10 : 1
                let fields = text.split(separator: " ", maxSplits: maxSplits, omittingEmptySubsequences: false)
                guard fields.count == maxSplits + 1, let path = fields.last else { continue }
                let code = maxSplits > 1 ? String(fields[1]) : "??"
                let count = path.utf8.count
                guard result.files.count < 250, count <= 4096, pathBytes + count <= 64 * 1024 else {
                    result.truncated = true
                    continue
                }
                pathBytes += count
                result.files.append(WorkspaceGitFile(path: String(path), code: code))
            }
        }
        return result
    }
}

private enum GitProcess {
    enum Exit: Error { case nonzero(Int32) }

    static func run(_ args: [String], in directory: URL, limit: Int = 16 * 1024, seconds: Int = 5) throws -> Data {
        guard !Task.isCancelled else { throw WorkspaceGitError.failed }
        var descriptors = [Int32](repeating: -1, count: 2)
        guard pipe(&descriptors) == 0 else { throw WorkspaceGitError.failed }
        let input = descriptors[0], output = descriptors[1]
        defer { close(input) }
        var outputOpen = true
        defer { if outputOpen { close(output) } }
        guard fcntl(input, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(output, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(input, F_SETFL, O_NONBLOCK) != -1 else { throw WorkspaceGitError.failed }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw WorkspaceGitError.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw WorkspaceGitError.failed }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, directory.path) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0 else {
            throw WorkspaceGitError.failed
        }

        let executable = "/usr/bin/git"
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["SSH_ASKPASS"] = "/usr/bin/false"
        environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GCM_INTERACTIVE"] = "never"
        environment["LC_ALL"] = "C"
        var argv = ([executable, "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false"] + args)
            .map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
            throw WorkspaceGitError.failed
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp) == 0 else {
            throw WorkspaceGitError.failed
        }
        close(output)
        outputOpen = false

        var reaped = false
        var status: Int32 = 0
        defer {
            if !reaped {
                kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var eof = false
        while ContinuousClock.now < deadline {
            guard !Task.isCancelled else { throw WorkspaceGitError.failed }
            if !eof {
                let count = read(input, &buffer, buffer.count)
                if count > 0 {
                    guard data.count + count <= limit else { throw WorkspaceGitError.tooLarge }
                    data.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count == 0 { eof = true }
                else if errno != EAGAIN && errno != EINTR { throw WorkspaceGitError.failed }
            }
            if eof {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    reaped = true
                    guard status & 0x7f == 0 else { throw WorkspaceGitError.failed }
                    guard status == 0 else { throw Exit.nonzero((status >> 8) & 0xff) }
                    return data
                }
                if waited < 0 && errno != EINTR { throw WorkspaceGitError.failed }
                usleep(10_000)
            } else {
                var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
                if poll(&descriptor, 1, 50) < 0 && errno != EINTR { throw WorkspaceGitError.failed }
            }
        }
        throw WorkspaceGitError.timeout
    }
}
