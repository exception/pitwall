import SwiftUI

/// Keep the header and composer available. Fast opens never flash a placeholder.
struct ChatLoadingView: View {
    let engine: EngineKind
    let progress: Double?
    @State private var visible = false
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                Capsule().fill(Color.accentColor.opacity(0.13)).frame(width: 122, height: 23)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                HStack(alignment: .top, spacing: 10) {
                    PickerIcon.engine(engine).image(size: 18)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().frame(height: 8)
                        Capsule().frame(height: 8).padding(.trailing, 24)
                        Capsule().frame(width: 92, height: 8)
                    }
                    .foregroundStyle(Color.primary.opacity(0.11))
                    .padding(.top, 4)
                }
            }
            .accessibilityHidden(true)
            .opacity(pulse ? 0.6 : 1)
            VStack(spacing: 10) {
                HStack(spacing: 7) {
                    if progress == nil && Motion.on && !reduceMotion { ProgressView().controlSize(.small) }
                    Text("Loading conversation…")
                    if let progress { Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                }.font(.callout).foregroundStyle(.secondary)
                if let progress {
                    GeometryReader { geo in
                        Capsule().fill(Color.primary.opacity(0.09))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.accentColor).frame(width: geo.size.width * progress)
                            }
                    }.frame(height: 4)
                }
            }
        }
        .frame(width: 226)
        .padding(16)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let animate = Motion.on && !reduceMotion
            withAnimation(animate ? Motion.ease(0.14) : nil) { visible = true }
            if animate {
                withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) { pulse = true }
            }
        }
    }
}
