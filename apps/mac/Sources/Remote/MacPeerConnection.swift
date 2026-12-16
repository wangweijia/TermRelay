import Darwin
import Foundation
import CryptoKit

actor MacPeerConnection {
    typealias SendSignal = @Sendable (PeerSignal) async -> Bool
    typealias Execute = @Sendable (PeerCommandRequest) async -> RemoteCommandResult
    typealias Read = @Sendable (PeerReadRequest) async -> PeerReadResponse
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

    func accept(_ offer: PeerSignal, identity: PeerIdentity, grant: PeerGrant, lanOnly: Bool, send: @escaping SendSignal,
                read: @escaping Read, execute: @escaping Execute) {
        guard connections.count < 8, offer.kind == .offer, offer.grantId == grant.id,
              grant.host.publicKey == identity.publicKey,
              offer.isValid(publicKey: grant.controller.publicKey), offer.sdp.utf8.count <= 32_768,
              let id = UUID(uuidString: offer.connectionId), let grantID = UUID(uuidString: grant.id) else { return }
        guard !connections.values.contains(where: { $0.grantID == grantID }) else { return }
        recent = recent.filter { $0.value > .now }
        guard recent[id] == nil, recent.count < 128 else { return }
        if launch(id: id, grantID: grantID, operation: "O", payload: offer.sdp, lanOnly: lanOnly, receive: { [weak self] type, message in
            try await self?.receive(type: type, text: message, id: id, grantID: grantID, identity: identity,
                                    send: send, read: read, execute: execute) ?? false
        }) {
            recent[id] = .now.addingTimeInterval(120)
        }
    }

    func connect(grant: PeerGrant, identity: PeerIdentity, lanOnly: Bool, send: @escaping SendSignal,
                 event: @escaping ControllerHandler) -> Bool {
        disconnect()
        guard grant.controller.publicKey == identity.publicKey, let grantID = UUID(uuidString: grant.id) else { return false }
        let id = UUID()
        dial = Dial(id: id, grant: grant, identity: identity, send: send, event: event)
        let started = launch(id: id, grantID: grantID, operation: "S", payload: "", lanOnly: lanOnly) { [weak self] type, text in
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
            let data = try JSONEncoder().encode(request)
            guard data.count <= 52 * 1_024 else { return false }
            try Self.write("M", String(decoding: data, as: UTF8.self), to: active.input)
            return true
        } catch { close(active.id); return false }
    }

    func disconnect() {
        for id in Array(connections.keys) { close(id) }
    }

    private func launch(id: UUID, grantID: UUID, operation: String, payload: String, lanOnly: Bool,
                        receive: @escaping @Sendable (UInt8, String) async throws -> Bool) -> Bool {
        guard connections[id] == nil, let executable = Self.helperURL else { return false }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        let stun = ProcessInfo.processInfo.environment["TERMRELAY_PEER_STUN"] ?? "stun:stun.cloudflare.com:3478"
        process.arguments = !lanOnly && stun.hasPrefix("stun:") ? [stun] : []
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
            if let result = try? JSONDecoder().decode(PeerReadResponse.self, from: data), result.type == "peer.read.result" {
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
                         identity: PeerIdentity, send: SendSignal, read: Read, execute: @escaping Execute) async throws -> Bool {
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
            guard isReady(id), text.utf8.count <= 52 * 1_024 else { return false }
            let data = Data(text.utf8)
            let response: Data
            if let request = try? JSONDecoder().decode(PeerReadRequest.self, from: data),
               ["sessions.list", "session.read"].contains(request.type) {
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
                }
                response = frame
            } else if let request = try? JSONDecoder().decode(PeerCommandRequest.self, from: data),
                      ["turn.start", "turn.status", "turn.interrupt", "config.set", "approval.resolve"].contains(request.type) {
                response = try JSONEncoder().encode(await handle(request, connectionID: id, grantID: grantID, execute: execute))
            } else { return false }
            guard connections[id] != nil, response.count <= 64 * 1_024 else { return false }
            try Self.write("M", String(decoding: response, as: UTF8.self), to: active.input)
            return true
        default:
            return false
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
            let rejectionCodes = ["peer_invalid_command", "peer_session_unavailable", "todo_waiting", "attachment_busy", "attachment_failed"]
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
        let result = Task { await execute(request) }
        receipts[key] = Receipt(requestHash: hash, result: result, createdAt: .now)
        let outcome = await result.value
        return report(outcome)
    }

    private func isReady(_ id: UUID) -> Bool { connections[id] != nil && ready.contains(id) }

    private func close(_ id: UUID) {
        guard let probe = connections.removeValue(forKey: id) else { return }
        ready.remove(id)
        reviewedApprovals.removeValue(forKey: id)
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
