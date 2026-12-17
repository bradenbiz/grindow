import Cocoa
import SwiftUI

/// A passive HUD: never becomes key, activates the app, or intercepts input.
private final class SwipeGridPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class SwipeGridPresentation: ObservableObject {
    @Published var cells: [[UInt64]] = []
    @Published var spaces: [SpaceInfo] = []
    @Published var selectedID: UInt64 = 0
    @Published var isSwitching = false
    @Published var isVisible = false
}

@MainActor
final class SwipeGridOverlayController {
    private let presentation = SwipeGridPresentation()
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?
    private var displayID: String?

    func show(grid: SpaceGrid, manager: SpaceManager, highlightedSpaceID: UInt64? = nil) {
        present(grid: grid, manager: manager, highlightedSpaceID: highlightedSpaceID)
        scheduleDismiss(afterNanoseconds: 520_000_000)
    }

    /// Shows the HUD immediately when a 3-finger swipe starts and keeps it visible
    /// while fingers remain down (with a safety timeout in case a lift is missed).
    func showHeld(grid: SpaceGrid, manager: SpaceManager, highlightedSpaceID: UInt64? = nil) {
        present(grid: grid, manager: manager, highlightedSpaceID: highlightedSpaceID)
        scheduleDismiss(afterNanoseconds: 2_500_000_000)
    }

    /// Updates the highlighted cell on an already-visible HUD without resetting its frame.
    func updateHighlight(spaceID: UInt64) {
        guard displayID != nil, presentation.isVisible else { return }
        if presentation.selectedID != spaceID {
            presentation.selectedID = spaceID
        }
    }

    func scheduleDismiss(afterNanoseconds delay: UInt64 = 520_000_000) {
        guard displayID != nil else { return }
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
                self?.presentation.isVisible = false
                try await Task.sleep(nanoseconds: 140_000_000)
                self?.hide()
            } catch { /* Another swipe or highlight update restarted the timer. */ }
        }
    }

    private func present(grid: SpaceGrid, manager: SpaceManager, highlightedSpaceID: UInt64?) {
        guard let screen = manager.screen(forDisplayUUID: manager.selectedDisplayID) else { return }
        dismissal?.cancel()
        displayID = manager.selectedDisplayID
        update(grid: grid, manager: manager, highlightedSpaceID: highlightedSpaceID)

        let panel = panel ?? makePanel()
        let naturalSize = SwipeGridOverlayView.naturalSize(rows: grid.rows, columns: grid.columns)
        let scale = min(
            1,
            min(300, screen.visibleFrame.width * 0.34) / naturalSize.width,
            min(210, screen.visibleFrame.height * 0.30) / naturalSize.height
        )
        let size = CGSize(width: naturalSize.width * scale, height: naturalSize.height * scale)
        // Sit quietly near the bottom-center (like macOS's volume HUD) instead of blocking center content.
        let bottomMargin = max(44, screen.visibleFrame.height * 0.08)
        let targetFrame = NSRect(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.minY + bottomMargin,
            width: size.width,
            height: size.height
        )
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false)
        }
        panel.orderFrontRegardless()
        presentation.isVisible = true
    }

    /// Refresh only an existing HUD so background refreshes don't summon it unexpectedly.
    func update(grid: SpaceGrid, manager: SpaceManager, highlightedSpaceID: UInt64? = nil) {
        guard displayID != nil else { return }
        guard displayID == manager.selectedDisplayID else { hide(); return }
        presentation.cells = grid.grid
        presentation.spaces = manager.spaces
        presentation.selectedID = highlightedSpaceID ?? manager.navigationSpaceID
        presentation.isSwitching = manager.isSwitching
        if presentation.isVisible {
            panel?.orderFrontRegardless()
        }
    }

    func bringToFrontIfVisible() {
        guard displayID != nil, presentation.isVisible else { return }
        panel?.orderFrontRegardless()
    }

    /// Instantiates and pre-lays out the panel off-screen at launch so ScreenCaptureKit
    /// excludes its window ID and the very first swipe has zero SwiftUI cold-start stall.
    func ensurePanelCreated() {
        let p = panel ?? makePanel()
        p.setFrame(NSRect(x: -10000, y: -10000, width: 200, height: 120), display: false)
        p.layoutIfNeeded()
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        presentation.isVisible = false
        panel?.orderOut(nil)
        displayID = nil
    }

    private func makePanel() -> NSPanel {
        let panel = SwipeGridPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // Permanently exclude the HUD from ScreenCaptureKit captures with zero per-swipe IPC.
        panel.sharingType = .none
        // Keep the ordinary AppKit fallback just above the transition window.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        let hosting = NSHostingView(rootView: SwipeGridOverlayView(presentation: presentation))
        hosting.sizingOptions = []
        panel.contentView = hosting
        if panel.windowNumber > 0 {
            strafe_pin_overlay_window(CGWindowID(panel.windowNumber))
        }
        self.panel = panel
        return panel
    }
}

