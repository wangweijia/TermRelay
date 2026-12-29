import SwiftUI

struct AgentTranscript<Rows: View>: View {
    let sessionID: UUID
    var directory: URL? = nil
    let isRunning: Bool
    var latestItem: AgentTimelineItem?
    var hasNewerPage = false
    var onJumpToEnd: (() -> Void)? = nil
    var measuresPageBeforeJump = false
    @ViewBuilder let rows: Rows
    @State private var pendingJump = false
    @State private var atEnd = true
    @State private var hasNewOutput = false

    private struct LatestContent: Equatable {
        let item: AgentTimelineItem?
        let hasNewerPage: Bool
    }

    private struct EndAnchor: Hashable { let sessionID: UUID }

    private struct TranscriptLayout: Equatable {
        let atEnd: Bool
        let jump: Bool
    }

    var body: some View {
        // The layout for incoming content can move the bottom before onChange runs.
        let endAnchor = EndAnchor(sessionID: sessionID)
        let wasAtEnd = atEnd
        let jumpAfterLayout = pendingJump && !hasNewerPage
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        if measuresPageBeforeJump {
                            // Remote snapshots are bounded. Measure the current page so
                            // replacing variable-height rows cannot shift the bottom estimate.
                            VStack(alignment: .leading, spacing: 12) {
                                transcriptRows
                                Color.clear.frame(height: 18).id(endAnchor)
                            }
                        } else {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                transcriptRows
                                Color.clear.frame(height: 18)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], 18)
                    .id(sessionID)
                    .onGeometryChange(for: TranscriptLayout.self) { content in
                        let bottom = content.bounds(of: .scrollView)?.maxY ?? 0
                        return TranscriptLayout(atEnd: content.size.height <= bottom + 1, jump: jumpAfterLayout)
                    } action: { layout in
                        atEnd = layout.atEnd
                        if layout.atEnd && !hasNewerPage { hasNewOutput = false }
                        if layout.jump && pendingJump {
                            pendingJump = false
                            if measuresPageBeforeJump {
                                proxy.scrollTo(endAnchor, anchor: .bottom)
                            } else {
                                proxy.scrollTo(sessionID, anchor: .bottom)
                            }
                        }
                    }
                }
                .environment(\.agentLinkDirectory, directory)
                .onAppear {
                    if latestItem != nil && !hasNewerPage { pendingJump = true }
                }
                .onChange(of: LatestContent(item: latestItem, hasNewerPage: hasNewerPage)) { previous, current in
                    if previous.hasNewerPage && !current.hasNewerPage {
                        pendingJump = true
                        return
                    }
                    guard current.item != nil, current.item != previous.item else { return }
                    if wasAtEnd && !previous.hasNewerPage {
                        requestJumpToEnd()
                    } else {
                        hasNewOutput = true
                    }
                }
                Divider()
                Button(action: requestJumpToEnd) {
                    Label(hasNewOutput ? "有新消息" : "跳到末尾", systemImage: "arrow.down.to.line")
                }
                .font(.caption)
                .controlSize(.small)
                .disabled(atEnd && !hasNewerPage)
                .opacity(atEnd && !hasNewerPage ? 0 : 1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder private var transcriptRows: some View {
        rows
        if isRunning { AgentTurnLoadingBubble() }
    }

    private func requestJumpToEnd() {
        onJumpToEnd?()
        hasNewOutput = false
        pendingJump = true
    }
}

