import XCTest
@testable import TermRelay

final class AppModelMultiSessionTests: XCTestCase {
    @MainActor
    private func makeModel(defaults: UserDefaults, suite: String) -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        return AppModel(defaults: defaults, quickActionStore: QuickActionStore(directory: directory))
    }

    @MainActor
    func testRemoteSubdirectoryUsesExistingChildAndRejectsEscapes() async throws {
        let suite = "AppModelRemoteSubdirectory-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("TermRelay-subdirectory-\(UUID().uuidString)")
        let child = root.appendingPathComponent("projects/my-app")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: root.deletingLastPathComponent())
        try Data().write(to: root.appendingPathComponent("file"))
        let model = makeModel(defaults: defaults, suite: suite)
        model.addWorkspace(root)
        let workspace = try XCTUnwrap(model.workspaces.first?.id)
        model.setWorkspaceRemoteStart(true, id: workspace)
        for path in ["../outside", "/tmp", "missing", "file", "outside", "projects/../../escape", "projects//my-app"] {
            let id = UUID()
            let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: workspace,
                toolKey: "shell", runtimeMode: "pty", displayName: nil, rows: 24, columns: 80, subdirectory: path)
            let result = await model.startRemoteSession(request)
            XCTAssertFalse(result.succeeded, path)
            XCTAssertTrue(model.sessions.isEmpty)
        }
        let id = UUID()
        let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: workspace,
            toolKey: "shell", runtimeMode: "pty", displayName: nil, rows: 24, columns: 80, subdirectory: "projects/my-app")
        let result = await model.startRemoteSession(request)
        XCTAssertTrue(result.succeeded, result.message ?? "")
        XCTAssertEqual(model.terminalSession(id: id)?.directory.path, child.path)
        XCTAssertEqual(model.workspaces.filter(\.remoteStart).map(\.path), [root.path])

        func create(in parent: String?, name: String) async -> (UUID, RemoteCommandResult) {
            let id = UUID()
            let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: workspace,
                toolKey: "shell", runtimeMode: "pty", displayName: nil, rows: 24, columns: 80,
                subdirectory: parent, newFolder: name)
            return (id, await model.startRemoteSession(request))
        }
        let name = "新项目-\(UUID().uuidString)"
        for (parent, folder) in [("outside", name), ("missing", name), ("projects", "my-app"), ("projects", "../escape")] {
            let (_, result) = await create(in: parent, name: folder)
            XCTAssertFalse(result.succeeded, "\(parent)/\(folder)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent(name).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing").path))
        let (createdID, created) = await create(in: "projects", name: name)
        XCTAssertTrue(created.succeeded, created.message ?? "")
        XCTAssertEqual(model.terminalSession(id: createdID)?.directory.path, root.appendingPathComponent("projects/\(name)").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("projects/\(name)").path))
        XCTAssertEqual(model.workspaces.filter(\.remoteStart).map(\.path), [root.path])
        await model.terminateAllSessions()
    }

    @MainActor
    func testRemoteShellRequiresLocalWorkspaceOptInAndRunsWithoutATerminalView() async throws {
        let suite = "AppModelRemoteStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(defaults: defaults, suite: suite)
        model.sessionName = "Unchanged local draft"
        model.selectedTool = .copilot
        let id = UUID()
        let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: "untrusted",
            toolKey: "shell", runtimeMode: "pty", displayName: "Remote", rows: 24, columns: 80)
        let rejected = await model.startRemoteSession(request)
        XCTAssertFalse(rejected.succeeded)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertTrue(model.workspaces.isEmpty)
        model.addWorkspace(model.workingDirectory)
        let workspace = try XCTUnwrap(model.workspaces.first?.id)
        XCTAssertFalse(try XCTUnwrap(model.workspaces.first).remoteStart)
        model.setWorkspaceRemoteStart(true, id: workspace)
        let authorized = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: workspace,
            toolKey: "shell", runtimeMode: "pty", displayName: "Remote", rows: 24, columns: 80)
        let created = await model.startRemoteSession(authorized)
        XCTAssertTrue(created.succeeded, created.message ?? "")
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.sessions.first?.id, id)
        XCTAssertEqual(model.sessions.first?.displayName, "Remote")
        XCTAssertEqual(model.terminalSession(id: id)?.state, .running)
        XCTAssertEqual(model.selectedTool, .copilot)
        XCTAssertEqual(model.sessionName, "Unchanged local draft")
        model.setWorkspaceRemoteStart(false, id: workspace)
        XCTAssertFalse(try XCTUnwrap(model.workspaces.first).remoteStart)
        XCTAssertEqual(model.terminalSession(id: id)?.state, .running)
        let duplicate = await model.startRemoteSession(authorized)
        XCTAssertFalse(duplicate.succeeded)
        XCTAssertEqual(model.sessions.count, 1)
        await model.terminateAllSessions()
    }

    @MainActor
    func testRemoteWorkspaceSettingsPersistIndependentlyOfLocalSessionDraft() throws {
        let suite = "AppModelWorkspaceSettings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(defaults: defaults, suite: suite)
        let localDirectory = model.workingDirectory
        model.sessionName = "Local draft"
        model.selectedTool = .copilot
        let first = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        let second = first.appendingPathComponent("TermRelay-workspace")

        model.addWorkspace(second)
        model.addWorkspace(first)
        model.addWorkspace(first)
        let firstID = try XCTUnwrap(model.workspaces.first(where: { $0.path == first.path })?.id)
        let secondID = try XCTUnwrap(model.workspaces.first(where: { $0.path == second.path })?.id)
        model.setWorkspaceRemoteStart(true, id: firstID)
        model.setWorkspaceRemoteStart(true, id: secondID)
        XCTAssertEqual(model.workspaces.filter(\.remoteStart).map(\.path), [first.path, second.path].sorted())
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertEqual(model.workingDirectory, localDirectory)
        XCTAssertEqual(model.sessionName, "Local draft")
        XCTAssertEqual(model.selectedTool, .copilot)

        let restored = makeModel(defaults: defaults, suite: suite)
        XCTAssertEqual(restored.workspaces, model.workspaces)
        restored.setWorkspaceRemoteStart(false, id: firstID)
        XCTAssertEqual(restored.workspaces.filter(\.remoteStart).map(\.id), [secondID])
        XCTAssertEqual(makeModel(defaults: defaults, suite: suite).workspaces, restored.workspaces)
    }

    @MainActor
    func testUnifiedWorkspaceMigrationPreservesIdentifiersAndKeepsPermissionsIndependent() throws {
        let suite = "AppModelWorkspaceMigration-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = "/tmp/legacy-shared-project"
        let launchOnly = "/tmp/legacy-remote-project"
        let codexOnly = "/tmp/legacy-codex-project"
        let unrelated = "/tmp/visited-project"
        let sharedID = "workspace-\(UUID().uuidString.lowercased())"
        let launchID = "workspace-\(UUID().uuidString.lowercased())"
        defaults.set([shared: sharedID, launchOnly: launchID, unrelated: "visit"], forKey: "workspaceIDs")
        defaults.set([shared], forKey: "peerWorkspacePaths")
        defaults.set([sharedID, launchID], forKey: "remoteWorkspaceIDs")
        defaults.set(codexOnly, forKey: "aiWorkingDirectory")

        let model = makeModel(defaults: defaults, suite: suite)
        XCTAssertEqual(Set(model.workspaces.map(\.path)), [shared, launchOnly, codexOnly])
        XCTAssertEqual(model.workspaces.first { $0.id == sharedID }?.peerAccess, true)
        XCTAssertEqual(model.workspaces.filter(\.remoteStart).map(\.id).sorted(), [sharedID, launchID].sorted())
        XCTAssertEqual(model.workspaceSettings.codexWorkspace?.path, codexOnly)

        model.setWorkspacePeerAccess(false, id: sharedID)
        XCTAssertEqual(model.workspaces.first { $0.id == sharedID }?.remoteStart, true)
        model.setCodexWorkspace(launchID)
        model.removeWorkspace(launchID)
        let restored = makeModel(defaults: defaults, suite: suite)
        XCTAssertEqual(restored.workspaces, model.workspaces)
        XCTAssertEqual(restored.workspaces.first { $0.id == sharedID }?.peerAccess, false)
        XCTAssertNil(restored.workspaceSettings.codexWorkspaceID)
    }

    @MainActor
    func testStartingSecondSessionKeepsFirstSessionRunning() async throws {
        let suiteName = "AppModelMultiSessionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = makeModel(defaults: defaults, suite: suiteName)
        model.sessionName = "后端服务"
        let firstID = try XCTUnwrap(model.startLocalTerminal())
        let first = try XCTUnwrap(model.terminalSession(id: firstID))
        XCTAssertEqual(model.sessions.first?.displayName, "后端服务")
        XCTAssertEqual(model.sessionName, "")
        first.startIfNeeded()
        XCTAssertEqual(first.state, .running)

        model.sessionName = "测试窗口"
        let secondID = try XCTUnwrap(model.startLocalTerminal())

        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(model.terminalSessions.count, 2)
        XCTAssertEqual(first.state, .running)
        XCTAssertNotNil(model.terminalSession(id: secondID))
        XCTAssertEqual(model.sessions.last?.displayName, "测试窗口")

        await model.terminateAllSessions()
    }
}
