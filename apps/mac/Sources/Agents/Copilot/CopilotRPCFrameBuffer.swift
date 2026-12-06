import Foundation

final class CopilotRPCFrameBuffer: @unchecked Sendable {
    private static let separator = Data("\r\n\r\n".utf8)
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var buffer = Data()
    private var length: Int?
    private var finished = false

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    static func frame(_ body: Data) -> Data {
        Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    func receive(_ bytes: Data) {
        lock.withLock {
            guard !finished else { return }
            buffer.append(bytes)
            while true {
                if length == nil {
                    guard let separator = buffer.range(of: Self.separator) else {
                        if buffer.count > 4096 { fail() }
                        return
                    }
                    guard separator.lowerBound - buffer.startIndex <= 4096,
                          let header = String(data: buffer.prefix(upTo: separator.lowerBound), encoding: .ascii),
                          let line = header.components(separatedBy: "\r\n").first(where: {
                              $0.lowercased().hasPrefix("content-length:")
                          }),
                          let size = Int(line.dropFirst("Content-Length:".count).trimmingCharacters(in: .whitespaces)),
                          (1...1_048_576).contains(size) else {
                        fail()
                        return
                    }
                    length = size
                    buffer.removeSubrange(buffer.startIndex..<separator.upperBound)
                }
                guard let length, buffer.count >= length else { return }
                continuation.yield(Data(buffer.prefix(length)))
                buffer.removeFirst(length)
                self.length = nil
            }
        }
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            if length != nil || !buffer.isEmpty {
                fail()
            } else {
                finished = true
                continuation.finish()
            }
        }
    }

    private func fail() {
        finished = true
        continuation.finish(throwing: AgentError.protocolFailure("Copilot 用量响应格式错误或超出大小限制"))
    }
}