struct AgentComposer<AboveInput: View, Input: View, Settings: View>: View {
    var sendTitle: String? = "发送并执行"
    var sendHelp: String = ""
    let canSend: Bool
    let canInterrupt: Bool
    let send: () -> Void
    let interrupt: () -> Void
    @ViewBuilder let aboveInput: AboveInput
    @ViewBuilder let input: Input
    @ViewBuilder let settings: Settings

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            aboveInput
            input
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    settings
                    Spacer(minLength: 0)
                    actions
                }
                VStack(alignment: .leading, spacing: 8) {
                    settings
                    actions.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("中断当前任务", action: interrupt)
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(!canInterrupt)
                .help("取消本次发送后正在执行的任务；不会关闭会话，也不能从中断处继续")
            if let sendTitle {
                Button(sendTitle, action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
                    .help(sendHelp)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct AgentPromptEditor: View {
    @Binding var text: String
    var disabled = false
    let shortcut: ACPSendShortcut
    var onFiles: (([URL]) -> Void)? = nil
    var onImage: ((Data) -> Void)? = nil
    let send: () -> Void

    var body: some View {
        AttachmentTextEditor(text: $text, disabled: disabled, onFiles: onFiles, onImage: onImage) { event in
            guard event.keyCode == 36 || event.keyCode == 76, shortcut.matches(event) else { return false }
            send()
            return true
        }
        .font(.body)
        .frame(minHeight: 56, maxHeight: 110)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
        .accessibilityLabel("会话输入")
    }
}

private extension ACPSendShortcut {
    func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch self {
        case .commandEnter: return modifiers == .command
        case .controlEnter: return modifiers == .control
        case .optionEnter: return modifiers == .option
        case .shiftEnter: return modifiers == .shift
        }
    }
}

struct AgentConfigurationPicker: View {
    let option: AgentConfigOption
    let disabled: Bool
    let setValue: (String) -> Void

    var body: some View {
        Picker(option.name, selection: Binding(get: { option.currentValue }, set: setValue)) {
            ForEach(option.choices, id: \.value) { choice in
                Text(choice.name).tag(choice.value)
            }
        }
        .fixedSize()
        .disabled(disabled)
    }
}

struct AgentConfigurationBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) { content }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct AgentMessageBubble: View {
    let message: AgentMessageViewState
    let sessionID: UUID
    var allowsFileLinks = true
    var loadAttachment: ((ChatAttachment) async -> (available: Bool, data: Data?))? = nil

    private var renderMarkdown: Bool {
        // Long streaming replies use the incremental text path until the final Markdown arrives.
        message.role == .assistant && (!message.isStreaming || message.text.utf8.count < 4096)
    }

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 80) }
            VStack(alignment: .leading, spacing: 5) {
                Text(message.role == .user ? "你" : "Agent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                AgentFormattedReply(text: message.text, markdown: renderMarkdown, diagrams: !message.isStreaming,
                                    allowsFileLinks: allowsFileLinks)
                if message.role == .user {
                    ForEach(message.attachments) { attachment in
                        if allowsFileLinks || loadAttachment != nil {
                            ChatAttachmentCard(attachment: attachment, sessionID: sessionID, loadThumbnail: loadAttachment,
                                               loadOnVisible: loadAttachment != nil)
                        } else {
                            Label(attachment.name, systemImage: "paperclip")
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                }
                ForEach(message.images.indices, id: \.self) { index in
                    AgentMessageImageView(image: message.images[index])
                }
            }
            .padding(12)
            .background(message.role == .user ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            if message.role == .assistant { Spacer(minLength: 30) }
        }
    }
}

struct AgentApprovalPanel<Rows: View>: View {
    let ids: [String]
    @ViewBuilder let rows: Rows
    @State private var isExpanded = true

    var body: some View {
        Group {
            if !ids.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        HStack {
                            Label("待审批 \(ids.count)", systemImage: "checkmark.shield")
                                .font(.headline)
                            Spacer()
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "收起待审批消息" : "展开待审批消息")

                    if isExpanded {
                        ScrollView {
                            LazyVStack(spacing: 8) { rows }
                        }
                        .frame(maxHeight: 460)
                    }
                }
                .padding(10)
                .frame(width: 380)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(.separator) }
                .shadow(radius: 12, y: 5)
            }
        }
        .onChange(of: ids) { old, new in
            if !Set(new).isSubset(of: Set(old)) { isExpanded = true }
        }
    }
}

struct AgentApprovalDetail: View {
    let text: String
    @State private var isShowingFullDetail = false

    var body: some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .lineLimit(isShowingFullDetail ? nil : 6)
            .textSelection(.enabled)
        Button(isShowingFullDetail ? "收起详情" : "展开完整详情") {
            isShowingFullDetail.toggle()
        }
        .buttonStyle(.link)
        .font(.caption)
    }
}
