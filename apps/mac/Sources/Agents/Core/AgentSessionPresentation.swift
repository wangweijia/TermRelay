import Foundation

enum AgentMessageRole: String, Codable, Sendable, Equatable { case user, assistant }

struct AgentMessageViewState: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let role: AgentMessageRole
    var text: String
    var isStreaming: Bool
    let sourceID: String
    let turnID: String?
    var images: [AgentImage] = []
    var attachments: [ChatAttachment] = []
}

struct AgentCommandViewState: Codable, Identifiable, Sendable, Equatable {
    let id: String
    var command: String
    var output: String
    var exitCode: Int?
    var isRunning: Bool
}

struct AgentFileChangeViewState: Codable, Identifiable, Sendable, Equatable {
    let id: String
    var summary: String
}

struct AgentApprovalViewState: Codable, Identifiable, Sendable, Equatable {
    var id: String { request.approvalID }
    let request: ApprovalRequest
    var decision: ApprovalDecision?
}

struct AgentUserInputViewState: Codable, Identifiable, Sendable, Equatable {
    var id: String { request.requestID }
    let request: UserInputRequest
    var answers: [String: [String]]?
}

enum AgentTimelineItem: Codable, Identifiable, Sendable, Equatable {
    static let pageSize = 20
    case message(AgentMessageViewState)
    case reasoning(id: String, text: String)
    case plan(id: String, text: String)
    case command(AgentCommandViewState)
    case fileChange(AgentFileChangeViewState)
    case approval(AgentApprovalViewState)
    case userInput(AgentUserInputViewState)
    case notice(id: String, text: String, isError: Bool)

    var id: String {
        switch self {
        case .message(let value): "message:\(value.id)"
        case .reasoning(let id, _): "reasoning:\(id)"
        case .plan(let id, _): "plan:\(id)"
        case .command(let value): "command:\(value.id)"
        case .fileChange(let value): "file:\(value.id)"
        case .approval(let value): "approval:\(value.id)"
        case .userInput(let value): "input:\(value.id)"
        case .notice(let id, _, _): "notice:\(id)"
        }
    }
}

enum AgentTimelineProjector {
    private static let maximumCommandOutputCharacters = 200_000
    private static let maximumStreamingTextCharacters = 1_000_000

    // Combine only adjacent deltas for display. The original event stream keeps every sequence ID.
    static func applyBatch(_ events: [ToolEvent], to items: inout [AgentTimelineItem]) {
        var remaining = events[...]
        while let event = remaining.popFirst() {
            var text = ""
            let payload: ToolEventPayload
            switch event.payload {
            case .assistantTextDelta(let first) where event.correlation.itemID != nil:
                text = first
                while let next = remaining.first, next.correlation == event.correlation,
                      case .assistantTextDelta(let delta) = next.payload {
                    text += delta
                    remaining.removeFirst()
                }
                payload = .assistantTextDelta(text: text)
            case .commandOutput(let id, let first):
                text = first
                while let next = remaining.first, next.correlation == event.correlation,
                      case .commandOutput(let commandID, let delta) = next.payload, commandID == id {
                    text += delta
                    remaining.removeFirst()
                }
                payload = .commandOutput(commandID: id, text: text)
            default:
                apply(event, to: &items)
                continue
            }
            apply(ToolEvent(sessionID: event.sessionID, sequence: event.sequence, occurredAt: event.occurredAt,
                            correlation: event.correlation, payload: payload), to: &items)
        }
    }

