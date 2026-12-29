import Foundation

/// A track that holds nothing but exact zeros during a Call: a permission that is gone, or a dead device. macOS
/// reports neither. Each track is told about once per recording. A quiet room is never exactly zero, but a muted
/// headset is, and so is a Call where nobody has spoken yet, hence the waits.
public struct SilenceAlarm: Sendable {
    static let waits: [Track: TimeInterval] = [.mic: 30, .system: 45]
    private var told: Set<Track> = []

    public init() {}

    /// The tracks to warn about now. `silence` is how long each has been all zeros (or missing).
    public mutating func check(_ silence: [Track: TimeInterval]) -> [Track] {
        let new = Self.waits.filter { (silence[$0.key] ?? 0) >= $0.value && !told.contains($0.key) }.map(\.key)
        told.formUnion(new)
        return new.sorted { $0.rawValue < $1.rawValue }
    }
}
