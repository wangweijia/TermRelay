import Darwin
import Foundation

enum CopilotReasoningEffort: String, CaseIterable, Sendable {
    case automatic
    case low
    case medium
    case high
    case xhigh
    case max

    var displayName: String {
        switch self {
        case .automatic: "默认"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        case .xhigh: "超高"
        case .max: "最高"
        }
    }

    var launchArguments: [String] {
        self == .automatic ? ["--acp", "--stdio"] : ["--acp", "--stdio", "--effort=\(rawValue)"]
    }
}

final class CopilotACPProcess: @unchecked Sendable, ACPTransport {
    enum Mode: Sendable {
        case acp(CopilotReasoningEffort)
        case quota
        case workspace([String])
    }
    let lines: AsyncThrowingStream<Data, Error>

    private let executableURL: URL
    private let directory: URL
    private let environment: [String: String]
    private let mode: Mode
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stateLock = NSLock()
    private let lineBuffer: JSONLineBuffer
    private let framedBuffer: CopilotRPCFrameBuffer?
    private let exitSemaphore = DispatchSemaphore(value: 0)
    private var process: Process?
    private var inputHandle: FileHandle?
    private var stderrTail = Data()

    init(
        executableURL: URL,
        directory: URL,
        environment: [String: String],
        reasoningEffort: CopilotReasoningEffort = .automatic,
        quotaOnly: Bool = false,
        workspaceArguments: [String]? = nil
    ) {
        self.executableURL = executableURL
        self.directory = directory
        self.environment = environment
        mode = workspaceArguments.map(Mode.workspace) ?? (quotaOnly ? .quota : .acp(reasoningEffort))
        let stream = AsyncThrowingStream<Data, Error>.makeStream()
        lines = stream.stream
        continuation = stream.continuation
        lineBuffer = JSONLineBuffer(continuation: stream.continuation)
        framedBuffer = quotaOnly ? CopilotRPCFrameBuffer(continuation: stream.continuation) : nil
    }

    func start() throws {
        try stateLock.withLock {
            guard process == nil else { return }
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            let error = Pipe()
            process.executableURL = executableURL
            switch mode {
            case .acp(let effort): process.arguments = effort.launchArguments
            case .quota: process.arguments = ["--headless", "--stdio", "--no-auto-update"]
            case .workspace(let arguments): process.arguments = arguments
            }
            process.currentDirectoryURL = directory
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = error
            output.fileHandleForReading.readabilityHandler = { [weak self, lineBuffer, framedBuffer] handle in
                let data = handle.availableData
                guard self != nil else { return }
                if let framedBuffer {
                    if data.isEmpty { framedBuffer.finish() } else { framedBuffer.receive(data) }
                } else if data.isEmpty { lineBuffer.finish() } else { lineBuffer.receive(data) }
            }
            error.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if !data.isEmpty { self?.appendStderr(data) }
            }
            process.terminationHandler = { [weak self, lineBuffer, framedBuffer] process in
                output.fileHandleForReading.readabilityHandler = nil
                error.fileHandleForReading.readabilityHandler = nil
                if let framedBuffer { framedBuffer.finish() } else { lineBuffer.finish() }
                self?.clearProcess(process)
                self?.exitSemaphore.signal()
            }
            try process.run()
            self.process = process
            inputHandle = input.fileHandleForWriting
        }
    }

    func send(_ line: Data) throws {
        try stateLock.withLock {
            guard let inputHandle, process?.isRunning == true else {
                throw AgentError.providerUnavailable("Copilot ACP 进程未运行")
            }
            let data = framedBuffer == nil ? line + Data([0x0A]) : CopilotRPCFrameBuffer.frame(line)
            try inputHandle.write(contentsOf: data)
        }
    }

    func stop() {
        let running: Process? = stateLock.withLock {
            try? inputHandle?.close()
            inputHandle = nil
            return process
        }
        guard let running else {
            continuation.finish()
            return
        }
        guard running.isRunning else { return }
        if exitSemaphore.wait(timeout: .now() + 1) == .success { return }
        running.terminate()
        if exitSemaphore.wait(timeout: .now() + 2) == .success { return }
        Darwin.kill(running.processIdentifier, SIGKILL)
        _ = exitSemaphore.wait(timeout: .now() + 2)
    }

    func diagnosticTail() -> String {
        stateLock.withLock {
            String(decoding: stderrTail, as: UTF8.self)
                .replacingOccurrences(
                    of: #"(?i)(api[_-]?key|token|authorization)\s*[:=]\s*\S+"#,
                    with: "$1=[REDACTED]",
                    options: .regularExpression
                )
        }
    }

    private func appendStderr(_ data: Data) {
        stateLock.withLock {
            stderrTail.append(data)
            if stderrTail.count > 64 * 1_024 {
                stderrTail.removeFirst(stderrTail.count - 64 * 1_024)
            }
        }
    }

    private func clearProcess(_ terminated: Process) {
        stateLock.withLock {
            if process === terminated {
                process = nil
                inputHandle = nil
            }
        }
    }
}