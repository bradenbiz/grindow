import SwiftUI

/// A transparent overlay window that shows a crisp directional edge bounce
/// when the user swipes past the edge of the grid with bounce behavior enabled.
struct BounceOverlayView: View {
    let direction: SwipeDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opacity: Double = 0.75
    @State private var travel: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                gradientOverlay(size: geometry.size)
                    .opacity(opacity)

                arrowPill
                    .opacity(opacity)
                    .position(
                        x: arrowHorizontalPosition(size: geometry.size) + horizontalTravel,
                        y: arrowVerticalPosition(size: geometry.size) + verticalTravel
                    )
            }
        }
        .allowsHitTesting(false)
        .task {
            if reduceMotion {
                try? await Task.sleep(nanoseconds: 100_000_000)
                withAnimation(.easeOut(duration: 0.32)) {
                    opacity = 0
                }
            } else {
                withAnimation(.spring(response: 0.16, dampingFraction: 0.7)) {
                    travel = 16
                }
                try? await Task.sleep(nanoseconds: 160_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeIn(duration: 0.28)) {
                    travel = 0
                    opacity = 0
                }
            }
        }
    }

    private func gradientOverlay(size: CGSize) -> some View {
        Group {
            switch direction {
            case .up:
                LinearGradient(colors: [.white.opacity(0.28), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 72)
                    .frame(maxWidth: .infinity)
                    .position(x: size.width / 2, y: 36)

            case .down:
                LinearGradient(colors: [.clear, .white.opacity(0.28)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 72)
                    .frame(maxWidth: .infinity)
                    .position(x: size.width / 2, y: size.height - 36)

            case .left:
                LinearGradient(colors: [.white.opacity(0.28), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 72)
                    .frame(maxHeight: .infinity)
                    .position(x: 36, y: size.height / 2)

            case .right:
                LinearGradient(colors: [.clear, .white.opacity(0.28)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 72)
                    .frame(maxHeight: .infinity)
                    .position(x: size.width - 36, y: size.height / 2)
            }
        }
    }

    private var arrowPill: some View {
        Image(systemName: arrowSystemName)
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(.white.opacity(0.92))
            .frame(width: 40, height: 40)
            .background(
                Circle()
                    .fill(Color.black.opacity(0.45))
                    .overlay(Circle().strokeBorder(.white.opacity(0.22), lineWidth: 1))
            )
    }

    private var arrowSystemName: String {
        switch direction {
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        case .left: return "chevron.left"
        case .right: return "chevron.right"
        }
    }

    private var horizontalTravel: CGFloat {
        switch direction {
        case .left: return -travel
        case .right: return travel
        case .up, .down: return 0
        }
    }

    private var verticalTravel: CGFloat {
        switch direction {
        case .up: return -travel
        case .down: return travel
        case .left, .right: return 0
        }
    }

    private func arrowHorizontalPosition(size: CGSize) -> CGFloat {
        switch direction {
        case .left: return 44
        case .right: return size.width - 44
        case .up, .down: return size.width / 2
        }
    }

    private func arrowVerticalPosition(size: CGSize) -> CGFloat {
        switch direction {
        case .up: return 48
        case .down: return size.height - 48
        case .left, .right: return size.height / 2
        }
    }
}

// MARK: - Bounce Overlay Window Controller

/// Manages a passive borderless overlay window for showing the bounce effect.
@MainActor
final class BounceOverlayController {
    static let shared = BounceOverlayController()

    private var overlayWindow: NSWindow?
    private var dismissTask: Task<Void, Never>?

    func showBounce(direction: SwipeDirection, on targetScreen: NSScreen? = nil) {
        guard let screen = targetScreen ?? NSScreen.main else { return }

        // Cancel any previous dismissal so rapid repeated bounces never close a newer overlay early.
        dismissTask?.cancel()
        dismissTask = nil
        overlayWindow?.orderOut(nil)
        overlayWindow?.close()

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        // NSWindow created in code defaults to releasing itself on close, which
        // over-releases it here because overlayWindow still holds it.
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        window.contentView = NSHostingView(rootView: BounceOverlayView(direction: direction))
        window.orderFrontRegardless()
        overlayWindow = window

        dismissTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 480_000_000)
                guard !Task.isCancelled, let self else { return }
                self.overlayWindow?.orderOut(nil)
                self.overlayWindow?.close()
                self.overlayWindow = nil
                self.dismissTask = nil
            } catch {
                // Replaced by a newer bounce.
            }
        }
    }
}
