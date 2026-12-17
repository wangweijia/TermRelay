import SwiftUI

struct PeerFilePreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let file: PeerFileLink
    let load: () async throws -> FilePreviewResult
    @State private var result: FilePreviewResult?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(result?.name ?? URL(fileURLWithPath: file.path).lastPathComponent)
                        .font(.headline)
                        .lineLimit(1)
                    Text(file.line.map { "\(file.path):\($0)" } ?? file.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            if let content = result?.content {
                PeerFileText(content: content, line: file.line)
            } else if let error {
                ContentUnavailableView {
                    Label("无法预览文件", systemImage: "doc.badge.ellipsis")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") {
                        self.error = nil
                        attempt += 1
                    }
                }
            } else {
                ProgressView("正在读取远端文件…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 560, idealWidth: 760, minHeight: 340, idealHeight: 520)
        .task(id: attempt) {
            do {
                let response = try await load()
                if response.status == .ok, response.content != nil { result = response }
                else { error = failureDescription(response.status) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func failureDescription(_ status: FilePreviewResult.Status) -> String {
        switch status {
        case .not_found: "远端文件不存在，可能已被移动或删除。"
        case .forbidden: "文件不在当前会话的工作区内，或远端 Mac 无权读取。"
        case .too_large: "文件超过直连预览大小上限。"
        case .unsupported: "此链接不指向支持预览的 UTF-8 文本文件。"
        case .error, .ok: "远端 Mac 无法读取此文件。"
        }
    }
}

private struct PeerFileText: NSViewRepresentable {
    let content: String
    let line: Int?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 12, height: 10)
        text.isEditable = false
        text.isRichText = false
        text.usesFindBar = true
        text.string = content
        text.setAccessibilityLabel("远端文件内容")
        DispatchQueue.main.async {
            text.window?.makeFirstResponder(text)
            if let line, let range = Self.range(for: line, in: content as NSString) {
                text.setSelectedRange(range)
                text.scrollRangeToVisible(range)
            }
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    private static func range(for line: Int, in text: NSString) -> NSRange? {
        guard line > 0 else { return nil }
        var start = 0
        for _ in 1..<line {
            guard start < text.length else { return nil }
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
        }
        if start == text.length { return NSRange(location: start, length: 0) }
        var end = start
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        return NSRange(location: start, length: end - start)
    }
}
