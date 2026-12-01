import AppKit
import SwiftUI

struct LiveTranscriptView: View {
    @ObservedObject var store: LiveTranscriptStore
    var onClose: () -> Void
    @State private var copied = false
    /// The end of the transcript is on screen: follow new text. Scrolled up to reread, stay put.
    @State private var atEnd = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble.fill").foregroundStyle(.secondary)
                Text("Live transcript").font(.system(size: 12, weight: .semibold))
                Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(LiveTranscriptBuilder.format(store.turns), forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(store.turns.isEmpty)
                .help("Copy Transcript So Far")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help("Hide Live Transcript")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider().opacity(0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy: the end marker must report going off screen as soon as it does.
                    VStack(alignment: .leading, spacing: 8) {
                        if store.turns.isEmpty {
                            Text(placeholder).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        ForEach(Array(store.turns.enumerated()), id: \.offset) { _, turn in
                            (Text(turn.speaker).fontWeight(.semibold) + Text("  ") + Text(turn.text))
                                .font(.system(size: 12))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atEnd = true }
                            .onDisappear { atEnd = false }
                    }
                    .padding(12)
                }
                .onChange(of: store.turns) { _, _ in if atEnd { proxy.scrollTo("end", anchor: .bottom) } }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .frame(width: 460, height: 220)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.12)))
        .padding(10)
    }

    private var status: String {
        switch store.state {
        case .off: return ""
        case .loading: return "· loading the speech model…"
        case .live: return "· rough; the final transcript replaces it"
        case .failed: return "· unavailable"
        }
    }

    private var placeholder: String {
        switch store.state {
        case .loading: return "The speech model is loading (downloaded the first time). What's said meanwhile appears once it's ready."
        case .failed(let message): return "Live transcription stopped: \(message). The recording continues and is transcribed when it ends."
        default: return "Listening…"
        }
    }
}

/// The live transcript, in a panel just above the recording pill.
@MainActor
final class LiveTranscriptPanel {
    static let shared = LiveTranscriptPanel()
    private var panel: OverlayPanel?
    var isVisible: Bool { panel != nil }
    /// Called when the panel opens or closes, so the pill's button can reflect it.
    var onVisibilityChange: ((Bool) -> Void)?

    func toggle() { isVisible ? hide() : show() }

    func show() {
        guard panel == nil else { return }
        LiveTranscriptStore.shared.showsTurns = true
        let panel = OverlayPanel(level: .statusBar)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = true
        let hosting = NSHostingView(rootView: LiveTranscriptView(store: .shared) { [weak self] in self?.hide() })
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        self.panel = panel
        position()
        panel.orderFrontRegardless()
        RecordingIndicator.shared.onMove = { [weak self] in self?.position() }
        onVisibilityChange?(true)
    }

    func hide() {
        guard let panel else { return }
        LiveTranscriptStore.shared.showsTurns = false
        panel.orderOut(nil)
        self.panel = nil
        RecordingIndicator.shared.onMove = nil
        onVisibilityChange?(false)
    }

    /// Centred above the pill, kept on its screen.
    private func position() {
        guard let panel else { return }
        let size = panel.frame.size
        let anchor = RecordingIndicator.shared.frame ?? NSRect(x: activeScreen().visibleFrame.midX, y: activeScreen().visibleFrame.minY, width: 0, height: 0)
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? activeScreen()
        let visible = screen.visibleFrame
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY - 6)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        if origin.y + size.height > visible.maxY { origin.y = anchor.minY - size.height + 6 }
        panel.setFrameOrigin(origin)
    }
}
