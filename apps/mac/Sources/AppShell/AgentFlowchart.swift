import SwiftUI

@MainActor
struct AgentFlowchart {
    struct Edge {
        let from: String
        let to: String
        let label: String
    }

    let labels: [String: String]
    let edges: [Edge]
    let rows: [[String]]

    private static let header = /^(?:flowchart|graph)[ \t]+(?:TD|TB)$/
    private static let node = /^([A-Za-z_][A-Za-z0-9_-]*?)(?:\["([^"\r\n]{1,80})"\])?(?=\s*(?:-->|$))/
    private static let arrow = /^-->\s*(?:\|([^|\r\n]{1,40})\|\s*)?/
    private static let rawLine = /^\s*[A-Za-z_][A-Za-z0-9_-]*(?:\["[^"\r\n]+"\]|\s*-->)/

    init?(_ source: String) {
        guard source.utf8.count <= 8_192 else { return nil }
        let lines = source.components(separatedBy: "\n")
        guard let header = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              header.wholeMatch(of: Self.header) != nil else { return nil }
        var labels: [String: String] = [:]
        var ids: [String] = []
        var edges: [Edge] = []
        for line in lines.dropFirst() {
            var rest = line.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            if rest.isEmpty { continue }
            var previous: String?
            var label = ""
            while true {
                guard let match = rest.prefixMatch(of: Self.node) else { return nil }
                let id = String(match.1)
                if labels[id] == nil { ids.append(id) }
                labels[id] = match.2.map(String.init) ?? labels[id] ?? id
                if let previous { edges.append(Edge(from: previous, to: id, label: label)) }
                guard ids.count <= 32, edges.count <= 64 else { return nil }
                rest = rest[match.range.upperBound...].drop(while: \.isWhitespace)
                if rest.isEmpty { break }
                guard let arrow = rest.prefixMatch(of: Self.arrow) else { return nil }
                previous = id
                label = arrow.1.map(String.init) ?? ""
                rest = rest[arrow.range.upperBound...]
            }
        }
        guard !ids.isEmpty else { return nil }
        var rows: [[String]] = []
        while !ids.isEmpty {
            let pending = Set(ids)
            let ready = ids.filter { id in !edges.contains { $0.to == id && pending.contains($0.from) } }
            let row = ready.isEmpty ? Array(ids.prefix(1)) : ready
            rows.append(row)
            ids.removeAll { row.contains($0) }
        }
        self.labels = labels
        self.edges = edges
        self.rows = rows
    }

    enum Section {
        case text(String)
        case chart(AgentFlowchart)
    }

    static func split(_ text: String) -> [Section]? {
        guard text.contains("flowchart") || text.contains("graph ") else { return nil }
        let lines = text.components(separatedBy: "\n")
        var sections: [Section] = []
        var start = 0
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            var end = index + 1
            var chart: AgentFlowchart?
            if let fence = line.first, fence == "`" || fence == "~" {
                let marker = String(line.prefix { $0 == fence })
                if marker.count >= 3 {
                    while end < lines.count {
                        let closer = lines[end].trimmingCharacters(in: .whitespacesAndNewlines)
                        if closer.count >= marker.count, closer.allSatisfy({ $0 == fence }) { break }
                        end += 1
                    }
                    if end < lines.count, line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces) == "mermaid" {
                        chart = AgentFlowchart(lines[(index + 1)..<end].joined(separator: "\n"))
                    }
                    end = min(lines.count, end + 1)
                }
            } else if line.wholeMatch(of: header) != nil {
                var last = index
                while end < lines.count {
                    if lines[end].prefixMatch(of: rawLine) != nil { last = end }
                    else if !lines[end].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
                    end += 1
                }
                end = last + 1
                if last > index { chart = AgentFlowchart(lines[index..<end].joined(separator: "\n")) }
            }
            if let chart {
                if start < index { sections.append(.text(lines[start..<index].joined(separator: "\n"))) }
                sections.append(.chart(chart))
                start = end
            }
            index = end
        }
        guard !sections.isEmpty else { return nil }
        if start < lines.count { sections.append(.text(lines[start...].joined(separator: "\n"))) }
        return sections
    }
}

struct AgentFlowchartView: View {
    let chart: AgentFlowchart

