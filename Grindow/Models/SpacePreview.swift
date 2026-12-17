import AppKit
import QuartzCore

/// One last-seen frame per visited Space. Bound memory by pixels, not by the
/// number of Spaces or time since the user's last gesture. Never write to disk.
struct SpacePreviewCache {
    private struct Key: Hashable {
        let display: String
        let space: UInt64
    }

    private var frames: [Key: CGImage] = [:]
    private var order: [Key] = []
    private let byteLimit: Int
    private var spaceCount = 1
    private(set) var bytes = 0

    init(byteLimit: Int = 192 * 1024 * 1024) {
        self.byteLimit = byteLimit
    }

    /// Allow room for one BGRA image per Space across all monitors. Cap at 1.25x
    /// (30% fewer pixels than 1.5x for faster ScreenCaptureKit readback/upload
    /// while staying crisp during 120Hz slides).
    func captureScale(for size: CGSize, backingScale: CGFloat) -> CGFloat {
        let pixelBudget = Double(byteLimit) * 0.97 / (4 * Double(spaceCount))
        return min(1.25, backingScale, sqrt(pixelBudget / max(1, size.width * size.height)))
    }

    mutating func preview(on display: String, for space: UInt64) -> CGImage? {
        let key = Key(display: display, space: space)
        guard let image = frames[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return image
    }

    mutating func store(_ image: CGImage, on display: String, for space: UInt64) {
        guard space != 0 else { return }
        let key = Key(display: display, space: space)
        remove(key)
        let cost = image.bytesPerRow * image.height
        guard cost <= byteLimit else { return }
        while bytes + cost > byteLimit, let oldest = order.first { remove(oldest) }
        frames[key] = image
        order.append(key)
        bytes += cost
    }

    mutating func retainSpaces(in displays: [DisplaySpaces]) {
        spaceCount = max(1, displays.reduce(0) { $0 + $1.spaces.count })
        for key in order where !displays.contains(where: {
            $0.id == key.display && $0.spaces.contains { $0.id == key.space }
        }) {
            remove(key)
        }
    }

    mutating func clear() {
        frames.removeAll()
        order.removeAll()
        bytes = 0
    }

    private mutating func remove(_ key: Key) {
        guard let image = frames.removeValue(forKey: key) else { return }
        order.removeAll { $0 == key }
        bytes -= image.bytesPerRow * image.height
    }
}

/// A single moving strip keeps the two screen edges together through drag,
/// reversal, release and cancellation. Only its stationary parent clips.
struct SpaceSlide {
    let direction: SwipeDirection
    let size: CGSize

    func translation(_ progress: Double) -> CATransform3D {
        switch direction {
        case .down:  return CATransform3DMakeTranslation(0, size.height * progress, 0)
        case .up:    return CATransform3DMakeTranslation(0, -size.height * progress, 0)
        case .right: return CATransform3DMakeTranslation(-size.width * progress, 0, 0)
        case .left:  return CATransform3DMakeTranslation(size.width * progress, 0, 0)
        }
    }

    func makeStrip(source: CGImage, preview: CGImage?, targetLabel: String?, scale: CGFloat) -> CALayer {
        let strip = CALayer()
        strip.frame = CGRect(origin: .zero, size: size)

        func screen(_ image: CGImage) -> CALayer {
            let layer = CALayer()
            layer.frame = strip.bounds
            // Independent edge smoothing leaves a translucent line where the
            // two rectangles meet at fractional-pixel offsets.
            layer.edgeAntialiasingMask = []
            layer.contents = image
            layer.contentsScale = scale
            layer.contentsGravity = .resizeAspectFill
            return layer
        }

        if let targetLabel {
            // An unseen Space has no trustworthy pixels. Slide its identity in
            // at the same speed, keeping the real switch hidden until confirmed.
            let incoming = preview.map(screen) ?? placeholder(label: targetLabel, scale: scale)
            incoming.transform = translation(-1)
            strip.addSublayer(incoming)
        }
        strip.addSublayer(screen(source))
        return strip
    }

    private func placeholder(label: String, scale: CGFloat) -> CALayer {
        let panel = CAGradientLayer()
        panel.frame = CGRect(origin: .zero, size: size)
        panel.edgeAntialiasingMask = []
        panel.colors = [
            NSColor(srgbRed: 0.23, green: 0.29, blue: 0.39, alpha: 1).cgColor,
            NSColor(srgbRed: 0.12, green: 0.15, blue: 0.22, alpha: 1).cgColor
        ]
        let title = CATextLayer()
        title.frame = CGRect(x: size.width * 0.1, y: (size.height - 36) / 2, width: size.width * 0.8, height: 36)
        title.contentsScale = scale
        title.alignmentMode = .center
        title.truncationMode = .end
        title.string = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 26, weight: .medium),
            .foregroundColor: NSColor.white
        ])
        panel.addSublayer(title)
        return panel
    }
}
