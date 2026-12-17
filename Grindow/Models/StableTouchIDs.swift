import Foundation

/// Gives each finger a small integer ID that stays the same for as long as it
/// touches the pad. AppKit identifies touches with opaque `NSTouch.identity`
/// objects; `ThreeFingerSwipeRecognizer` wants stable `Int32`s.
struct StableTouchIDs<Key: Hashable> {
    private var ids: [Key: Int32] = [:]
    private var next: Int32 = 1

    /// IDs for this frame's fingers, in order.
    /// Pass `prune: false` on frames where macOS did not report a lift so transient
    /// empty or partial `allTouches()` frames do not wipe active finger IDs before
    /// `TouchFilter` can skip them.
    mutating func ids(for keys: [Key], prune: Bool = true) -> [Int32] {
        if prune {
            let present = Set(keys)
            ids = ids.filter { present.contains($0.key) }
        }
        return keys.map { key in
            if let id = ids[key] { return id }
            let id = next
            next = next == .max ? 1 : next + 1
            ids[key] = id
            return id
        }
    }

    /// Returns the existing ID for a finger already being tracked, without allocating a new one.
    func existingID(for key: Key) -> Int32? {
        ids[key]
    }

    mutating func reset() {
        ids.removeAll()
    }
}
