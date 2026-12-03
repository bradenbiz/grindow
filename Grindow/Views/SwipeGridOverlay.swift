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

    func show(grid: SpaceGrid, manager: SpaceManager) {
        guard let screen = manager.screen(forDisplayUUID: manager.selectedDisplayID) else { return }
        dismissal?.cancel()
        displayID = manager.selectedDisplayID
        update(grid: grid, manager: manager)

        let panel = panel ?? makePanel()
        let naturalSize = SwipeGridOverlayView.naturalSize(rows: grid.rows, columns: grid.columns)
        let scale = min(
            1,
            min(520, screen.visibleFrame.width * 0.62) / naturalSize.width,
            min(400, screen.visibleFrame.height * 0.62) / naturalSize.height
        )
        let size = CGSize(width: naturalSize.width * scale, height: naturalSize.height * scale)
        panel.setFrame(NSRect(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        ), display: true)
        panel.orderFrontRegardless()
        presentation.isVisible = true

        dismissal = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 850_000_000)
                self?.presentation.isVisible = false
                try await Task.sleep(nanoseconds: 180_000_000)
                self?.hide()
            } catch { /* Another swipe restarted the timer. */ }
        }
    }

    /// Refresh only an existing HUD so background refreshes don't summon it unexpectedly.
    func update(grid: SpaceGrid, manager: SpaceManager) {
        guard displayID != nil else { return }
        guard displayID == manager.selectedDisplayID else { hide(); return }
        presentation.cells = grid.grid
        presentation.spaces = manager.spaces
        presentation.selectedID = manager.navigationSpaceID
        presentation.isSwitching = manager.isSwitching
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
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: SwipeGridOverlayView(presentation: presentation))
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
            width: CGFloat(safeCols) * 92 + 40,
            height: CGFloat(safeRows) * 64 + 74
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let columns = presentation.cells.first?.count ?? 1
            let natural = Self.naturalSize(rows: presentation.cells.count, columns: columns)
            let scale = min(geometry.size.width / natural.width, geometry.size.height / natural.height)

            VStack(spacing: 14) {
                VStack(spacing: 8) {
                    ForEach(presentation.cells.indices, id: \.self) { row in
                        HStack(spacing: 8) {
                            ForEach(presentation.cells[row].indices, id: \.self) { column in
                                cell(presentation.cells[row][column])
                            }
                        }
                    }
                }

                HStack(spacing: 6) {
                    if let selectedInfo, selectedInfo.type == .fullscreen {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Text(caption)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(20)
            .frame(width: natural.width, height: natural.height)
            .background {
                if reduceTransparency {
                    Color(white: 0.14)
                } else {
                    HUDMaterial()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
            )
            .scaleEffect(scale, anchor: .topLeading)
            .opacity(presentation.isVisible ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: presentation.isVisible)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: presentation.selectedID)
        }
        .allowsHitTesting(false)
    }

    private var selectedInfo: SpaceInfo? {
        presentation.spaces.first { $0.id == presentation.selectedID }
    }

    private var caption: String {
        let label = selectedInfo?.label ?? "Spaces"
        return presentation.isSwitching ? "Switching to \(label)" : label
    }

    private func cell(_ id: UInt64) -> some View {
        let info = presentation.spaces.first { $0.id == id }
        let selected = id != 0 && id == presentation.selectedID
        let customName = info.flatMap { AppSettings.shared.customName(forSpaceID: $0.id) }

        return ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected
                      ? Color.white.opacity(0.94)
                      : (info == nil ? Color.white.opacity(0.035) : Color.white.opacity(0.13)))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            selected ? Color.white : (info == nil ? Color.white.opacity(0.06) : Color.white.opacity(0.12)),
                            lineWidth: selected ? 1.5 : 1
                        )
                )
                .shadow(color: selected ? Color.white.opacity(0.28) : .clear, radius: 6, y: 1)

            if let info {
                if let customName {
                    Text(String(customName.prefix(8)))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Color.black.opacity(0.88) : Color.white.opacity(0.88))
                        .padding(.horizontal, 6)
                } else if info.type == .fullscreen {
                    VStack(spacing: 3) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9, weight: .bold))
                            .opacity(0.65)
                        Text(info.appName.map(SpaceInfo.abbreviateAppName) ?? "FS \(info.number)")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Color.black.opacity(0.86) : Color.white.opacity(0.86))
                    .padding(.horizontal, 5)
                } else {
                    Text("\(info.number)")
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .foregroundStyle(selected ? Color.black.opacity(0.86) : Color.white.opacity(0.88))
                }
            }
        }
        .frame(width: 84, height: 56)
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