    var body: some View {
        let width = CGFloat(chart.rows.map(\.count).max() ?? 1) * 224 + 64
        let positions = chart.rows.enumerated().reduce(into: [String: CGPoint]()) { result, row in
            for (column, id) in row.element.enumerated() {
                result[id] = CGPoint(x: width / 2 + (CGFloat(column) - CGFloat(row.element.count - 1) / 2) * 224,
                                     y: CGFloat(row.offset) * 116 + 44)
            }

        }
        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for edge in chart.edges {
                        guard let a = positions[edge.from], let b = positions[edge.to] else { continue }
                        let direction: CGFloat = b.y >= a.y ? 1 : -1
                        let start = CGPoint(x: a.x, y: a.y + direction * 26)
                        let end = CGPoint(x: b.x, y: b.y - direction * 26)
                        let bend = (start.y + end.y) / 2
                        var path = Path()
                        var arrow = Path()
                        if edge.from == edge.to {
                            path.move(to: CGPoint(x: a.x + 100, y: a.y + 8))
                            path.addCurve(to: CGPoint(x: a.x + 100, y: a.y - 8),
                                          control1: CGPoint(x: a.x + 116, y: a.y + 8),
                                          control2: CGPoint(x: a.x + 116, y: a.y - 8))
                            arrow.move(to: CGPoint(x: a.x + 106, y: a.y - 13))
                            arrow.addLine(to: CGPoint(x: a.x + 100, y: a.y - 8))
                            arrow.addLine(to: CGPoint(x: a.x + 107, y: a.y - 4))
                        } else if b.y < a.y {
                            path.move(to: CGPoint(x: a.x, y: a.y + 26))
                            path.addLine(to: CGPoint(x: a.x, y: a.y + 34))
                            path.addLine(to: CGPoint(x: width - 10, y: a.y + 34))
                            path.addLine(to: CGPoint(x: width - 10, y: b.y - 36))
                            path.addLine(to: CGPoint(x: b.x, y: b.y - 36))
                            path.addLine(to: CGPoint(x: b.x, y: b.y - 26))
                            arrow.move(to: CGPoint(x: b.x - 4, y: b.y - 33))
                            arrow.addLine(to: CGPoint(x: b.x, y: b.y - 26))
                            arrow.addLine(to: CGPoint(x: b.x + 4, y: b.y - 33))
                        } else {
                            path.move(to: start)
                            path.addCurve(to: end, control1: CGPoint(x: start.x, y: bend),
                                          control2: CGPoint(x: end.x, y: bend))
                            arrow.move(to: CGPoint(x: end.x - 4, y: end.y - direction * 7))
                            arrow.addLine(to: end)
                            arrow.addLine(to: CGPoint(x: end.x + 4, y: end.y - direction * 7))
                        }
                        context.stroke(path, with: .color(.secondary), lineWidth: 1)
                        context.stroke(arrow, with: .color(.secondary), lineWidth: 1.5)
                        if !edge.label.isEmpty {
                            context.draw(Text(edge.label).font(.caption2), at: CGPoint(x: (a.x + b.x) / 2, y: bend - 9))
                        }
                    }
                }
                .accessibilityHidden(true)
                ForEach(chart.rows.flatMap { $0 }, id: \.self) { id in
                    if let position = positions[id] {
                        Text(chart.labels[id] ?? id)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 6)
                            .frame(width: 200, height: 52)
                            .background(.background, in: RoundedRectangle(cornerRadius: 8))
                            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.5)) }
                            .position(position)
                    }
                }
            }
            .frame(width: width, height: CGFloat(chart.rows.count) * 116 - 28)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("流程图")
    }
}

struct AgentFormattedReply: View {
    let text: String
    var markdown = true
    var diagrams = true
    var allowsFileLinks = true
    @State private var expanded = false

    var body: some View {
        if text.utf8.count > 8192 && !expanded {
            VStack(alignment: .leading) {
                AgentMarkdownView(text: String(text.prefix(240)) + "…", markdown: false)
                Button("展开完整内容") { expanded = true }
            }
        } else if markdown, diagrams, let sections = AgentFlowchart.split(text) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(sections.indices, id: \.self) { index in
                    switch sections[index] {
                    case .text(let content): formattedText(content)
                    case .chart(let chart): AgentFlowchartView(chart: chart)
                    }
                }
            }
        } else if markdown, diagrams {
            formattedText(text)
        } else {
            AgentMarkdownView(text: text, markdown: markdown, allowsFileLinks: allowsFileLinks)
        }
    }

    @ViewBuilder private func formattedText(_ content: String) -> some View {
        let sections = AgentMarkdownSection.split(content)
        if sections.contains(where: { if case .code = $0 { true } else { false } }) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(sections.indices, id: \.self) { index in
                    switch sections[index] {
                    case .text(let prose):
                        if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            AgentMarkdownView(text: prose.trimmingCharacters(in: .newlines), allowsFileLinks: allowsFileLinks)
                        }
                    case .code(let code):
                        ScrollView(.horizontal) {
                            AgentMarkdownView(text: code, markdown: false, style: .codeBlock)
                                .padding(10)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary).allowsHitTesting(false) }
                    }
                }
            }
            .contextMenu {
                Button("复制完整回复") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
        } else {
            AgentMarkdownView(text: content, allowsFileLinks: allowsFileLinks)
        }
    }
}
