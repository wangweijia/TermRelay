import Foundation

struct PeerCopilotHost: Sendable {
    let executable: URL?
    let proxy: ToolProxyConfiguration
}

struct PeerCopilotFrame: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case prompt = "copilot.prompt", tool = "copilot.tool", result = "copilot.result"
        case output = "copilot.output", done = "copilot.done", error = "copilot.error", close = "copilot.close"
    }
    let type: Kind
    let turnId: UUID
    var text: String?
    var callId: UUID?
    var name: String?
    var arguments: [String: String]?
    var result: JSONValue?
    var error: String?

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(self)
        guard data.count <= peerRequestByteLimit else { throw PeerOperationError.rejected("消息超过直连大小限制。") }
        return data
    }
}

// Owned by MacPeerConnection. Only the controller can bind a local project.
final class PeerCopilotPipe {
    typealias Event = @Sendable (PeerCopilotFrame) -> Void
    let session: UUID
    var event: Event?
    let process: CopilotACPProcess
    var reader: Task<Void, Never>?
    var turn: UUID?
    var call: UUID?

    init(session: UUID, root: URL?, engine: PeerCopilotHost?, event: Event?) throws {
        self.session = session
        self.event = event
        guard let node = ExecutableLocator.find(named: "node") else {
            throw PeerOperationError.rejected("未找到 Node.js，请安装 Node.js 22+。")
        }
        var script = Bundle.main.url(forResource: "workspace-peer", withExtension: "mjs")
        #if DEBUG
        if script == nil {
            script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("scripts/workspace-peer.mjs")
        }
        #endif
        guard let script else { throw PeerOperationError.rejected("缺少 Copilot 项目组件，请更新 TermRelay。") }
        if let root {
            let directory = root.resolvingSymlinksInPath().standardizedFileURL
            guard directory.path != "/", directory.path != FileManager.default.homeDirectoryForCurrentUser.path else {
                throw PeerOperationError.rejected("请选择具体项目，不能使用整个主目录或磁盘根目录。")
            }
            process = CopilotACPProcess(executableURL: node, directory: directory, environment: [:],
                                        workspaceArguments: [script.path, "project"])
        } else {
            guard let engine, let cli = engine.executable else {
                throw PeerOperationError.rejected("远端未找到 Copilot CLI。")
            }
            if let message = engine.proxy.validationMessage { throw PeerOperationError.rejected(message) }
            process = CopilotACPProcess(executableURL: node, directory: FileManager.default.temporaryDirectory,
                                        environment: TerminalEnvironment.make(proxy: engine.proxy, executableURL: cli),
                                        workspaceArguments: [script.path, "host", cli.path])
        }
        try process.start()
    }
}
