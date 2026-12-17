import SwiftUI

/// Settings panel for configuring Grindow behavior.
struct SettingsView: View {
    @ObservedObject var settings: AppSettings

    @ObservedObject private var permissions = AccessibilityHelper.shared
    @ObservedObject private var hotkeys = HotkeyManager.shared
    @ObservedObject private var interceptor = GestureInterceptor.shared
    @ObservedObject private var gestureSetup = NativeTrackpadGestures.Coordinator.shared

    var body: some View {
        Form {
            Section("Trackpad Gestures") {
                Toggle("Invert all swipe directions", isOn: $settings.invertSwipes)
                Text("Natural direction: fingers up move down the grid, fingers left move right.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Edge behavior", selection: $settings.edgeBehavior) {
                    ForEach(EdgeBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.displayName).tag(behavior)
                    }
                }
                Text(settings.edgeBehavior.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settings.edgeBehavior == .bounce {
                    Toggle("Show edge bounce overlay", isOn: $settings.showBounceAnimation)
                }

                trackpadStatusRow
            }

            Section("Swipe Motion") {
                Picker("Transition", selection: $settings.transitionSpeed) {
                    ForEach(TransitionSpeed.allCases, id: \.self) { speed in
                        Text(speed.rawValue.capitalized).tag(speed)
                    }
                }

                if settings.transitionSpeed == .instant {
                    Text("Choose Quick or Smooth to adjust swipe speed and edge bounce distance.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    motionSlider("Swipe speed", value: $settings.swipeSpeed, range: AppSettings.swipeSpeedRange,
                                 step: 0.1, readout: settings.swipeSpeed.formatted(.number.precision(.fractionLength(1))) + "×")
                    motionSlider("Edge bounce distance", value: $settings.edgeBounceDistance, range: AppSettings.edgeDistanceRange,
                                 step: 0.005, readout: settings.edgeBounceDistance == 0 ? "Off" :
                                    settings.edgeBounceDistance.formatted(.percent.precision(.fractionLength(0...1))))
                    Text("Speed controls how quickly a swipe finishes after lift. Edge distance limits how far the screen moves at the edge of the grid.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Reset Swipe Adjustments") { settings.resetSwipeAdjustments() }
                        .controlSize(.small)
                        .disabled(settings.swipeSpeed == 1 && settings.edgeBounceDistance == SwipeResponse.defaultEdgeDistance)
                }
            }

            Section("Keyboard Shortcuts") {
                Toggle("Navigate grid with arrow keys", isOn: $settings.hotkeysEnabled)

                if settings.hotkeysEnabled {
                    Picker("Shortcut modifier", selection: $settings.hotkeyModifiers) {
                        ForEach(HotkeyModifierPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }

                    if let error = hotkeys.registrationError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if hotkeys.isRegistered {
                        Text("Active: \(settings.hotkeyModifiers.displayName) moves in all four directions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Space Switching") {
                Toggle("Show grid HUD", isOn: $settings.showSwipeGrid)

                if settings.showSwipeGrid {
                    Toggle("Show HUD on every Space change", isOn: $settings.showGridOnAllSpaceChanges)
                    Text("Also shows your grid position after clicks, shortcuts, or macOS Space switches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Stay on empty Desktops", isOn: $settings.stayOnEmptyDesktops)
                Text("Stops macOS from pulling you back to another Space when switching to an empty Desktop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Permissions & General") {
                HStack {
                    Label(
                        permissions.isGranted ? "Accessibility enabled" : "Accessibility required",
                        systemImage: permissions.isGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(permissions.isGranted ? .green : .orange)
                    Spacer()
                    Button("Open Accessibility…") { permissions.requestAccessibility() }
                        .controlSize(.small)
                }

                HStack {
                    Label(
                        permissions.isScreenRecordingGranted ? "Screen Recording enabled" : "Screen Recording (vertical slides)",
                        systemImage: permissions.isScreenRecordingGranted ? "checkmark.circle.fill" : "rectangle.on.rectangle"
                    )
                    .foregroundStyle(permissions.isScreenRecordingGranted ? .green : .secondary)
                    Spacer()
                    Button(permissions.isScreenRecordingGranted ? "Open Settings…" : "Enable…") {
                        SpaceTransitionAnimator.shared.requestScreenRecording()
                    }
                    .controlSize(.small)
                }

                Text("With Screen Recording, Grindow keeps previews of visited Spaces in memory until you lock your Mac. Unseen Spaces show their names.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Enable Grindow", isOn: $settings.isEnabled)
                Toggle("Launch at Login", isOn: $settings.launchAtLogin)
                if let note = settings.launchAtLoginStatusNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Spacer()
                    Button("Reset to Defaults") {
                        settings.resetToDefaults()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 540)
        .onAppear {
            gestureSetup.refresh()
            settings.refreshLaunchAtLoginStatus()
        }
    }

    private func motionSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                              step: Double, readout: String) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range, step: step) { Text(title) }
                    .labelsHidden()
                    .accessibilityValue(Text(readout))
                    .frame(maxWidth: 200)
                Text(readout)
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: - Trackpad Conflict Row

    private var trackpadStatusRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: gestureSetup.status.hasAnyConflict ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(gestureSetup.status.hasAnyConflict ? (gestureSetup.status.threeFingerDrag || gestureSetup.status.claimsHorizontalPageSwipe ? .orange : .yellow) : .green)
                Text(trackpadSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = gestureSetup.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                if gestureSetup.status.hasTrackpadSwipeConflict {
                    Button(gestureSetup.isUpdating ? "Updating…" : "Move macOS Gestures to 4 Fingers") {
                        gestureSetup.moveNativeGesturesToFourFingers()
                    }
                    .disabled(gestureSetup.isUpdating)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if gestureSetup.hasBackup {
                    Button("Restore Original") {
                        gestureSetup.restoreOriginalNativeGestures()
                    }
                    .disabled(gestureSetup.isUpdating)
                    .controlSize(.small)
                }

                Button("Trackpad Settings…") {
                    openTrackpadSettings()
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var trackpadSummary: String {
        if gestureSetup.status.threeFingerDrag {
            return "Three-Finger Drag is on in Accessibility › Pointer Control and conflicts with Grindow."
        }
        if !gestureSetup.status.hasTrackpadSwipeConflict {
            return "macOS three-finger swipes are clear — no gesture conflicts."
        }
        if interceptor.isDockSuppressionActive && !gestureSetup.status.claimsHorizontalPageSwipe {
            return "macOS claims 3-finger swipes (Grindow suppresses them live). Moving macOS to 4 fingers is cleanest."
        }
        return "macOS claims 3-finger swipes. Move macOS gestures to 4 fingers so both work cleanly."
    }

    private func openTrackpadSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.trackpad"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                break
            }
        }
    }
}