struct SwipeGridOverlayView: View {
    @ObservedObject var presentation: SwipeGridPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func naturalSize(rows: Int, columns: Int) -> CGSize {
        let safeCols = max(1, columns)
        let safeRows = max(1, rows)
        return CGSize(
            width: CGFloat(safeCols) * 57 + 20,
            height: CGFloat(safeRows) * 39 + 42
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let columns = presentation.cells.first?.count ?? 1
            let natural = Self.naturalSize(rows: presentation.cells.count, columns: columns)
            let scale = min(geometry.size.width / natural.width, geometry.size.height / natural.height)

            VStack(spacing: 8) {
                VStack(spacing: 5) {
                    ForEach(presentation.cells.indices, id: \.self) { row in
                        HStack(spacing: 5) {
                            ForEach(presentation.cells[row].indices, id: \.self) { column in
                                cell(presentation.cells[row][column])
                            }
                        }
                    }
                }

                HStack(spacing: 4) {
                    if let selectedInfo, selectedInfo.type == .fullscreen {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text(caption)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(12)
            .frame(width: natural.width, height: natural.height)
            .background {
                if reduceTransparency {
                    Color(white: 0.14)
                } else {
                    HUDMaterial()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
            )
            .scaleEffect(scale, anchor: .topLeading)
            .opacity(presentation.isVisible ? 0.86 : 0)
            .animation(reduceMotion || presentation.isVisible ? nil : .easeOut(duration: 0.11), value: presentation.isVisible)
            .animation(reduceMotion ? nil : .spring(response: 0.14, dampingFraction: 0.88), value: presentation.selectedID)
        }
        .allowsHitTesting(false)
    }

    private var selectedInfo: SpaceInfo? {
        presentation.spaces.first { $0.id == presentation.selectedID }
    }

    private var caption: String {
        selectedInfo?.label ?? "Spaces"
    }

    private func cell(_ id: UInt64) -> some View {
        let info = presentation.spaces.first { $0.id == id }
        let selected = id != 0 && id == presentation.selectedID
        let customName = info.flatMap { AppSettings.shared.customName(forSpaceID: $0.id) }

        let fillColor: Color = selected
            ? Color.white.opacity(0.84)
            : (info == nil ? Color.white.opacity(0.03) : Color.white.opacity(0.11))
        let borderColor: Color = selected
            ? Color.white.opacity(0.9)
            : (info == nil ? Color.white.opacity(0.05) : Color.white.opacity(0.10))
        let borderWidth: CGFloat = selected ? 1 : 0.75

        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(fillColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: borderWidth)
                )

            if let info {
                if let customName {
                    Text(String(customName.prefix(7)))
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.82))
                        .padding(.horizontal, 4)
                } else if info.type == .fullscreen {
                    Text(info.appName.map(SpaceInfo.abbreviateAppName) ?? "⤢\(info.number)")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.82))
                        .padding(.horizontal, 4)
                } else {
                    Text("\(info.number)")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.82))
                }
            }
        }
        .frame(width: 52, height: 34)
    }
}

private struct HUDMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
