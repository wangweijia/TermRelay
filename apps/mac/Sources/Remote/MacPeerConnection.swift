import Darwin
import Foundation
import CryptoKit

actor MacPeerConnection {
    typealias SendSignal = @Sendable (PeerSignal) async -> Bool
    typealias Execute = @Sendable (PeerCommandRequest) async -> RemoteCommandResult
    typealias Read = @Sendable (PeerReadRequest) async -> PeerReadResponse
    typealias TerminalInput = @Sendable (PeerTerminalInput) async -> Void
    typealias ControllerHandler = @Sendable (PeerControllerEvent) -> Void

    private struct ReceiptKey: Hashable {
        let grantID: UUID
        let sessionID: UUID
        let commandID: UUID
    }

    private struct Receipt {
        let requestHash: SHA256Digest
        let result: Task<RemoteCommandResult, Never>
        let createdAt: Date
    }

    private struct Probe {
        let id: UUID
        let grantID: UUID
        let process: Process
        let input: FileHandle
        let output: FileHandle
        let listener: Task<Void, Never>
        let timeout: Task<Void, Never>
    }

    private var connections: [UUID: Probe] = [:]
    private var ready: Set<UUID> = []
    private var recent: [UUID: Date] = [:]
    private var reviewedApprovals: [UUID: (UUID, [PeerConversation.Approval])] = [:]
    private var reviewedQuestions: [UUID: (UUID, [String: String])] = [:]
    private var receipts: [ReceiptKey: Receipt] = [:]

    private struct Dial {
        let id: UUID
        let grant: PeerGrant
        let identity: PeerIdentity
        let send: SendSignal
        let event: ControllerHandler
        var answered = false
    }

    private var dial: Dial?

    private struct PendingCall {
        let id: UUID
        let connectionID: UUID
        let continuation: CheckedContinuation<PeerReadResponse, any Error>
        let timeout: Task<Void, Never>
        var bytes = Data()
    }

    private var pendingCall: PendingCall?
    private var servingCalls: Set<UUID> = []
    private struct CallReply {
        let requestID: UUID
        let data: Data
        var nextOffset: Int
    }
    private var callReplies: [UUID: CallReply] = [:]

    func accept(_ offer: PeerSignal, identity: PeerIdentity, grant: PeerGrant, send: @escaping SendSignal,
                read: @escaping Read, execute: @escaping Execute, terminalInput: @escaping TerminalInput) {
        guard connections.count < 8, offer.kind == .offer, offer.grantId == grant.id,
              grant.host.publicKey == identity.publicKey,
              offer.isValid(publicKey: grant.controller.publicKey), offer.sdp.utf8.count <= 32_768,
              let id = UUID(uuidString: offer.connectionId), let grantID = UUID(uuidString: grant.id) else { return }
        recent = recent.filter { $0.value > .now }
        guard recent[id] == nil, recent.count < 128 else { return }
        if launch(id: id, grantID: grantID, operation: "O", payload: offer.sdp, receive: { [weak self] type, message in
            try await self?.receive(type: type, text: message, id: id, grantID: grantID, identity: identity,
                                    send: send, read: read, execute: execute, terminalInput: terminalInput) ?? false
        }) {
            recent[id] = .now.addingTimeInterval(120)
        }
    }

    func connect(grant: PeerGrant, identity: PeerIdentity, send: @escaping SendSignal,
                 event: @escaping ControllerHandler) -> Bool {
        disconnect()
        guard grant.controller.publicKey == identity.publicKey, let grantID = UUID(uuidString: grant.id) else { return false }
        let id = UUID()
        dial = Dial(id: id, grant: grant, identity: identity, send: send, event: event)
        let started = launch(id: id, grantID: grantID, operation: "S", payload: "") { [weak self] type, text in
            try await self?.receiveController(type: type, text: text, id: id, grantID: grantID) ?? false
        }
        if !started { dial = nil }
        return started
    }

    func acceptAnswer(_ signal: PeerSignal) {
        guard var dial, !dial.answered, let active = connections[dial.id], signal.kind == .answer,
              signal.grantId == dial.grant.id, UUID(uuidString: signal.connectionId) == active.id,
              signal.sdp.utf8.count <= 32_768, signal.isValid(publicKey: dial.grant.host.publicKey) else { return }
        do {
            try Self.write("A", signal.sdp, to: active.input)
            dial.answered = true
            self.dial = dial
        } catch { close(active.id) }
    }

    func request<T: Encodable & Sendable>(_ request: T) -> Bool {
        guard let dial, let active = connections[dial.id], isReady(dial.id) else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let data = try encoder.encode(request)
            guard data.count <= peerRequestByteLimit else { return false }
            try Self.write("M", String(decoding: data, as: UTF8.self), to: active.input)
            return true
        } catch { close(active.id); return false }
    }

    func runGit(_ operation: PeerGitOperation, grantID: String, sessionID: UUID?) async throws -> WorkspaceGitOutput {
        let response = try await call(PeerReadRequest(type: "workspace.git", requestId: UUID(), sessionId: sessionID,
                                                      git: operation), grantID: grantID, timeout: .seconds(90))
        guard let output = response.gitOutput else { throw WorkspaceGitError.failed }
        return output
    }

    func call(_ request: PeerReadRequest, grantID: String, timeout limit: Duration = .seconds(15)) async throws -> PeerReadResponse {
        guard let dial, dial.grant.id == grantID, isReady(dial.id) else { throw PeerOperationError.disconnected }
        guard pendingCall == nil else { throw PeerOperationError.rejected("远端工作区正忙，请稍候。") }
        let id = request.requestId
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { await self?.finishCall(id, result: .failure(PeerOperationError.unknown)) }
            }
            pendingCall = PendingCall(id: id, connectionID: dial.id, continuation: continuation, timeout: timeout)
            if !self.request(request) { finishCall(id, result: .failure(PeerOperationError.disconnected)) }
        }
    }

    private func finishCall(_ id: UUID, result: Result<PeerReadResponse, any Error>) {
        guard let pending = pendingCall, pending.id == id else { return }
        pendingCall = nil
        pending.timeout.cancel()
        pending.continuation.resume(with: result)
    }

    func disconnect() {
        for id in Array(connections.keys) { close(id) }
    }

    private func launch(id: UUID, grantID: UUID, operation: String, payload: String,
                        receive: @escaping @Sendable (UInt8, String) async throws -> Bool) -> Bool {
        guard connections[id] == nil, let executable = Self.helperURL else { return false }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        let stun = ProcessInfo.processInfo.environment["TERMRELAY_PEER_STUN"] ?? "stun:stun.cloudflare.com:3478"
        process.arguments = stun.hasPrefix("stun:") ? [stun] : []
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(32))
        output.fileHandleForReading.readabilityHandler = { reader in
            let bytes = reader.availableData
            if bytes.isEmpty { continuation.finish(); return }
            if case .dropped = continuation.yield(bytes) { continuation.finish() }
        }

        do {
            try process.run()
            try Self.write(operation, payload, to: input.fileHandleForWriting)
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            if process.isRunning { process.terminate() }
            return false
        }
        let listener = Task { [weak self] in
            var buffer = Data()
            for await bytes in frames {
                guard !Task.isCancelled, let self else { break }
                buffer.append(bytes)
                guard buffer.count <= 128 * 1_024 else { break }
                while buffer.count >= 5 {
                    let length = buffer.dropFirst().prefix(4).reduce(0) { ($0 << 8) + Int($1) }
                    guard length <= 64 * 1_024 else { await self.close(id); return }
                    guard buffer.count >= 5 + length else { break }
                    let type = buffer.first!
                    let payload = String(decoding: buffer.dropFirst(5).prefix(length), as: UTF8.self)
                    buffer.removeFirst(5 + length)
                    if !((try? await receive(type, payload)) ?? false) {
                        await self.close(id)
                        return
                    }
                }
            }
            await self?.close(id)
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, await self?.isReady(id) == true else { await self?.close(id); return }
            try? await Task.sleep(for: .seconds(30 * 60))
            if !Task.isCancelled { await self?.close(id) }
        }
        connections[id] = Probe(id: id, grantID: grantID, process: process, input: input.fileHandleForWriting,
                       output: output.fileHandleForReading, listener: listener, timeout: timeout)
        return true
    }

    func rejectNegotiation(_ id: UUID) {
        if !isReady(id) { close(id) }
    }

    func retainAuthorizedGrants(_ grantIDs: Set<String>) {
        for probe in Array(connections.values) where !grantIDs.contains(probe.grantID.uuidString.lowercased()) {
            close(probe.id)
        }
    }

    private func receiveController(type: UInt8, text: String, id: UUID, grantID: UUID) async throws -> Bool {
        guard let dial, dial.id == id, let active = connections[id] else { return false }
        switch UnicodeScalar(type) {
        case "D":
            guard text.utf8.count <= 32_768 else { return false }
            return await dial.send(try PeerSignal.make(grantID: grantID, connectionID: id, kind: .offer,
                                                      sdp: text, identity: dial.identity))
        case "C":
            try Self.write("M", "ping:" + id.uuidString.lowercased(), to: active.input)
            return true
        case "M":
            if text == "pong:" + id.uuidString.lowercased(), dial.answered, !isReady(id) {
                ready.insert(id)
                dial.event(.connected)
                return true
            }
            guard isReady(id) else { return false }
            let data = Data(text.utf8)
            if let fragment = try? JSONDecoder().decode(PeerReplyFragment.self, from: data), fragment.type == "workspace.reply.part" {
                receiveCallFragment(fragment)
            } else if let result = try? JSONDecoder().decode(PeerReadResponse.self, from: data), result.type == "peer.read.result" {
                dial.event(.read(result))
            } else if let ack = try? JSONDecoder().decode(PeerCommandAcknowledgement.self, from: data), ack.type == "turn.ack" {
                dial.event(.acknowledgement(ack))
            } else { return false }
            return true
        default:
            return false
        }
    }

    private func receive(type: UInt8, text: String, id: UUID, grantID: UUID,
                         identity: PeerIdentity, send: SendSignal, read: @escaping Read, execute: @escaping Execute,
                         terminalInput: TerminalInput) async throws -> Bool {
        guard let active = connections[id] else { return false }
        switch UnicodeScalar(type) {
        case "D":
            guard text.utf8.count <= 32_768 else { return false }
            let answer = try PeerSignal.make(grantID: grantID, connectionID: id, kind: .answer, sdp: text, identity: identity)
            return await send(answer)
        case "C":
            return true
        case "M":
            let nonce = id.uuidString.lowercased()
            if text == "ping:" + nonce {
                ready.insert(id)
                try Self.write("M", "pong:" + nonce, to: active.input)
                return true
            }
            guard isReady(id), text.utf8.count <= peerRequestByteLimit else { return false }
            let data = Data(text.utf8)
            let response: Data
            if let input = try? JSONDecoder().decode(PeerTerminalInput.self, from: data), input.type == "terminal.input" {
                await terminalInput(input)
                return true
            } else if let request = try? JSONDecoder().decode(PeerReadRequest.self, from: data), request.type == "workspace.reply.next" {
                if let reply = callReplies[id], request.requestId == reply.requestID, request.replyOffset == reply.nextOffset {
                    try writeCallChunk(reply, connection: active)
                }
                return true
            } else if let request = try? JSONDecoder().decode(PeerReadRequest.self, from: data),
                      ["workspace.git", "session.attachment", "workspace.shortcuts", "workspace.directories",
                       "session.file.preview"].contains(request.type) {
                callReplies[id] = nil
                if servingCalls.insert(id).inserted {
                    Task { [weak self] in
                        let result = await read(request)
                        await self?.sendCallReply(result, connectionID: id)
                    }
                } else {
                    try startCallReply(PeerReadResponse(type: "peer.read.result", requestId: request.requestId,
                                                       error: WorkspaceGitError.busy.localizedDescription), connection: active)
                }
                return true
            } else if let request = try? JSONDecoder().decode(PeerReadRequest.self, from: data),
               ["sessions.list", "session.read", "terminal.read"].contains(request.type) {
                var result = await read(request)
                let encoder = JSONEncoder()
                var frame = try encoder.encode(result)
                if var conversation = result.conversation {
                    while frame.count > 64 * 1_024, conversation.discardOldestMessage() {
                        result.conversation = conversation
                        frame = try encoder.encode(result)
                    }
                }
                if frame.count > 64 * 1_024 {
                    result = PeerReadResponse(type: "peer.read.result", requestId: request.requestId, error: "远端会话数据超过直连容量")
                    frame = try encoder.encode(result)
                }
                if request.type == "session.read", connections[id] != nil {
                    reviewedApprovals[id] = result.conversation.map { ($0.sessionId, $0.approvals) }
                    reviewedQuestions[id] = result.conversation.map { conversation in
                        var questions: [String: String] = [:]
                        for item in conversation.timeline ?? [] {
                            if case .userInput(let input) = item, input.answers == nil {
                                questions[input.id] = input.request.turnID
                            }
                        }
                        return (conversation.sessionId, questions)
                    }
                }
                response = frame
            } else if let request = try? JSONDecoder().decode(PeerCommandRequest.self, from: data),
                      ["turn.start", "turn.status", "turn.interrupt", "config.set", "approval.resolve",
                       "session.create", "session.stop", "session.close", "todo.add", "todo.remove", "terminal.probe",
                       "userInput.resolve", "approval.policy"].contains(request.type) {
                response = try JSONEncoder().encode(await handle(request, connectionID: id, grantID: grantID, execute: execute))
            } else { return false }
            guard connections[id] != nil, response.count <= 64 * 1_024 else { return false }
            try Self.write("M", String(decoding: response, as: UTF8.self), to: active.input)
            return true
        default:
            return false
        }
    }

    private func sendCallReply(_ response: PeerReadResponse, connectionID: UUID) {
        servingCalls.remove(connectionID)
        guard let connection = connections[connectionID], isReady(connectionID) else { return }
        do { try startCallReply(response, connection: connection) }
        catch { close(connectionID) }
    }

    private func startCallReply(_ response: PeerReadResponse, connection: Probe) throws {
        let encoder = JSONEncoder()
        var data = try encoder.encode(response)
        if data.count > PeerReplyFragment.byteLimit {
            let filePreview = response.filePreview.map { _ in FilePreviewResult(requestId: response.requestId, status: .too_large) }
            data = try encoder.encode(PeerReadResponse(type: response.type, requestId: response.requestId,
                                                       error: filePreview == nil ? "远端响应超出直连大小上限。" : nil,
                                                       filePreview: filePreview))
        }
        try writeCallChunk(CallReply(requestID: response.requestId, data: data, nextOffset: 0), connection: connection)
    }

    private func writeCallChunk(_ reply: CallReply, connection: Probe) throws {
        let end = min(reply.nextOffset + PeerReplyFragment.chunkSize, reply.data.count)
        let fragment = PeerReplyFragment(type: "workspace.reply.part", requestId: reply.requestID, offset: reply.nextOffset,
                                       isLast: end == reply.data.count, bytes: reply.data.subdata(in: reply.nextOffset..<end))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let frame = try encoder.encode(fragment)
        try Self.write("M", String(decoding: frame, as: UTF8.self), to: connection.input)
        callReplies[connection.id] = fragment.isLast ? nil
            : CallReply(requestID: reply.requestID, data: reply.data, nextOffset: end)
    }

    private func receiveCallFragment(_ fragment: PeerReplyFragment) {
        guard var pending = pendingCall, fragment.requestId == pending.id else { return }
        guard fragment.offset == pending.bytes.count, !fragment.bytes.isEmpty,
              fragment.bytes.count <= PeerReplyFragment.chunkSize,
              pending.bytes.count + fragment.bytes.count <= PeerReplyFragment.byteLimit else {
            finishCall(pending.id, result: .failure(PeerOperationError.unknown))
            return
        }
        pending.bytes.append(fragment.bytes)
        if fragment.isLast {
            guard let response = try? JSONDecoder().decode(PeerReadResponse.self, from: pending.bytes),
                  response.requestId == pending.id else {
                finishCall(pending.id, result: .failure(PeerOperationError.unknown))
                return
            }
            if let error = response.error {
                finishCall(pending.id, result: .failure(PeerOperationError.rejected(error)))
            } else {
                finishCall(pending.id, result: .success(response))
            }
        } else {
            pendingCall = pending
            if !request(PeerReadRequest(type: "workspace.reply.next", requestId: pending.id, replyOffset: pending.bytes.count)) {
                finishCall(pending.id, result: .failure(PeerOperationError.unknown))
            }
        }
    }

    private func handle(_ request: PeerCommandRequest, connectionID: UUID, grantID: UUID, execute: @escaping Execute) async -> PeerCommandAcknowledgement {
        let key = ReceiptKey(grantID: grantID, sessionID: request.sessionId, commandID: request.commandId)
        let ack = { (status: String, message: String?) in
            PeerCommandAcknowledgement(type: "turn.ack", sessionId: request.sessionId.uuidString.lowercased(),
                                commandId: request.commandId.uuidString.lowercased(),
                                status: status, message: message.map { String($0.prefix(256)) })
        }
        let report = { (result: RemoteCommandResult) in
            let rejectionCodes = [
                "peer_invalid_command", "peer_session_unavailable", "todo_waiting", "todo_unavailable", "todo_invalid",
                "todo_full", "todo_missing", "attachment_busy", "attachment_failed", "image_input_unsupported",
                "unavailable", "limit", "invalid_subdirectory", "create_folder_failed", "startup_failed",
                "agent_not_ready", "agent_config_busy", "agent_config_failed",
            ]
            let status = result.succeeded ? "completed"
                : rejectionCodes.contains(result.errorCode ?? "") ? "rejected" : "unknown"
            return ack(status, result.message)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let encoded = try? encoder.encode(request) else { return ack("rejected", nil) }
        let hash = SHA256.hash(data: encoded)
        if let receipt = receipts[key] {
            if request.type != "turn.status", hash != receipt.requestHash {
                return ack("unknown", nil)
            }
            let result = await receipt.result.value
            return report(result)
        }
        guard request.type != "turn.status" else { return ack("unknown", nil) }
        // Keep recent receipts across reconnects. Refuse further turns at the bound rather than discard live receipts.
        let threshold = Date.now.addingTimeInterval(-30 * 60)
        receipts = receipts.filter { $0.value.createdAt > threshold }
        guard receipts.count < 128 else { return ack("rejected", "Too many recent P2P commands.") }
        if request.type == "approval.resolve" {
            guard let (sessionID, approvals) = reviewedApprovals[connectionID], sessionID == request.sessionId,
                  approvals.contains(where: {
                      $0.id == request.approvalId && $0.turnId == request.turnId
                          && (($0.canAllowOnce && request.decision == "allowOnce") || ($0.canDeny && request.decision == "deny"))
                  }) else { return ack("rejected", "请重新打开远端审批请求。") }
        }
        if request.type == "userInput.resolve" {
            guard let (sessionID, questions) = reviewedQuestions[connectionID], sessionID == request.sessionId,
                  let inputID = request.userInputID, let turnID = request.turnId,
                  questions[inputID] == turnID else { return ack("rejected", "请重新打开远端问答请求。") }
        }
        let result = Task { await execute(request) }
        receipts[key] = Receipt(requestHash: hash, result: result, createdAt: .now)
        let outcome = await result.value
        return report(outcome)
    }

    private func isReady(_ id: UUID) -> Bool { connections[id] != nil && ready.contains(id) }

    private func close(_ id: UUID) {
        guard let probe = connections.removeValue(forKey: id) else { return }
        servingCalls.remove(id)
        callReplies[id] = nil
        if let pending = pendingCall, pending.connectionID == id {
            finishCall(pending.id, result: .failure(PeerOperationError.unknown))
        }
        ready.remove(id)
        reviewedApprovals.removeValue(forKey: id)
        reviewedQuestions.removeValue(forKey: id)
        if let dial, dial.id == id {
            self.dial = nil
            dial.event(.closed)
        }
        probe.listener.cancel()
        probe.timeout.cancel()
        probe.output.readabilityHandler = nil
        try? probe.input.close()
        if probe.process.isRunning { probe.process.terminate() }
    }

    private static var helperURL: URL? {
        guard #available(macOS 15.0, *) else { return nil }
        let url = ProcessInfo.processInfo.environment["TERMRELAY_PEER_HELPER"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/termrelay-peer")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private static func write(_ operation: String, _ text: String, to file: FileHandle) throws {
        let payload = Data(text.utf8)
        var length = UInt32(payload.count).bigEndian
        var frame = Data(operation.utf8)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try file.write(contentsOf: frame)
    }
}