    static func apply(_ event: ToolEvent, to items: inout [AgentTimelineItem]) {
        let fallbackID = "seq-\(event.sequence)"
        let itemID = event.correlation.itemID ?? fallbackID
        switch event.payload {
        case .sessionStarted:
            break
        case .turnStarted(let turnID):
            upsertNotice(id: "turn-start-\(turnID)", text: "开始执行", isError: false, in: &items)
        case .userMessage(let messageID, let text, let images, let attachments):
            upsertMessage(
                AgentMessageViewState(
                    id: messageID, role: .user, text: text, isStreaming: false,
                    sourceID: messageID, turnID: event.correlation.turnID, images: images, attachments: attachments
                ),
                append: false,
                in: &items
            )
        case .assistantTextDelta(let text):
            appendAssistant(
                text, sourceID: itemID, turnID: event.correlation.turnID,
                sequence: event.sequence, in: &items
            )
        case .assistantMessageCompleted(let text):
            completeAssistant(text, sourceID: itemID, turnID: event.correlation.turnID, in: &items)
        case .reasoningDelta(let text):
            let reasoningID = event.correlation.itemID
                ?? event.correlation.turnID
                ?? fallbackID
            upsertText(kind: "reasoning", id: reasoningID, text: text, append: true, in: &items)
        case .planUpdated(let text):
            upsertText(
                kind: "plan",
                id: event.correlation.turnID ?? itemID,
                text: text,
                append: true,
                in: &items
            )
        case .commandStarted(let commandID, let command):
            upsertCommand(id: commandID, in: &items) {
                $0.command = command
                $0.isRunning = true
            }
        case .commandOutput(let commandID, let text):
            upsertCommand(id: commandID, in: &items) {
                $0.output = appendBounded(
                    $0.output,
                    text,
                    maximum: maximumCommandOutputCharacters
                )
            }
        case .commandCompleted(let commandID, let exitCode):
            upsertCommand(id: commandID, in: &items) {
                $0.exitCode = exitCode
                $0.isRunning = false
            }
        case .fileChanged(let itemID, let summary):
            if let index = items.firstIndex(where: { $0.id == "file:\(itemID)" }),
               case .fileChange(var value) = items[index] {
                value.summary += summary
                items[index] = .fileChange(value)
            } else {
                items.append(.fileChange(AgentFileChangeViewState(id: itemID, summary: summary)))
            }
        case .approvalRequested(let request):
            if !items.contains(where: { $0.id == "approval:\(request.approvalID)" }) {
                items.append(.approval(AgentApprovalViewState(request: request, decision: nil)))
            }
        case .approvalResolved(let approvalID, _, let decision):
            if let index = items.firstIndex(where: { $0.id == "approval:\(approvalID)" }),
               case .approval(var value) = items[index] {
                value.decision = decision
                items[index] = .approval(value)
            }
        case .userInputRequested(let request):
            if !items.contains(where: { $0.id == "input:\(request.requestID)" }) {
                items.append(.userInput(AgentUserInputViewState(request: request, answers: nil)))
            }
        case .userInputResolved(let requestID, _, let answers):
            if let index = items.firstIndex(where: { $0.id == "input:\(requestID)" }),
               case .userInput(var value) = items[index] {
                value.answers = answers
                items[index] = .userInput(value)
            }
        case .turnCompleted(let turnID, let status):
            for index in items.indices {
                guard case .userInput(let input) = items[index], input.request.turnID == turnID,
                      input.answers == nil else { continue }
                items[index] = .notice(id: "closed-input:\(input.id)", text: "本轮已结束，问题未回答", isError: false)
            }
            upsertNotice(
                id: "turn-complete-\(turnID)",
                text: status == .completed ? "执行完成" : "执行结束：\(status.rawValue)",
                isError: status == .failed,
                in: &items
            )
            if status == .completed,
               let index = items.lastIndex(where: {
                   if case .message(let message) = $0 {
                       return message.role == .assistant && message.turnID == turnID && !message.isStreaming
                   }
                   return false
               }) {
                items.append(items.remove(at: index))
            }
        case .configurationUpdated:
            break
        case .warning(let code, let message):
            upsertNotice(id: "\(code)-\(fallbackID)", text: message, isError: false, in: &items)
        case .failed(let code, let message):
            upsertNotice(id: "\(code)-\(fallbackID)", text: message, isError: true, in: &items)
        }
    }

    private static func appendAssistant(
        _ text: String, sourceID: String, turnID: String?, sequence: UInt64,
        in items: inout [AgentTimelineItem]
    ) {
        if let index = items.lastIndex(where: {
            if case .message(let message) = $0 {
                return message.role == .assistant && message.sourceID == sourceID && message.turnID == turnID
            }
            return false
        }), index == items.count - 1,
           case .message(var message) = items[index], message.isStreaming {
            message.text = appendBounded(message.text, text, maximum: maximumStreamingTextCharacters)
            message.isStreaming = true
            items[index] = .message(message)
        } else {
            let id = items.contains(where: {
                if case .message(let message) = $0 {
                    return message.role == .assistant && message.sourceID == sourceID && message.turnID == turnID
                }
                return false
            }) ? "\(sourceID):segment-\(sequence)" : sourceID
            items.append(.message(AgentMessageViewState(
                id: id, role: .assistant, text: text, isStreaming: true,
                sourceID: sourceID, turnID: turnID
            )))
        }
    }

