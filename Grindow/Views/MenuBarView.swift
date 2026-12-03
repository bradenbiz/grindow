import SwiftUI

/// The popover view shown when the user clicks the Grindow menu bar icon.
struct MenuBarView: View {
    @ObservedObject var spaceGrid: SpaceGrid
    @ObservedObject var spaceManager: SpaceManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var gestureInterceptor: GestureInterceptor

    @ObservedObject private var permissions = AccessibilityHelper.shared
    @ObservedObject private var gestureSetup = NativeTrackpadGestures.Coordinator.shared

    var onSelectSpace: (UInt64) -> Void
    var onOpenSettings: () -> Void
    var onOpenGridConfig: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            headerSection

            if spaceManager.displays.count > 1 {
                Picker("Display", selection: Binding(
                    get: { spaceManager.selectedDisplayID },
                    set: { spaceManager.selectDisplay($0) }
                )) {
                    ForEach(spaceManager.displays) { display in
                        Text(display.name).tag(display.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            miniGrid

            if !permissions.isGranted {
                accessibilityBanner
            } else if gestureSetup.status.threeFingerDrag || gestureSetup.status.claimsHorizontalPageSwipe {
                trackpadConflictBanner(urgent: true)
            } else if gestureSetup.status.hasTrackpadSwipeConflict || gestureSetup.lastError != nil {
                trackpadConflictBanner(urgent: gestureSetup.lastError != nil)
            }

            if spaceManager.isSwitching {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Switching…").font(.caption).foregroundStyle(.secondary)
                }
            }

            if let error = spaceManager.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            controlsSection
            footerSection
        }
        .padding(14)
        .frame(width: 296)
        .onAppear {
            gestureSetup.refresh()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.grid.3x3.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text("Grindow")
                .font(.system(size: 14, weight: .semibold))

            if settings.hotkeysEnabled && settings.isEnabled && permissions.isGranted {
                Text(settings.hotkeyModifiers.shortLabel)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            }

            Spacer()

            statusPill
        }
    }

    private var statusPill: some View {
        let color: Color
        let label: String
        if !permissions.isGranted {
            color = .orange
            label = "Setup"
        } else if !settings.isEnabled {
            color = .secondary
            label = "Paused"
        } else if gestureInterceptor.isActive {
            color = .green
            label = "Active"
        } else {
            color = .red
            label = "Inactive"
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }

    // MARK: - Mini Grid

    private var miniGrid: some View {
        let cols = max(1, spaceGrid.columns)
        let spacing: CGFloat = cols > 6 ? 3 : 5
        let cellWidth = max(20, min(68, (248 - CGFloat(cols - 1) * spacing) / CGFloat(cols)))

        return VStack(spacing: spacing) {
            ForEach(0..<spaceGrid.rows, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(0..<spaceGrid.columns, id: \.self) { col in
                        miniGridCell(row: row, col: col, width: cellWidth)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func miniGridCell(row: Int, col: Int, width: CGFloat) -> some View {
        let position = GridPosition(row: row, column: col)
        let spaceID = spaceGrid.spaceID(at: position)
        let hasSpace = spaceID != nil
        let isCurrent = hasSpace && spaceID == spaceManager.activeSpaceID
        let spaceInfo = spaceID.flatMap { id in
            spaceManager.spaces.first(where: { $0.id == id })
        }

        return Button(action: {
            if let targetID = spaceID {
                onSelectSpace(targetID)
            }
        }) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(cellFill(isCurrent: isCurrent, hasSpace: hasSpace))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isCurrent ? Color.accentColor : Color.primary.opacity(hasSpace ? 0.1 : 0.06),
                                style: hasSpace ? StrokeStyle(lineWidth: isCurrent ? 1.5 : 0.75) : StrokeStyle(lineWidth: 0.75, dash: [3, 2])
                            )
                    )

                if let info = spaceInfo {
                    let custom = settings.customName(forSpaceID: info.id)
                    VStack(spacing: 1) {
                        if info.type == .fullscreen && custom == nil {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 7, weight: .bold))
                                .opacity(isCurrent ? 0.85 : 0.55)
                        }
                        Text(info.compactLabel(customName: custom))
                            .font(.system(size: info.type == .fullscreen || custom != nil ? 10 : 12, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(isCurrent ? Color.white : Color.primary)
                    .padding(.horizontal, 4)
                }
            }
        }
        .disabled(!hasSpace || !permissions.isGranted)
        .buttonStyle(.plain)
        .frame(width: width, height: 34)
        .help(spaceInfo?.label ?? "Empty slot")
    }

    private func cellFill(isCurrent: Bool, hasSpace: Bool) -> Color {
        if isCurrent { return Color.accentColor }
        if hasSpace { return Color(nsColor: .controlColor) }
        return Color.clear
    }

    // MARK: - Banners

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            Text("Accessibility access needed")
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Enable…") { permissions.requestAccessibility() }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func trackpadConflictBanner(urgent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: urgent ? "exclamationmark.triangle.fill" : "hand.draw.fill")
                    .font(.caption)
                    .foregroundStyle(urgent ? .orange : .secondary)
                Text(conflictBannerText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if gestureSetup.status.hasTrackpadSwipeConflict {
                Button(gestureSetup.isUpdating ? "Updating…" : "Move macOS Gestures to 4 Fingers") {
                    gestureSetup.moveNativeGesturesToFourFingers { _ in
                        spaceManager.clearStaleErrorIfResolved()
                    }
                }
                .disabled(gestureSetup.isUpdating)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var conflictBannerText: String {
        if let error = gestureSetup.lastError {
            return error
        }
        if gestureSetup.status.threeFingerDrag {
            return "Three-Finger Drag is on in Accessibility › Pointer Control and conflicts with swipes."
        }
        if gestureSetup.status.claimsHorizontalPageSwipe {
            return "macOS uses 3-finger left/right for \"Swipe between pages\". Move macOS gestures to 4 fingers."
        }
        return "macOS also claims 3-finger swipes (suppressed live). Moving macOS to 4 fingers is cleanest."
    }

    // MARK: - Controls

    private var controlsSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Enable Grindow")
                    .font(.system(size: 12))
                Spacer()
                Toggle("", isOn: $settings.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            HStack {
                Text("Edge Behavior")
                    .font(.system(size: 12))
                Spacer()
                Picker("", selection: $settings.edgeBehavior) {
                    ForEach(EdgeBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.displayName).tag(behavior)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 132)
            }
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 8) {
            Divider()

            HStack(spacing: 12) {
                Button("Grid Layout…") { onOpenGridConfig() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))

                Button("Settings…") { onOpenSettings() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))

                Spacer()

                Button("Quit") { onQuit() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
    }
}
