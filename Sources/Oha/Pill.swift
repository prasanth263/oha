import AppKit
import SwiftUI

final class PillModel: ObservableObject {
    @Published var text = ""
    @Published var symbol = "waveform"
    @Published var animating = false
}

private struct PillView: View {
    @ObservedObject var model: PillModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: model.symbol)
                .symbolEffect(.variableColor.iterative, isActive: model.animating)
                .font(.system(size: 13, weight: .semibold))
            Text(model.text)
                .font(.system(size: 12.5, weight: .medium))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(Capsule().fill(.black.opacity(0.82)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .fixedSize()
        .padding(6)
    }
}

/// Small status capsule at the top centre of the screen. Never takes focus or clicks.
@MainActor
final class Pill {
    private let model = PillModel()
    private let panel: NSPanel
    private let host: NSHostingView<PillView>
    private var hideTimer: Timer?

    init() {
        host = NSHostingView(rootView: PillView(model: model))
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = host
    }

    func show(_ text: String, symbol: String, animating: Bool = false, autoHide: TimeInterval? = nil) {
        hideTimer?.invalidate()
        model.text = text
        model.symbol = symbol
        model.animating = animating
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 4,
                                  width: size.width, height: size.height), display: true)
        }
        panel.orderFrontRegardless()
        if let autoHide {
            hideTimer = Timer.scheduledTimer(withTimeInterval: autoHide, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.hide() }
            }
        }
    }

    func hide() {
        hideTimer?.invalidate()
        model.animating = false
        panel.orderOut(nil)
    }
}
