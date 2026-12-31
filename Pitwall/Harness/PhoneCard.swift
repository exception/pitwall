import AppKit
import SwiftUI

/// A send_to_phone call in a chat: the message the user got on their phone,
/// highlighted, with its files and whether Telegram took it.
struct PhoneCard: View {
    let id: String
    @ObservedObject private var sends = PhoneSends.shared
    @Environment(\.imageAnnotator) private var annotator

    /// The send a tool call made (its result names it), once there is one.
    static func sendID(_ call: ToolCall) -> String? {
        guard call.name == "mcp__pitwall__send_to_phone", call.status == .done, let r = call.result,
              let m = r.range(of: "p-[0-9a-f]{8}", options: .regularExpression) else { return nil }
        let id = String(r[m])
        return PhoneSends.shared.find(id) == nil ? nil : id
    }

    var body: some View {
        if let p = sends.find(id) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "paperplane.fill").font(.system(size: 11))
                        .foregroundStyle(Color(ns: Theme.blue))
                    Text("Sent to your phone").font(.system(size: 12, weight: .semibold))
                    status(p)
                    Spacer(minLength: 0)
                    Text(p.sentAt.elapsedShort).font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                if let t = p.title { Text(t).font(.system(size: 14, weight: .semibold)).textSelection(.enabled) }
                if !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { MessageText(text: p.text) }
                if !p.files.isEmpty { files(p) }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(ns: Theme.blue).opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(ns: Theme.blue).opacity(0.35), lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sent to your phone: \(p.title ?? p.text)")
        }
    }

    @ViewBuilder private func status(_ p: PhoneSend) -> some View {
        switch p.status {
        case .sending: Text("Sending…").font(.system(size: 11)).foregroundStyle(.secondary)
        case .sent: Text("Telegram").font(.system(size: 11)).foregroundStyle(.secondary)
        case .failed:
            Text("Couldn't send").font(.system(size: 11, weight: .medium)).foregroundStyle(Color(ns: Theme.color(for: .error)))
                .help(p.error ?? "")
        }
    }

    private func files(_ p: PhoneSend) -> some View {
        let images = p.files.indices.filter { p.files[$0].kind == .image }
        let others = p.files.indices.filter { p.files[$0].kind != .image }
        return VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(images, id: \.self) { i in
                            if let u = sends.fileURL(p.id, i), let img = NSImage(contentsOf: u) {
                                Button { if let annotator { annotator.url = u } else { NSWorkspace.shared.open(u) } } label: {
                                    Image(nsImage: img).resizable().scaledToFit().frame(maxHeight: 140)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain).help(annotator == nil ? p.files[i].name : "Comment on " + p.files[i].name)
                                .contextMenu { Button("Open original") { NSWorkspace.shared.open(u) } }
                            }
                        }
                    }
                }
            }
            ForEach(others, id: \.self) { i in
                let f = p.files[i]
                Button { if let u = sends.fileURL(p.id, i) { NSWorkspace.shared.open(u) } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: f.kind == .html ? "safari" : "doc").font(.system(size: 11))
                        Text(f.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain).help(f.kind == .html ? "Open in your browser" : "Open")
            }
        }
    }
}
