import Foundation

struct WorkspaceSettings: Codable, Equatable {
    struct Workspace: Codable, Equatable, Identifiable {
        let id: String
        let path: String
        var remoteStart = false
        var peerAccess = false

        var directory: URL { URL(fileURLWithPath: path, isDirectory: true) }
        var isAvailable: Bool {
            var isDirectory: ObjCBool = false
            return directory.resolvingSymlinksInPath().path == path &&
                FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    static let storageKey = "workspaceSettings"
    static let identityKey = "workspaceIDs"
    static let peerLimit = 32

    var workspaces: [Workspace] = []
    var codexWorkspaceID: String?

    var codexWorkspace: Workspace? { workspaces.first { $0.id == codexWorkspaceID } }

    func workspace(at directory: URL) -> Workspace? {
        workspaces.first { $0.path == directory.standardizedFileURL.path }
    }

    static func load(from defaults: UserDefaults, shortcutDirectories: [URL]) -> Self {
        if let data = defaults.data(forKey: storageKey) {
            return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
        }

        var configuration = Self()
        var identifiers = defaults.dictionary(forKey: identityKey) as? [String: String] ?? [:]

        func register(_ path: String, preserving identifier: String? = nil) -> Int? {
            guard path.hasPrefix("/") else { return nil }
            let normalized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
            if let index = configuration.workspaces.firstIndex(where: { $0.path == normalized }) { return index }
            let id = identifier ?? identifiers[normalized] ?? identifiers[path] ?? newID()
            identifiers[normalized] = id
            configuration.workspaces.append(Workspace(id: id, path: normalized))
            return configuration.workspaces.count - 1
        }

        // Keep the ID already approved by the server when importing a shared directory.
        for path in defaults.stringArray(forKey: "peerWorkspacePaths") ?? [] {
            if let index = register(path) { configuration.workspaces[index].peerAccess = true }
        }
        let remoteIDs = Set(defaults.stringArray(forKey: "remoteWorkspaceIDs") ?? [])
        for (path, id) in identifiers.sorted(by: { $0.key < $1.key }) where remoteIDs.contains(id) {
            if let index = register(path, preserving: id) { configuration.workspaces[index].remoteStart = true }
        }
        if let path = defaults.string(forKey: "aiWorkingDirectory"), let index = register(path) {
            configuration.codexWorkspaceID = configuration.workspaces[index].id
        }
        for directory in shortcutDirectories where directory.isFileURL {
            _ = register(directory.resolvingSymlinksInPath().path)
        }

        defaults.set(identifiers, forKey: identityKey)
        configuration.save(to: defaults)
        return configuration
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.storageKey) }
    }

    static func newID() -> String { "workspace-\(UUID().uuidString.lowercased())" }
}
