import SwiftUI

/// Fast opens need no placeholder. Longer ones show a single quiet label
/// until the current conversation is ready, without simulating a reply.
struct ChatLoadingView: View {
    @State private var visible = false

    var body: some View {
        Text("Opening conversation…")
            .font(.callout).foregroundStyle(.secondary)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .task {
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { visible = true }
            }
    }
}
