import Foundation

let peerRequestByteLimit = 52 * 1_024

struct PeerReadRequest: Codable, Sendable {
    let type: String
    let requestId: UUID
    var sessionId: UUID?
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

struct PeerSessionSummary: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
    var toolKey: String? = nil
    var state: String? = nil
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
    var state: String? = nil
    private(set) var messages: [Message]
    let options: [Option]
    let approvals: [Approval]

    init(sessionId: UUID, ready: Bool, activeTurnId: String?, timeline: [AgentTimelineItem], options: [AgentConfigOption]) {
        self.sessionId = sessionId
        self.ready = ready
        self.activeTurnId = activeTurnId
        self.messages = Array(timeline.lazy.reversed().compactMap { item -> Message? in
            guard case .message(let message) = item, !message.text.isEmpty else { return nil }
            let excerpt = message.text.suffix(1_600)
            return Message(id: message.id, role: message.role == .user ? "user" : "assistant",
                           text: (excerpt.startIndex == message.text.startIndex ? "" : "…") + String(excerpt))
        }.prefix(24).reversed())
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
    }

    mutating func discardOldestMessage() -> Bool {
        guard !messages.isEmpty else { return false }
        messages.removeFirst()
        return true
    }
}

struct PeerReadResponse: Codable, Sendable {
    let type: String
    let requestId: UUID
    var sessions: [PeerSessionSummary]?
    var conversation: PeerConversation?
    var error: String?
}

enum PeerControllerEvent: Sendable {
    case connected
    case read(PeerReadResponse)
    case acknowledgement(PeerCommandAcknowledgement)
    case closed
}
