import SwiftUI

extension Color {
    static let persistentEffort = Color(ns: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.77, green: 0.62, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.41, green: 0.21, blue: 0.73, alpha: 1)
    })
}

/// The strip above the composer while an agent works: what it's doing in
/// words, for how long, and how much it has written.
struct ActivityBar: View {
    let activity: Activity
    let tint: Color
    let tokens: Int
    var persistent = false
    var connectors: [ConnectorUse] = []
    var jump: (String) -> Void = { _ in }
    var onTapWaiting: (() -> Void)?

    var body: some View {
        let waiting = activity.phase == .waiting
        let current = waiting ? nil : connectors.first
        HStack(spacing: 9) {
            if persistent && !waiting {
                HStack(spacing: 6) {
                    Image(systemName: "infinity").foregroundStyle(Color.persistentEffort).fontWeight(.semibold)
                    Text("Working")
                    if let since = activity.since { ElapsedText(since: since).foregroundStyle(.secondary) }
                }
                .font(.system(size: 12)).monospacedDigit().fixedSize()
                .padding(.horizontal, 10).frame(height: 26)
                .background(.primary.opacity(0.07), in: Capsule())
                .overlay(Capsule().stroke(.primary.opacity(0.09)))
            }
            if current != nil {
                ConnectorStack(uses: connectors, jump: jump)
            } else if waiting || !persistent {
                ActivityGlyph(phase: activity.phase, tint: waiting ? Color(ns: Theme.amber) : tint)
                .frame(width: 14, height: 14)
            }
            ShimmerText(text: current?.name ?? activity.verb, active: !waiting && !persistent,
                        size: 13, weight: .semibold, color: waiting ? Theme.amberText : .labelColor)
                .foregroundStyle(waiting ? Color(ns: Theme.amberText) : .primary)
                .lineLimit(1)
                .contentTransition(.opacity)
            if let d = current?.action ?? activity.detail {
                Text(d)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .transition(.opacity)
            }
            Spacer(minLength: 8)
            HStack(spacing: 10) {
                if !persistent || waiting, let since = activity.since { ElapsedText(since: since) }
                if tokens > 0 {
                    Text("↓ " + Self.tokens(tokens)).contentTransition(.numericText())
                }
            }
            .font(.system(size: 11)).monospacedDigit()
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { if waiting { onTapWaiting?() } }
        .animation(.easeOut(duration: 0.2), value: activity.verb)
        .accessibilityElement(children: current == nil ? .combine : .contain)
    }

    static func tokens(_ n: Int) -> String {
        n < 1000 ? "\(n) tokens" : String(format: "%.1fk tokens", Double(n) / 1000)
    }
}

/// Seconds since a moment, ticking once a second: "8s", "1m 12s".
struct ElapsedText: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Self.format(ctx.date.timeIntervalSince(since)))
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s >= 3600 { return "\(s / 3600)h \(s / 60 % 60)m \(s % 60)s" }
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}

/// A comet circling a faint ring while the agent works; a slow ripple when
/// it's waiting on you. Still frames when Reduce Motion is on. Drawn with
/// Core Animation (see LayerMotion.swift) so it costs the main thread nothing.
struct ActivityGlyph: View {
    let phase: Activity.Phase
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ActivityGlyphLayer(phase: phase, tint: NSColor(tint), reduceMotion: reduceMotion)
            .accessibilityHidden(true)
    }
}

/// Text with a soft highlight sweeping across it. A hidden Text sizes it;
/// the layers draw it.
struct ShimmerText: View {
    let text: String
    var active = true
    var size: CGFloat = 12
    var weight: NSFont.Weight = .regular
    var color: NSColor = .labelColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let label = Text(text).font(.system(size: size, weight: Font.Weight(weight)))
        if !active || reduceMotion {
            label.foregroundStyle(Color(ns: color))
        } else {
            label.lineLimit(1).hidden()
                .overlay {
                    ShimmerTextLayer(text: text, font: .systemFont(ofSize: size, weight: weight), color: color, reduceMotion: reduceMotion)
                        // Animated resizes of a platform view stop reporting
                        // sizes partway, leaving the text cut short: jump.
                        .transaction { $0.animation = nil }
                }
                .accessibilityLabel(text)
        }
    }
}

private extension Font.Weight {
    init(_ w: NSFont.Weight) {
        switch w {
        case .semibold: self = .semibold
        case .medium: self = .medium
        case .bold: self = .bold
        default: self = .regular
        }
    }
}

/// Resolve structured tool names only. Text in a prompt or command never implies app use.
struct ConnectorUse: Equatable, Identifiable {
    let id: String
    let name: String
    let action: String
    let itemID: String

