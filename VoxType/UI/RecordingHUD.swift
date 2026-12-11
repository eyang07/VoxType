import AppKit
import SwiftUI

enum HUDState: Equatable {
    case recording(startedAt: Date)
    case processing
    case success(String)
    case notice(String)
    case error(String)
}

/// A small floating pill near the bottom of the screen — the visible
/// feedback channel for dictation (like macOS's own dictation indicator).
/// Non-activating: it never steals focus from the app being dictated into.
@MainActor
final class RecordingHUD {
    private let model = HUDModel()
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    func show(_ state: HUDState) {
        hideWorkItem?.cancel()
        hideWorkItem = nil

        model.state = state
        let panel = ensurePanel()
        positionPanel(panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        switch state {
        case .recording, .processing:
            break
        case .success:
            scheduleHide(after: 1.2)
        case .notice:
            scheduleHide(after: 2.5)
        case .error:
            scheduleHide(after: 5.0)
        }
    }

    func hide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        guard let panel else {
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }

    private func scheduleHide(after delay: TimeInterval) {
        let workItem = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func ensurePanel() -> NSPanel {
        if let panel {
            return panel
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let hostingView = NSHostingView(rootView: HUDView(model: model))
        panel.contentView = hostingView

        self.panel = panel
        return panel
    }

    private func positionPanel(_ panel: NSPanel) {
        guard let screen = NSScreen.main else {
            return
        }
        let size = panel.contentView?.fittingSize ?? NSSize(width: 260, height: 44)
        panel.setContentSize(size)
        let frame = screen.visibleFrame
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + 84
        )
        panel.setFrameOrigin(origin)
    }
}

private final class HUDModel: ObservableObject {
    @Published var state: HUDState = .processing
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 8) {
            icon
            label
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
        .frame(maxWidth: 420)
        .fixedSize()
        .padding(8)
    }

    @ViewBuilder
    private var icon: some View {
        switch model.state {
        case .recording:
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
                .opacity(pulsing ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulsing)
                .onAppear { pulsing = true }
                .onDisappear { pulsing = false }
        case .processing:
            ProgressView()
                .controlSize(.small)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .notice:
            Image(systemName: "doc.on.clipboard.fill")
                .foregroundStyle(.blue)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        }
    }

    @ViewBuilder
    private var label: some View {
        switch model.state {
        case .recording(let startedAt):
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text("Recording  \(elapsed(from: startedAt, to: context.date))")
                    .monospacedDigit()
            }
        case .processing:
            Text("Transcribing…")
        case .success(let message):
            Text(message)
        case .notice(let message), .error(let message):
            Text(message)
                .lineLimit(2)
        }
    }

    private func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
