import Foundation
import XCTest
@testable import TermRelay

@MainActor
final class WorkspaceGitTests: XCTestCase {
    func testDiscoversSingleWorktreeForOpenRootAndSubdirectory() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("project", isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try git(["init", "-b", "main"], in: root)

        let projects = await WorkspaceGit.openRepositoryRoots(for: [directory, root, child])
        XCTAssertEqual(projects, [root.resolvingSymlinksInPath(): [root, child]])
    }

    func testSessionDirectoryStaysBoundToItsDiscoveredWorktree() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "-b", "main"], in: directory)
        let child = directory.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let root = directory.resolvingSymlinksInPath()
        let service = WorkspaceGit()
        let snapshot = try await service.run(.status, in: child, expectedRoot: root).snapshot
        XCTAssertEqual(snapshot?.branch, "main")

        try git(["init", "-b", "nested"], in: child)
        await expect(.notRepository) { _ = try await service.run(.status, in: child, expectedRoot: root) }
    }

    func testStatusAndLiteralPerFileDiffsRespectWorkspaceRoot() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "-b", "main"], in: directory)
        let path = ":(glob)one file\n.txt"
        let file = directory.appendingPathComponent(path)
        let other = directory.appendingPathComponent("other.txt")
        try write("base\n", to: file)
        try write("other base\n", to: other)
        try git(["add", "--all"], in: directory)
        try commit(in: directory)
        try write("staged\n", to: file)
        try git(["--literal-pathspecs", "add", "--", path], in: directory)
        try write("working\n", to: file)
        try write("other private change\n", to: other)
        let child = directory.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try write("untracked\n", to: child.appendingPathComponent("new.txt"))

        let service = WorkspaceGit()
        let status = try await service.run(.status, in: directory, requireRoot: true)
        let snapshot = try XCTUnwrap(status.snapshot)
        XCTAssertEqual(snapshot.branch, "main")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: snapshot.files.map { ($0.path, $0.code) }),
                       [path: "MM", "other.txt": ".M", "child/new.txt": "??"])
        XCTAssertEqual(Set(snapshot.files.filter(\.canStage).map(\.path)), [path, "other.txt", "child/new.txt"])
        let staged = try await service.run(.diff(path, staged: true), in: directory, requireRoot: true).diff
        let unstaged = try await service.run(.diff(path, staged: false), in: directory, requireRoot: true).diff
        XCTAssertTrue(staged?.contains("+staged\n") == true)
        XCTAssertTrue(unstaged?.contains("+working\n") == true)
        XCTAssertFalse(unstaged?.contains("other private change") == true)
        await expect(.notRepository) { _ = try await service.run(.status, in: child, requireRoot: true) }
        await expect(.forbidden) { _ = try await service.run(.diff("../other.txt", staged: false), in: directory) }
        try write(String(repeating: "a", count: 132_000), to: file)
        await expect(.tooLarge) { _ = try await service.run(.diff(path, staged: false), in: directory) }
    }

    func testSyncUsesConfirmedUpstreamAndDoesNotForceDivergedBranches() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = directory.appendingPathComponent("remote.git")
        let local = directory.appendingPathComponent("local")
        let peer = directory.appendingPathComponent("peer")
        try git(["init", "--bare", "-b", "main", remote.path], in: directory)
        try git(["clone", remote.path, local.path], in: directory)
        try commit(in: local)
        try git(["push", "-u", "origin", "main"], in: local)
        try git(["clone", remote.path, peer.path], in: directory)
        let service = WorkspaceGit()
        let initial = try await service.run(.status, in: local, requireRoot: true)
        let target = try XCTUnwrap(initial.snapshot?.target)
        XCTAssertEqual(target, WorkspaceGitTarget(branch: "refs/heads/main", remote: "origin", ref: "refs/heads/main"))
        try commit(in: peer, message: "peer change")
        try git(["push"], in: peer)
        try git(["push", "origin", "HEAD:refs/heads/new-remote-branch"], in: peer)
        let overview = try await service.run(.overview(fetch: true), in: local, requireRoot: true).snapshot
        XCTAssertEqual(overview?.fetchState, "updated")
        XCTAssertEqual(overview?.behind, 1)
        XCTAssertEqual(overview?.remotes, ["origin"])
        XCTAssertEqual(overview?.localBranches, ["main"])
        XCTAssertEqual(overview?.remoteBranches, ["origin/main", "origin/new-remote-branch"])
        _ = try await service.run(.pull(target), in: local, requireRoot: true)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: local), try git(["rev-parse", "HEAD"], in: peer))

        try commit(in: local, message: "local change")
        let wrong = WorkspaceGitTarget(branch: target.branch, remote: target.remote, ref: "refs/heads/other")
        await expect(.targetChanged) { _ = try await service.run(.push(wrong), in: local, requireRoot: true) }
        _ = try await service.run(.push(target), in: local, requireRoot: true)
        let localHead = try git(["rev-parse", "HEAD"], in: local)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"], in: remote), localHead)

        try commit(in: peer, message: "diverged peer")
        try git(["push", "--force"], in: peer)
        let remoteHead = try git(["rev-parse", "HEAD"], in: peer)
        await expect(.failed) { _ = try await service.run(.pull(target), in: local, requireRoot: true) }
        await expect(.failed) { _ = try await service.run(.push(target), in: local, requireRoot: true) }
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: local), localHead)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"], in: remote), remoteHead)

        try git(["remote", "set-url", "origin", directory.appendingPathComponent("unavailable.git").path], in: local)
        let failedFetch = try await service.run(.overview(fetch: true), in: local, requireRoot: true).snapshot
        XCTAssertEqual(failedFetch?.fetchState, "failed")
        XCTAssertEqual(failedFetch?.branch, "main")
        XCTAssertEqual(failedFetch?.remoteBranches, ["origin/main", "origin/new-remote-branch"])
    }

    func testStagesAndCommitsOnlyTheReviewedIndex() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "-b", "main"], in: directory)
        try git(["config", "user.name", "Test"], in: directory)
        try git(["config", "user.email", "test@example.invalid"], in: directory)
        try git(["config", "commit.gpgSign", "false"], in: directory)
        try git(["config", "core.hooksPath", "/dev/null"], in: directory)
        let file = directory.appendingPathComponent("first.txt")
        try write("original staged content\n", to: file)
        try write("untracked\n", to: directory.appendingPathComponent("second.txt"))
        let service = WorkspaceGit()

        _ = try await service.run(.stage("first.txt"), in: directory)
        _ = try await service.run(.unstage("first.txt"), in: directory)
        XCTAssertEqual(try git(["status", "--porcelain"], in: directory), "?? first.txt\n?? second.txt\n")
        _ = try await service.run(.stage("first.txt"), in: directory)
        let initial = try await service.run(.overview(fetch: true), in: directory).snapshot
        XCTAssertEqual(initial?.fetchState, "no_remotes")
        XCTAssertEqual(initial?.canCommit, true)
        let staleToken = try XCTUnwrap(initial?.commitToken)

        try write("reviewed staged content\n", to: file)
        _ = try await service.run(.stage("first.txt"), in: directory)
        await expect(.stagedChangesChanged) {
            _ = try await service.run(.commit("stale commit", token: staleToken), in: directory)
        }
        let updated = try await service.run(.overview(fetch: false), in: directory).snapshot
        let token = try XCTUnwrap(updated?.commitToken)
        let diff = try await service.run(.diff("first.txt", staged: true), in: directory).diff
        XCTAssertTrue(diff?.contains("+reviewed staged content") == true)

        try write("unstaged content\n", to: file)
        _ = try await service.run(.commit("Commit reviewed changes", token: token), in: directory)
        XCTAssertEqual(try git(["show", "HEAD:first.txt"], in: directory), "reviewed staged content\n")
        XCTAssertEqual(try git(["status", "--porcelain"], in: directory), " M first.txt\n?? second.txt\n")
        let committed = try await service.run(.overview(fetch: false), in: directory).snapshot
        XCTAssertEqual(committed?.canCommit, false)
    }

    func testStageAllStagesAddedModifiedAndDeletedFilesWithoutCommitting() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "-b", "main"], in: directory)
        let modified = directory.appendingPathComponent("modified.txt")
        let deleted = directory.appendingPathComponent("deleted.txt")
        try write("before\n", to: modified)
        try write("before\n", to: deleted)
        try write("*.ignored\n", to: directory.appendingPathComponent(".gitignore"))
        try git(["add", "--all"], in: directory)
        try commit(in: directory)
        let head = try git(["rev-parse", "HEAD"], in: directory)
        try write("after\n", to: modified)
        try FileManager.default.removeItem(at: deleted)
        try write("new\n", to: directory.appendingPathComponent("added.txt"))
        try write("ignored\n", to: directory.appendingPathComponent("local.ignored"))

        let service = WorkspaceGit()
        let before = try await service.run(.overview(fetch: false, stageAll: true), in: directory).snapshot
        XCTAssertEqual(before?.canStageAll, true)
        _ = try await service.run(.stageAll, in: directory, requireRoot: true)
        let result = try await service.run(.overview(fetch: false, stageAll: true), in: directory)
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(snapshot.stageAll, true)
        XCTAssertFalse(snapshot.canStageAll)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: snapshot.files.map { ($0.path, $0.code) }),
                       ["added.txt": "A.", "modified.txt": "M.", "deleted.txt": "D."])
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: directory), head)
    }

    func testConflictBlocksBulkStagingAndCommitInOverview() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "-b", "main"], in: directory)
        let file = directory.appendingPathComponent("conflict.txt")
        try write("base\n", to: file)
        try git(["add", "--", "conflict.txt"], in: directory)
        try commit(in: directory)
        try git(["switch", "-c", "other"], in: directory)
        try write("other\n", to: file)
        try git(["add", "--", "conflict.txt"], in: directory)
        try commit(in: directory)
        try git(["switch", "main"], in: directory)
        try write("main\n", to: file)
        try git(["add", "--", "conflict.txt"], in: directory)
        try commit(in: directory)
        XCTAssertThrowsError(try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                      "merge", "other"], in: directory))
        try write("staged\n", to: directory.appendingPathComponent("staged.txt"))
        try git(["add", "--", "staged.txt"], in: directory)
        try write("untracked\n", to: directory.appendingPathComponent("untracked.txt"))

        let service = WorkspaceGit()
        let result = try await service.run(.overview(fetch: false, stageAll: true), in: directory)
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertTrue(snapshot.files.contains { $0.conflicted && !$0.canStage })
        XCTAssertTrue(snapshot.files.contains { $0.path == "untracked.txt" && $0.canStage })
        XCTAssertNotNil(snapshot.commitToken)
        XCTAssertFalse(snapshot.canStageAll)
        XCTAssertFalse(snapshot.canCommit)
    }

    private func expect(_ expected: WorkspaceGitError, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? WorkspaceGitError, expected)
        }
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("termrelay-git-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func write(_ value: String, to url: URL) throws {
        try value.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commit(in directory: URL, message: String = "fixture") throws {
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false",
                 "commit", "--allow-empty", "-m", message], in: directory)
    }

    @discardableResult
    private func git(_ args: [String], in directory: URL) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.arguments = ["-c", "core.hooksPath=/dev/null"] + args
        process.environment = [
            "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0",
        ]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "Git fixture", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text
    }
}
