import Foundation

let peerRequestByteLimit = 52 * 1_024

enum PeerOperationError: LocalizedError {
    case disconnected, unknown, rejected(String)

    var errorDescription: String? {
        switch self {
        case .disconnected: "远端工作区未连接。"
        case .unknown: "直连中断或超时，操作结果未知。请刷新状态。"
        case .rejected(let message): message
        }
    }
}

struct PeerReadRequest: Codable, Sendable {
    let type: String
    let requestId: UUID
    var sessionId: UUID?
    var git: PeerGitOperation?
    var replyOffset: Int?
    var terminalOffset: UInt64?
    var supportsTerminal: Bool?
    var supportsTimeline: Bool?
    var beforeItemID: String?
    var attachment: AttachmentTransfer?
    var shortcut: PeerShortcutRequest?
    var subdirectory: String?
    var filePath: String?
}

struct PeerTerminalPage: Codable, Sendable {
    let start: UInt64
    let next: UInt64
    let reset: Bool
    let data: Data
    let state: SessionState
}

struct PeerTerminalInput: Codable, Sendable {
    var type = "terminal.input"
    let sessionId: UUID
    var bytes: Data?
    var columns: Int?
    var rows: Int?

}

struct PeerGitOperation: Codable, Sendable {
    let action: WorkspaceGitAction
    let expectedRoot: URL?
}

struct PeerReplyFragment: Codable, Sendable {
    let type: String
    let requestId: UUID
    let offset: Int
    let isLast: Bool
    let bytes: Data

    static let byteLimit = 512 * 1_024
    static let chunkSize = 32 * 1_024
}

struct PeerSessionLaunch: Codable, Sendable {
    let toolKey: String
    let displayName: String?
    let subdirectory: String?
    let newFolder: String?
}

struct PeerWorkspaceFeatures: Codable, Sendable {
    let launchTools: [String]
    var filePreview: Bool? = nil
    var projectCopilot: Bool? = nil
}

struct PeerShortcutRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case list, run, stop, answer }
    let action: Action
    var shortcutID: UUID?
    var revision: Int?
    var runID: UUID?
    var answer: String?
}

struct PeerShortcutSummary: Codable, Sendable, Identifiable {
    let id: UUID
    let revision: Int
    let name: String
    let description: String
    let requiresConfirmation: Bool
    var latestRun: QuickActionRun?
}

struct PeerCommandRequest: Codable, Sendable {
    static let promptByteLimit = 48 * 1_024

    let type: String
    let sessionId: UUID
    let commandId: UUID
    var text: String?
    var optionId: String?
    var value: String?
    var approvalId: String?
    var turnId: String?
    var decision: String?
    var launch: PeerSessionLaunch?
    var userInputID: String?
    var answers: [String: [String]]?
    var attachmentIDs: [String]?

    var promptFits: Bool {
        guard let text, text.utf8.count <= Self.promptByteLimit,
              let frame = try? JSONEncoder().encode(self) else { return false }
        return frame.count <= peerRequestByteLimit
    }
}

struct PeerCommandAcknowledgement: Codable, Sendable {
    let type: String
    let sessionId: String
    let commandId: String
    let status: String
    let message: String?
}

struct PeerSessionSummary: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let name: String
    var toolKey: String? = nil
    var state: String? = nil
    var runtimeMode: SessionRuntimeMode? = nil
}

struct PeerConversation: Codable, Sendable {
    struct Message: Codable, Identifiable, Sendable {
        let id: String
        let role: String
        let text: String
    }
    struct Option: Codable, Identifiable, Sendable {
        struct Choice: Codable, Sendable { let value: String; let name: String }
        let id: String
        let name: String
        let value: String
        let choices: [Choice]
    }
    struct Approval: Codable, Identifiable, Sendable {
        let id: String
        let turnId: String
        let title: String
        let detail: String?
        let canAllowOnce: Bool
        let canDeny: Bool
    }

    let sessionId: UUID
    let ready: Bool
    let activeTurnId: String?
    var supportsSteering: Bool?
    var state: String? = nil
    private(set) var messages: [Message]
    var todo: SessionTodo?
    var timeline: [AgentTimelineItem]?
    var olderCursor: String?
    var readingHistory: Bool?
    let options: [Option]
    let approvals: [Approval]
    var autoApprovalPolicy: Int?

