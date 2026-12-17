# Grindow — Status (2026-12-03)

## Current implementation

Grindow navigates macOS Spaces in a per-display 2D grid using three-finger
trackpad swipes or global keyboard shortcuts, backed by Strafe-derived synthetic
Dock-swipe events through macOS's native transition path. Source provenance and
license notices are in `Grindow/Vendor/Strafe/README.md` and `LICENSE`; the
license ships in app Resources.

### Trackpad input & gesture handling
- **Separate event taps (`GestureInterceptor`):**
  1. A **listen-only** `CGEventTap` on `NSEvent.EventType.gesture` and pointer
     buttons reads indirect, non-resting finger contacts via `NSEvent.allTouches()`
     (public API only; no MultitouchSupport) with zero cursor latency.
     `normalizedPosition` is guarded by an Objective-C exception catcher
     (`ObjCExceptionCatcher.m`) for Universal Control safety.
  2. An **active** `CGEventTap` on `kCGSEventDockControl` (event 30) only
     suppresses macOS's built-in 3-finger horizontal and vertical Dock swipes
     while 3 fingers are active, letting 4-finger Mission Control / App Exposé /
     Space swipes, Magic Mouse gestures, Mission Control navigation, and
     Grindow's own tagged synthetic bursts pass through untouched.
  3. A normally disabled scroll tap filters vertical trackpad movement during
     a Grindow vertical swipe, including staggered finger lifts and trailing
     momentum. A new two-finger scroll can start immediately. Mouse wheel
     ticks, synthetic input and Control-scroll zoom pass through.
- **Hardened touch filtering (`TouchFilter` + `SwipeInputPipeline`):**
  - Ignores transient mid-swipe empty/partial `allTouches()` reports (holding
    short reports for 150 ms unless `.ended`/`.cancelled` is reported) so swipes
    aren't dropped mid-gesture and 4-finger latches aren't cleared prematurely.
  - Recovers cleanly from missed lifts via 500 ms stale timeout or fresh finger
    sets, suppresses touches while a mouse button is held (click-drag and
    Three-Finger Drag), and self-heals taps on a 2-second health timer and
    `NSWorkspace.didWakeNotification`.
- **One-click Trackpad Setup (`NativeTrackpadGestures`):** detects horizontal,
  vertical, Dock, and Three-Finger Drag conflicts and offers one-click
  "Move macOS Gestures to 4 Fingers" with snapshot backup and restore.
- All four swipe directions are inverted by default (fingers up navigate down,
  left navigate right); toggleable in Settings.

### Space discovery, switching, hotkeys, and desktop creation
- **Per-display Space roster (`DisplaySpaces`, `SpaceManager`):** each connected
  display keeps its own Space list, active Space, and saved grid layout
  (re-reflowed cleanly on column changes). Disconnected ghost displays are
  filtered out. Full-screen Spaces extract their live app name(s) from
  `TileLayoutManager.TileSpaces` (for example "Brave Browser", "T3 Code") with
  fallback to "Full Screen N"; custom names still override everything.
- **Auto-refresh:** listens to active Space changes, screen parameter changes,
  and debounced workspace app lifecycle notifications; popover and Grid Layout
  window always sync on open and clear resolved errors.
- **Fast native switching (`CStrafe.c`, `SpaceSwitchCoordinator`):**
  - Uses `1e-4` progress on macOS 26 (avoiding Apple Silicon float32 subnormal
    flush-to-zero on `FLT_TRUE_MIN`) and `0.1` on macOS 27 (avoiding blank
    landings), with Strafe's Natural-scrolling sign check on macOS 27.
  - Adjacent switches support Instant, Quick, and Smooth transitions; longer
    jumps post a synchronous burst with distance-scaled velocity and verify the
    final destination.
  - **Empty-desktop yank guard:** when landing on an empty Desktop after a
    Grindow switch, briefly activates Grindow (`.accessory` / `LSUIElement`) so
    macOS Dock doesn't yank focus back to another Space.
- **Global keyboard shortcuts (`HotkeyManager`):** Carbon `RegisterEventHotKey`
  arrow-key navigation (`⌃⌥`, `⌃⇧`, `⌥⇧`, or `⌃⌥⇧` + arrows; default `⌃⌥`).
- **Desktop creation (`MissionControlHelper`):** adds regular Desktop Spaces
  without disabling SIP by invoking Mission Control's language-independent
  `mc.spaces.add` Accessibility button (supporting both macOS 26 Dock and
  macOS 27 WindowManager AX hierarchies).
- **Launch at Login:** wired to `SMAppService.mainApp` (macOS 13+).

### HUD, bounce overlay, and UI
- **Grid HUD (`SwipeGridOverlay`):** passive nonactivating panel (`canJoinAllSpaces`,
  `fullScreenAuxiliary`) with smooth highlight transitions, full-screen app
  badges, Reduce Motion / Reduce Transparency support, and an option to show on
  every Space change (not only swipes).
- **Edge Bounce (`BounceOverlayView`):** directional edge bounce in all four
  directions (including horizontal), rendered on the active display, with
  cancellable dismissal tasks (fixing the rapid-bounce timer race) and Reduce
  Motion support.

## Verification (2026-12-03, MacBook arm64 macOS 26.2 / Xcode 26.6 / Swift 6.3.3)

- `swift test`: 42 tests executed (41 passed, 1 skipped — no user touch recordings yet), 0 failures, 0 warnings.
- `swiftc -typecheck Scripts/record-touches.swift`: passed.
- `sh Scripts/test-native.sh`: native C burst, tag, direction, and mask tests passed.
- `sh Scripts/build-local.sh`: signed arm64 Debug build (`build/Grindow.app`) succeeded with zero source warnings and `Grindow Local Development` identity (`codesign --verify --deep --strict`).
- Universal (`arm64 x86_64`) unsigned Xcode build succeeded (`lipo -info` confirmed fat binary).
- Live launch of signed `build/Grindow.app` on macOS 26.2 confirmed Accessibility trust, both `gesture detection tap started` and `Dock-control suppression tap started`, and debug swipe routing through the live pipeline.
- All SwiftUI views (`MenuBarView`, `GridConfigView`, `SettingsView`, `SwipeGridOverlayView`, `BounceOverlayView`) were rendered offscreen to PNG in Dark and Light modes against the MacBook's live Spaces and visually inspected.

Run checks:

```sh
swift test
swiftc -typecheck Scripts/record-touches.swift
sh Scripts/test-native.sh
sh Scripts/build-local.sh
```

## Remaining live hardware checks (requires unlocked desktop + physical trackpad)

- Physical 3-finger swipes in all four directions (with native 3-finger gestures
  both on via live suppression and moved to 4 fingers via the setup button).
- Physical 4-finger Mission Control / App Exposé swipes passing through cleanly.
- Live unlocked Space-switching timing across regular desktops and full-screen
  apps, multi-monitor cursor routing, and Mission Control "+ New Desktop" click.
- macOS 27 runtime validation (IOHID payload + WindowManager Mission Control).
