import AppKit
import QuartzCore
import XCTest
@testable import GrindowCore

final class SpacePreviewTests: XCTestCase {
    private func context() -> CGContext {
        CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    private func frame(_ color: CGColor) -> CGImage {
        let ctx = context()
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        return ctx.makeImage()!
    }

    func testCacheReplacesFramesAndEvictsByCostAndRecency() {
        let source = frame(NSColor.red.cgColor)
        let replacement = frame(NSColor.green.cgColor)
        let cost = source.bytesPerRow * source.height
        var cache = SpacePreviewCache(byteLimit: 8 * cost)
        for id in 1...8 { cache.store(source, on: "A", for: UInt64(id)) }
        cache.store(replacement, on: "A", for: 3)
        XCTAssertTrue(cache.preview(on: "A", for: 3) === replacement)
        XCTAssertTrue(cache.preview(on: "A", for: 1) === source)
        cache.store(source, on: "A", for: 9)
        XCTAssertNil(cache.preview(on: "A", for: 2))
        XCTAssertTrue(cache.preview(on: "A", for: 1) === source)
        XCTAssertEqual(cache.bytes, cost * 8)
        cache.clear()
        XCTAssertEqual(cache.bytes, 0)
        XCTAssertNil(cache.preview(on: "A", for: 1))
    }

    func testMovedAndClosedSpacesLosePreviews() {
        var cache = SpacePreviewCache()
        let image = frame(NSColor.red.cgColor)
        for id: UInt64 in [0, 1, 2] { cache.store(image, on: "A", for: id) }
        cache.store(image, on: "B", for: 1)
        XCTAssertNil(cache.preview(on: "A", for: 0))
        XCTAssertNil(cache.preview(on: "B", for: 2))
        let space = SpaceInfo(id: 1, index: 0, type: .desktop, displayUUID: "A", label: "Desktop 1")
        cache.retainSpaces(in: [DisplaySpaces(id: "A", name: "A", spaces: [space], currentSpaceID: 1)])
        XCTAssertNil(cache.preview(on: "A", for: 2))
        XCTAssertNil(cache.preview(on: "B", for: 1))
        XCTAssertTrue(cache.preview(on: "A", for: 1) === image)
    }

    func testLargeGridFitsWithinBudgetAcrossDisplays() throws {
        // Use real pixel buffers with the same proportions as a larger grid.
        let budget = 3 * 1024 * 1024
        var cache = SpacePreviewCache(byteLimit: budget)
        let displays = ["A", "B", "C"].map { id in
            DisplaySpaces(id: id, name: id, spaces: (1...8).map {
                SpaceInfo(id: UInt64($0), index: $0, type: .desktop, displayUUID: id, label: "Desktop")
            }, currentSpaceID: 1)
        }
        cache.retainSpaces(in: displays)
        for display in displays {
            let size = display.id == "A" ? CGSize(width: 320, height: 200) : CGSize(width: 384, height: 216)
            let scale = cache.captureScale(for: size, backingScale: 2)
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            for space in display.spaces {
                cache.store(try XCTUnwrap(ctx.makeImage()), on: display.id, for: space.id)
            }
        }
        XCTAssertLessThanOrEqual(cache.bytes, budget)
        for display in displays {
            for space in display.spaces {
                XCTAssertNotNil(cache.preview(on: display.id, for: space.id))
            }
        }
    }

    func testBothScreensMoveTogetherIncludingFirstVisitsAndReversals() throws {
        let image = frame(NSColor.red.cgColor)
        let next = frame(NSColor.green.cgColor)
        let size = CGSize(width: 160, height: 100)
        for direction in [SwipeDirection.up, .down, .left, .right] {
            let slide = SpaceSlide(direction: direction, size: size)
            for preview: CGImage? in [nil, next] {
                let strip = slide.makeStrip(source: image, preview: preview, targetLabel: "Next", scale: 1)
                let root = CALayer()
                root.frame = strip.frame
                root.masksToBounds = true
                root.addSublayer(strip)
                let incoming = try XCTUnwrap(strip.sublayers?.first)
                let outgoing = try XCTUnwrap(strip.sublayers?.last)
                for progress in [0.0, 0.013, 0.25, 0.527, 0.75, 0.5, 0.0, 1.0] {
                    strip.transform = slide.translation(progress)
                    let a = root.convert(outgoing.bounds, from: outgoing)
                    let b = root.convert(incoming.bounds, from: incoming)
                    XCTAssertTrue(a.intersection(b).isEmpty)
                    XCTAssertTrue(a.union(b).contains(root.bounds))
                    XCTAssertEqual(abs(a.minX) / size.width + abs(a.minY) / size.height, progress, accuracy: 0.001)
                    // Render actual layers offscreen. Every pixel must be covered,
                    // including the seam and the uncached panel at full travel.
                    let ctx = context()
                    root.render(in: ctx)
                    let pixels = try XCTUnwrap(ctx.data?.assumingMemoryBound(to: UInt8.self))
                    let uncovered = (0..<ctx.height).contains { y in
                        (0..<ctx.width).contains { x in pixels[y * ctx.bytesPerRow + x * 4 + 3] < 255 }
                    }
                    XCTAssertFalse(uncovered, "\(direction), progress \(progress)")
                }
            }
        }
    }
}