    init(sessionId: UUID, ready: Bool, activeTurnId: String?, timeline: [AgentTimelineItem], options: [AgentConfigOption],
         includesTimeline: Bool = false, beforeItemID: String? = nil) {
        self.sessionId = sessionId
        self.ready = ready
        self.activeTurnId = activeTurnId
        self.messages = includesTimeline ? [] : Array(timeline.lazy.reversed().compactMap { item -> Message? in
            guard case .message(let message) = item, !message.text.isEmpty else { return nil }
            let excerpt = message.text.suffix(1_600)
            return Message(id: message.id, role: message.role == .user ? "user" : "assistant",
                           text: (excerpt.startIndex == message.text.startIndex ? "" : "…") + String(excerpt))
        }.prefix(AgentTimelineItem.pageSize).reversed())
        self.options = options.map { option in
            Option(id: option.id, name: option.name, value: option.currentValue,
                   choices: option.choices.map { Option.Choice(value: $0.value, name: $0.name) })
        }
        self.approvals = Array(timeline.lazy.reversed().compactMap { item -> Approval? in
            guard case .approval(let approval) = item, approval.decision == nil else { return nil }
            let request = approval.request
            guard request.expiresAt > .now, request.turnID == activeTurnId else { return nil }
            return Approval(id: approval.id, turnId: request.turnID, title: request.title, detail: request.detail,
                            canAllowOnce: request.availableDecisions.contains(.allowOnce),
                            canDeny: request.availableDecisions.contains(.deny))
        }.prefix(8))
        if includesTimeline {
            let end = beforeItemID.flatMap { id in timeline.firstIndex { $0.id == id } } ?? timeline.count
            readingHistory = end < timeline.count
            let candidates = timeline[..<end].indices.reversed().lazy.filter { index in
                if case .approval = timeline[index] { return false }
                return Self.canDiscard(timeline[index])
            }
            let page = Array(candidates.prefix(AgentTimelineItem.pageSize + 1))
            let start = page.prefix(AgentTimelineItem.pageSize).last ?? end
            if page.count > AgentTimelineItem.pageSize { olderCursor = timeline[start].id }
            var snapshot = timeline.indices.compactMap { index in
                let item = timeline[index]
                return (start..<end).contains(index) || !Self.canDiscard(item) ? item.peerExcerpt() : nil
            }
            if end == timeline.count, let index = Self.latestReasoningIndex(in: timeline),
               let reasoning = timeline[index].peerExcerpt(),
               !snapshot.contains(where: { $0.id == reasoning.id }) {
                snapshot.insert(reasoning, at: 0)
                if let replace = snapshot.indices.dropFirst().dropLast().first(where: { Self.canDiscard(snapshot[$0]) }) {
                    snapshot.remove(at: replace)
                    olderCursor = snapshot.dropFirst().first(where: Self.canDiscard)?.id
                }
            }
            self.timeline = snapshot
        }
    }

    private static func latestReasoningIndex(in items: [AgentTimelineItem]) -> Int? {
        for index in items.indices.reversed() {
            switch items[index] {
            case .reasoning(_, let text) where !text.isEmpty: return index
            case .message(let message) where message.role == .user: return nil
            default: break
            }
        }
        return nil
    }

    private static func canDiscard(_ item: AgentTimelineItem) -> Bool {
        if case .userInput(let input) = item, input.answers == nil { return false }
        return true
    }

    fileprivate mutating func discardExcerptForByteBudget() -> Bool {
        if !messages.isEmpty {
            messages.removeFirst()
            return true
        }
        guard let items = timeline else { return false }
        let reasoning = Self.latestReasoningIndex(in: items)
        // Keep the latest reasoning ahead of older activity, but not at the expense of the newest row.
        let index = items.indices.dropLast().first { $0 != reasoning && Self.canDiscard(items[$0]) }
            ?? items.indices.first { Self.canDiscard(items[$0]) }
        guard let index else { return false }
        if let next = items.dropFirst(index + 1).first(where: Self.canDiscard) {
            olderCursor = next.id
        }
        timeline?.remove(at: index)
        return true
    }
}

extension AgentTimelineItem {
    func peerExcerpt() -> AgentTimelineItem? {
        func excerpt(_ text: String) -> String {
            let tail = text.suffix(2_400)
            return tail.startIndex == text.startIndex ? text : "…" + tail
        }
        switch self {
        case .message(var message):
            message.text = excerpt(message.text)
            message.images = []
            return .message(message)
        case .reasoning(let id, let text): return .reasoning(id: id, text: excerpt(text))
        case .plan(let id, let text): return .plan(id: id, text: excerpt(text))
        case .command(var command):
            command.command = excerpt(command.command)
            command.output = excerpt(command.output)
            return .command(command)
        case .fileChange(var file):
            file.summary = excerpt(file.summary)
            return .fileChange(file)
        case .userInput(var input):
            if let answers = input.answers {
                input.answers = answers.filter { id, _ in input.request.questions.contains { $0.id == id && !$0.isSecret } }
                    .mapValues { $0.map(excerpt) }
            }
            return .userInput(input)
        case .notice(let id, let text, let isError): return .notice(id: id, text: excerpt(text), isError: isError)
        case .approval: return nil
        }
    }
}

struct PeerReadResponse: Codable, Sendable {
    let type: String
    let requestId: UUID
    var sessions: [PeerSessionSummary]?
    var conversation: PeerConversation?
    var error: String?
    var workspaceFeatures: PeerWorkspaceFeatures?
    var gitOutput: WorkspaceGitOutput?
    var terminal: PeerTerminalPage?
    var attachmentResult: AttachmentTransferResult?
    var shortcuts: [PeerShortcutSummary]?
    var subdirectories: [String]?
    var directoryPath: String?
    var filePreview: FilePreviewResult?

    mutating func encodeDirectRead(using encoder: JSONEncoder) throws -> Data {
        let byteLimit = 64 * 1_024
        var frame = try encoder.encode(self)
        while frame.count > byteLimit, conversation?.discardExcerptForByteBudget() == true {
            frame = try encoder.encode(self)
        }
        if frame.count > byteLimit {
            self = PeerReadResponse(type: "peer.read.result", requestId: requestId, error: "远端会话数据超过直连容量")
            return try encoder.encode(self)
        }
        return frame
    }
}

enum PeerControllerEvent: Sendable {
    case connected
    case read(PeerReadResponse)
    case acknowledgement(PeerCommandAcknowledgement)
    case closed
}
