import Foundation

/// ACP providers without form support can end a prompt with an explicit clarification.
/// Keep the logical turn open until the user answers or interrupts it.
struct ACPUserInput {
    struct Form {
        let rpcID: JSONValue
        let request: UserInputRequest
        let choices: [String: [String: JSONValue]]

        func response(_ resolution: UserInputResolution) throws -> JSONValue {
            guard resolution.turnID == request.turnID, resolution.requestID == request.requestID,
                  resolution.answers.count == request.questions.count else {
                throw AgentError.correlationMismatch("回答与当前问题不匹配")
            }
            var content: [String: JSONValue] = [:]
            for question in request.questions {
                guard let values = resolution.answers[question.id], values.count == 1,
                      let value = values.first, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentError.protocolFailure("请回答所有问题")
                }
                if let options = choices[question.id] {
                    guard let selected = options[value] else { throw AgentError.protocolFailure("回答不在可选范围内") }
                    content[question.id] = selected
                } else {
                    content[question.id] = .string(value)
                }
            }
            return .object(["action": .string("accept"), "content": .object(content)])
        }
    }

    var interactive = true
    var forms: [String: Form] = [:]
    private(set) var clarification: UserInputRequest?
    private var interrupted = false
    private var lastMessageID: String?
    private var continuationID: String?
    private var allowsClarification = false
    private static let prefix = "需要你回答："
    private static let guidance = "如果继续任务必须由用户补充信息，请优先使用交互式提问工具。工具不可用时，在回复末尾单独一行写“\(prefix)”并在同一行写出具体问题，然后停下等待。不要用此方式请求凭据或操作授权。无需补充信息时不要添加该行。\n\n"

    static func replayText(_ text: String) -> String {
        text.hasPrefix(guidance) ? String(text.dropFirst(guidance.count)) : text
    }

    mutating func prepare(_ content: [JSONValue]) -> [JSONValue] {
        interrupted = false
        lastMessageID = nil
        continuationID = nil
        allowsClarification = false
        guard interactive, let text = content.first?.object?["text"]?.string,
              !text.hasPrefix("/") else { return content }
        allowsClarification = true
        var prompt = content
        prompt[0] = .object(["type": .string("text"), "text": .string(Self.guidance + text)])
        return prompt
    }

    mutating func messageID(_ providerID: String?, turnID: String) -> String {
        let id = providerID ?? "assistant-\(turnID)"
        let key = continuationID.map { "\($0):\(id)" } ?? id
        lastMessageID = key
        return key
    }

    mutating func finishPrompt(_ result: JSONValue, turnID: String, messages: [String: String]) -> UserInputRequest? {
        guard allowsClarification, !interrupted, forms.isEmpty,
              result.object?["stopReason"]?.string == "end_turn",
              let lastMessageID, let message = messages[lastMessageID],
              let line = message.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last,
              line.hasPrefix(Self.prefix) else { return nil }
        let question = line.dropFirst(Self.prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, question.utf8.count <= 65536 else { return nil }
        let id = UUID().uuidString.lowercased()
        let request = UserInputRequest(requestID: id, turnID: turnID, itemID: id, questions: [
            .init(id: "answer", header: "补充信息", question: question, options: [], allowsOther: true, isSecret: false),
        ], isBlocking: true, expiresAt: nil)
        clarification = request
        return request
    }

    mutating func resume(_ resolution: UserInputResolution) throws -> [JSONValue] {
        guard let clarification, clarification.requestID == resolution.requestID,
              clarification.turnID == resolution.turnID, resolution.answers.count == 1,
              let answers = resolution.answers["answer"], answers.count == 1, let answer = answers.first,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.correlationMismatch("回答为空或不属于当前问题")
        }
        self.clarification = nil
        continuationID = clarification.requestID
        lastMessageID = nil
        return [.object(["type": .string("text"), "text": .string("用户对上一问题的回答：\n\(answer)")])]
    }

    mutating func interrupt() -> Bool {
        interrupted = true
        defer { clarification = nil }
        return clarification != nil
    }

    mutating func receiveForm(id: JSONValue, params: JSONValue, sessionID: String?, turnID: String?) -> UserInputRequest? {
        guard interactive, !interrupted, clarification == nil, let turnID, let sessionID,
              let object = params.object, object["sessionId"]?.string == sessionID,
              object["mode"]?.string == "form", let message = object["message"]?.string,
              let schema = object["requestedSchema"]?.object, schema["type"]?.string == "object",
              let properties = schema["properties"]?.object, (1...16).contains(properties.count) else { return nil }
        var questions: [UserInputQuestion] = []
        var choices: [String: [String: JSONValue]] = [:]
        for key in properties.keys.sorted() {
            guard !key.isEmpty, let field = properties[key]?.object else { return nil }
            var options: [UserInputOption] = []
            var values: [String: JSONValue] = [:]
            if field["type"]?.string == "boolean" {
                options = [.init(label: "是", description: ""), .init(label: "否", description: "")]
                values = ["是": .bool(true), "否": .bool(false)]
            } else if field["type"]?.string == "string" {
                if let variants = field["oneOf"] ?? field["enum"] {
                    guard let items = variants.array, !items.isEmpty else { return nil }
                    for item in items {
                        guard let value = item.string ?? item.object?["const"]?.string else { return nil }
                        let label = item.object?["title"]?.string ?? value
                        guard !label.isEmpty, values[label] == nil else { return nil }
                        options.append(.init(label: label, description: item.object?["description"]?.string ?? ""))
                        values[label] = .string(value)
                    }
                }
            } else { return nil }
            if !values.isEmpty { choices[key] = values }
            let detail = field["description"]?.string.map { "\(message)\n\($0)" } ?? message
            questions.append(.init(id: key, header: field["title"]?.string ?? key, question: detail,
                                   options: options, allowsOther: options.isEmpty, isSecret: false))
        }
        let requestID = UUID().uuidString.lowercased()
        let request = UserInputRequest(requestID: requestID, turnID: turnID,
                                       itemID: object["toolCallId"]?.string ?? requestID,
                                       questions: questions, isBlocking: true, expiresAt: nil)
        forms[requestID] = Form(rpcID: id, request: request, choices: choices)
        return request
    }
}