    private static let names = [
        "chrome": "Chrome", "linear": "Linear", "notion": "Notion", "telegram": "Telegram",
        "slack": "Slack", "github": "GitHub", "figma": "Figma", "google-drive": "Google Drive",
        "google-calendar": "Google Calendar", "jira": "Jira", "datadog": "Datadog",
        "asana": "Asana", "trello": "Trello", "dropbox": "Dropbox", "gmail": "Gmail"
    ]

    private static let brands = names.keys.sorted { $0.count > $1.count }

    init?(_ tool: ToolCall, itemID: String) {
        let parts = tool.name.components(separatedBy: "__")
        let server: String
        let operation: String
        if parts.count >= 3, parts[0] == "mcp" {
            server = parts[1]
            operation = parts.dropFirst(2).joined(separator: "_")
        } else if let namespace = tool.namespace {
            server = namespace
            operation = tool.name
        } else { return nil }
        let key = server.lowercased().replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-")
        guard !key.isEmpty, key != "pitwall" else { return nil }
        let alias = Self.brands.first { brand in
            key == brand || key.hasSuffix("-" + brand) || key.hasPrefix(brand + "-")
                || key.contains("-" + brand + "-") || operation.lowercased().hasPrefix(brand + "_")
        }
        id = alias ?? key
        name = Self.names[id] ?? key.replacingOccurrences(of: "-", with: " ").capitalized
        self.itemID = itemID
        var words = operation.lowercased().split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        if words.first == id { words.removeFirst() }
        let verbs = ["search": "Searching", "get": "Reading", "list": "Listing", "read": "Reading",
                     "update": "Updating", "create": "Creating", "open": "Opening", "fetch": "Fetching",
                     "send": "Sending", "navigate": "Navigating", "click": "Clicking", "find": "Finding"]
        if let first = words.first { words[0] = verbs[first] ?? first.capitalized }
        action = words.joined(separator: " ")
    }
}

struct ConnectorIcon: View {
    let id: String
    var body: some View {
        Group {
            if let image = NSImage(named: "Connector-" + id) {
                Image(nsImage: image).resizable().scaledToFit()
                    .background { if id == "github" { Circle().fill(.white) } }
            } else if id == "linear" {
                Canvas { context, size in
                    context.scaleBy(x: size.width / 16, y: size.height / 16)
                    context.clip(to: Path(ellipseIn: CGRect(x: 0, y: 0, width: 16, height: 16)))
                    context.fill(Path(CGRect(x: 0, y: 0, width: 16, height: 16)), with: .color(Color(red: 0.4, green: 0.43, blue: 0.95)))
                    context.blendMode = .clear
                    for offset in [1, 5, 9] {
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: offset))
                        path.addLine(to: CGPoint(x: 16, y: 16 + offset))
                        context.stroke(path, with: .color(.black), lineWidth: 1.2)
                    }
                }
            } else if id == "notion" {
                Text("N").font(.system(size: 13, weight: .black, design: .serif)).foregroundStyle(.black)
                    .frame(width: 14, height: 14).background(.white, in: RoundedRectangle(cornerRadius: 2))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(.black, lineWidth: 1))
                    .rotationEffect(.degrees(-5))
            } else {
                Image(systemName: "puzzlepiece.extension.fill").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: 15, height: 15)
    }
}

struct ConnectorStack: View {
    let uses: [ConnectorUse]
    let jump: (String) -> Void
    var body: some View {
        HStack(spacing: -3) {
            ForEach(uses.prefix(3)) { use in
                Button { jump(use.itemID) } label: {
                    ConnectorIcon(id: use.id).padding(1).background(.background, in: Circle())
                }
                .buttonStyle(.plain)
                .help(use.name + "  " + use.action)
                .accessibilityLabel("Show \(use.name) tool call")
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(Motion.when(.easeOut(duration: 0.16)), value: uses.map(\.id))
    }
}

struct RemoteBadge: View {
    let channel: String
    let sessionID: String
    let conversation: Bool
    @State private var open = false
    private var title: String {
        (conversation ? "Continuing on " : "Request sent to ") + (channel == "telegram" ? "Telegram" : "Slack")
    }
    var body: some View {
        Button { open.toggle() } label: {
            ConnectorIcon(id: channel).padding(1).background(.background, in: Circle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                if conversation {
                    Text("Your last message came from this channel. You can keep chatting here.").frame(width: 210, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    Button("Take back here") {
                        open = false
                        AwayRelay.shared.takeBack(sessionID)
                    }
                }
            }.padding(14)
        }
    }
}
