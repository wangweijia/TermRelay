import SwiftUI

enum AppSettingsSection: Hashable {
    case connection, peer, workspace, ai, usage, tools
}

struct OpenWorkspaceSettingsButton: View {
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        Button("管理工作区…") {
            appModel.settingsSection = .workspace
            openSettings()
        }
    }
}

struct WorkspacePicker: View {
    @EnvironmentObject private var appModel: AppModel
    @Binding var directory: URL

    var body: some View {
        HStack {
            Picker("工作区", selection: Binding(get: { directory.path }, set: { path in
                if let workspace = appModel.workspaces.first(where: { $0.path == path && $0.isAvailable }) {
                    directory = workspace.directory
                }
            })) {
                if !appModel.workspaces.contains(where: { $0.path == directory.path }) {
                    Text(directory.path).tag(directory.path)
                }
                ForEach(appModel.workspaces) { workspace in
                    Text(workspace.path).tag(workspace.path).disabled(!workspace.isAvailable)
                }
            }
            .help(directory.path)
            OpenWorkspaceSettingsButton()
        }
    }
}
