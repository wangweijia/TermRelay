import XCTest
@testable import TermRelay

final class AppModelMultiSessionTests: XCTestCase {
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
        let model = AppModel(defaults: defaults)
        model.setWorkspaceRemoteStart(true, for: root)
        let workspace = try XCTUnwrap(model.remoteWorkspaceIDs.first)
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
        XCTAssertEqual(model.remoteStartDirectories.map(\.path), [root.path])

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
        XCTAssertEqual(model.remoteStartDirectories.map(\.path), [root.path])
        await model.terminateAllSessions()
    }

    @MainActor
    func testRemoteShellRequiresLocalWorkspaceOptInAndRunsWithoutATerminalView() async throws {
        let suite = "AppModelRemoteStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.sessionName = "Unchanged local draft"
        model.selectedTool = .copilot
        let id = UUID()
        let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: "untrusted",
            toolKey: "shell", runtimeMode: "pty", displayName: "Remote", rows: 24, columns: 80)
        let rejected = await model.startRemoteSession(request)
        XCTAssertFalse(rejected.succeeded)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertTrue(model.remoteStartDirectories.isEmpty)
        model.setWorkspaceRemoteStart(true, for: model.workingDirectory)
        XCTAssertEqual(model.remoteStartDirectories, [model.workingDirectory.resolvingSymlinksInPath()])
        let workspace = try XCTUnwrap(model.remoteWorkspaceIDs.first)
        XCTAssertTrue(model.peerEnrollmentWorkspaces.isEmpty)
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
        model.setWorkspaceRemoteStart(false, for: model.workingDirectory)
        XCTAssertTrue(model.remoteStartDirectories.isEmpty)
        XCTAssertTrue(model.peerEnrollmentWorkspaces.isEmpty)
        XCTAssertEqual(model.terminalSession(id: id)?.state, .running)
        let duplicate = await model.startRemoteSession(authorized)
        XCTAssertFalse(duplicate.succeeded)
        XCTAssertEqual(model.sessions.count, 1)
        await model.terminateAllSessions()
    }

    @MainActor
    func testRestoringWorkspaceSettingsDoesNotEnablePeerHosting() throws {
        let suite = "AppModelRestoreWorkspaceSettings-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let outdatedID = "workspace-\(UUID().uuidString.lowercased())"
        let authorizedID = "workspace-\(UUID().uuidString.lowercased())"
        let peerOnlyID = "workspace-\(UUID().uuidString.lowercased())"
        let authorizedPath = "/tmp/authorized"
        let peerOnlyPath = "/tmp/peer-only"
        defaults.set(["/tmp/removed": outdatedID], forKey: "workspaceIDs")
        defaults.set([outdatedID], forKey: "remoteWorkspaceIDs")
        defaults.set([peerOnlyPath], forKey: "peerWorkspacePaths")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "workspaces": [
                ["id": authorizedID, "path": authorizedPath, "remoteStart": true, "peerAccess": false],
                ["id": peerOnlyID, "path": peerOnlyPath, "remoteStart": false, "peerAccess": true],
            ],
        ]), forKey: "workspaceSettings")

        let model = AppModel(defaults: defaults)
        XCTAssertEqual(model.remoteStartDirectories.map(\.path), [authorizedPath])
        XCTAssertTrue(model.peerEnrollmentWorkspaces.isEmpty)

        let directory = try XCTUnwrap(model.remoteStartDirectories.first)
        model.peerHostingEnabled = true
        let discovered = model.peerEnrollmentWorkspaces.map(\.id)
        XCTAssertEqual(discovered.count, 1)
        XCTAssertFalse(discovered.contains(authorizedID))
        XCTAssertFalse(discovered.contains(peerOnlyID))
        model.setWorkspaceRemoteStart(false, for: directory)
        XCTAssertEqual(AppModel(defaults: defaults).peerEnrollmentWorkspaces.map(\.id), discovered)
        model.peerHostingEnabled = false
        XCTAssertTrue(AppModel(defaults: defaults).peerEnrollmentWorkspaces.isEmpty)
    }

    @MainActor
    func testRemoteWorkspaceSettingsPersistIndependentlyOfLocalSessionDraft() throws {
        let suite = "AppModelWorkspaceSettings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        let localDirectory = model.workingDirectory
        model.sessionName = "Local draft"
        model.selectedTool = .copilot
        let first = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        let second = first.appendingPathComponent("TermRelay-workspace")

        model.setWorkspaceRemoteStart(true, for: second)
        model.setWorkspaceRemoteStart(true, for: first)
        model.setWorkspaceRemoteStart(true, for: first)
        XCTAssertEqual(model.remoteStartDirectories.map(\.path), [first.path, second.path].sorted())
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertEqual(model.workingDirectory, localDirectory)
        XCTAssertEqual(model.sessionName, "Local draft")
        XCTAssertEqual(model.selectedTool, .copilot)

        let restored = AppModel(defaults: defaults)
        XCTAssertEqual(restored.remoteStartDirectories, model.remoteStartDirectories)
        restored.setWorkspaceRemoteStart(false, for: first)
        XCTAssertEqual(restored.remoteStartDirectories, [second])
        XCTAssertEqual(AppModel(defaults: defaults).remoteStartDirectories, [second])
    }

    @MainActor
    func testStartingSecondSessionKeepsFirstSessionRunning() async throws {
        let suiteName = "AppModelMultiSessionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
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