    private static func completeAssistant(
        _ text: String, sourceID: String, turnID: String?, in items: inout [AgentTimelineItem]
    ) {
        let indices = items.indices.filter {
            if case .message(let message) = items[$0] {
                return message.role == .assistant && message.sourceID == sourceID && message.turnID == turnID
            }
            return false
        }
        guard let last = indices.last else {
            items.append(.message(AgentMessageViewState(
                id: sourceID, role: .assistant, text: text, isStreaming: false,
                sourceID: sourceID, turnID: turnID
            )))
            return
        }
        let priorText = indices.compactMap { index -> String? in
            if case .message(let message) = items[index] { return message.text }
            return nil
        }.joined()
        if !text.hasPrefix(priorText) {
            for index in indices.reversed() { items.remove(at: index) }
            items.append(.message(AgentMessageViewState(
                id: sourceID, role: .assistant, text: text, isStreaming: false,
                sourceID: sourceID, turnID: turnID
            )))
            return
        }
        guard case .message(var message) = items[last] else { return }
        for index in indices.dropLast() {
            guard case .message(var segment) = items[index] else { continue }
            segment.isStreaming = false
            items[index] = .message(segment)
        }
        let precedingCount = priorText.count - message.text.count
        message.text = String(text.dropFirst(precedingCount).suffix(maximumStreamingTextCharacters))
        message.isStreaming = false
        items[last] = .message(message)
        if last != items.count - 1 { items.append(items.remove(at: last)) }
    }

    private static func upsertMessage(
        _ message: AgentMessageViewState,
        append: Bool,
        in items: inout [AgentTimelineItem]
    ) {
        if let index = items.firstIndex(where: { $0.id == "message:\(message.id)" }),
           case .message(var existing) = items[index] {
            existing.text = append
                ? appendBounded(
                    existing.text,
                    message.text,
                    maximum: maximumStreamingTextCharacters
                )
                : String(message.text.suffix(maximumStreamingTextCharacters))
            existing.isStreaming = message.isStreaming
            if !message.images.isEmpty { existing.images = message.images }
            if !message.attachments.isEmpty { existing.attachments = message.attachments }
            items[index] = .message(existing)
        } else {
            items.append(.message(message))
        }
    }

    private static func upsertCommand(
        id: String,
        in items: inout [AgentTimelineItem],
        update: (inout AgentCommandViewState) -> Void
    ) {
        if let index = items.lastIndex(where: {
            if case .command(let command) = $0 { return command.id == id }
            return false
        }),
           case .command(var value) = items[index] {
            update(&value)
            items[index] = .command(value)
        } else {
            var value = AgentCommandViewState(
                id: id,
                command: "",
                output: "",
                exitCode: nil,
                isRunning: true
            )
            update(&value)
            items.append(.command(value))
        }
    }

    private static func upsertText(
        kind: String,
        id: String,
        text: String,
        append: Bool,
        in items: inout [AgentTimelineItem]
    ) {
        if let index = items.lastIndex(where: { item in
            switch item {
            case .reasoning(let existingID, _): kind == "reasoning" && existingID == id
            case .plan(let existingID, _): kind == "plan" && existingID == id
            default: false
            }
        }) {
            switch items[index] {
            case .reasoning(_, let existing):
                items[index] = .reasoning(id: id, text: append ? existing + text : text)
            case .plan(_, let existing):
                items[index] = .plan(id: id, text: append ? existing + text : text)
            default: break
            }
        } else if kind == "reasoning" {
            items.append(.reasoning(id: id, text: text))
        } else {
            items.append(.plan(id: id, text: text))
        }
    }

    private static func upsertNotice(
        id: String,
        text: String,
        isError: Bool,
        in items: inout [AgentTimelineItem]
    ) {
        let item = AgentTimelineItem.notice(id: id, text: text, isError: isError)
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
    }

    private static func appendBounded(
        _ current: String,
        _ addition: String,
        maximum: Int
    ) -> String {
        let combined = current + addition
        guard combined.utf8.count > maximum, combined.count > maximum else { return combined }
        return "[更早内容已省略]\n" + String(combined.suffix(maximum))
    }
}
