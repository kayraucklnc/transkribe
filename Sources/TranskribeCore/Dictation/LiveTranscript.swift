import Foundation

/// What dictation has heard so far: words that are settled, and newer ones that may still change.
public struct LiveTranscript: Equatable, Sendable {
    /// Only ever grows.
    public var settled: String
    public var pending: String

    public init(settled: String = "", pending: String = "") {
        self.settled = settled
        self.pending = pending
    }
}

/// Decides what to type into the app being dictated to. Only settled words are ever typed, so
/// nothing has to be deleted or retyped there. Words that settle while the user is somewhere
/// else wait until they're back, or end up on the clipboard.
public struct LiveInsertion: Equatable, Sendable {
    public private(set) var hasTyped = false
    public private(set) var waiting = ""
    private var heard = 0

    public init() {}

    /// Picks up what has settled since last time. Safe to call twice with the same transcript.
    public mutating func hear(_ transcript: LiveTranscript) {
        let fresh = transcript.settled.dropFirst(heard).trimmingCharacters(in: .whitespaces)
        guard !fresh.isEmpty else { return }
        heard = transcript.settled.count
        waiting += (waiting.isEmpty ? "" : " ") + fresh
    }

    /// The text to type right now, with a space before it when it continues earlier text.
    public mutating func take(canType: Bool) -> String? {
        guard canType, !waiting.isEmpty else { return nil }
        defer {
            waiting = ""
            hasTyped = true
        }
        return hasTyped ? " " + waiting : waiting
    }
}

/// Key events that type any text without touching the clipboard.
public enum TypedText {
    /// macOS drops what doesn't fit in one event.
    static let unitsPerEvent = 20

    public static func chunks(_ text: String) -> [[UInt16]] {
        var chunks: [[UInt16]] = []
        for character in text {
            let units = Array(String(character).utf16)
            if let last = chunks.last, last.count + units.count <= unitsPerEvent {
                chunks[chunks.count - 1] += units
            } else {
                chunks.append(units)
            }
        }
        return chunks
    }
}
