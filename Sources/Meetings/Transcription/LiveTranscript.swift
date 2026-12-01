import Foundation

/// A word heard on one channel, timed in seconds of recording (pauses excluded).
struct LiveWord: Equatable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// A paragraph of the live transcript: what one speaker said before the other channel spoke.
public struct LiveTurn: Equatable, Sendable {
    public var speaker: String
    /// Seconds into the recording (pauses excluded).
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
}

/// Builds words from a streaming recognizer's sub-word tokens. Tokens arrive in batches, and a batch can end
/// in the middle of a word, so the last word stays open until a token that starts a new word arrives.
struct LiveWordAssembler {
    /// A word piece arriving later than this after the open word ended doesn't belong to it.
    static let maxJoinGap: TimeInterval = 1
    private(set) var finished: [LiveWord] = []
    private var open: LiveWord?

    /// Every word so far; the last may still grow.
    var words: [LiveWord] { open.map { finished + [$0] } ?? finished }

    /// The recognizer started over: the next token begins a new word.
    mutating func endWord() {
        if let open, !open.text.isEmpty { finished.append(open) }
        open = nil
    }

    /// `token` is a SentencePiece piece: a leading `▁` (or space) starts a new word.
    mutating func add(token: String, start: TimeInterval, end: TimeInterval) {
        guard !token.isEmpty, !(token.hasPrefix("<") && token.hasSuffix(">")) else { return }
        var startsWord = token.hasPrefix("▁") || token.hasPrefix(" ")
        let piece = startsWord ? String(token.drop(while: { $0 == "▁" || $0 == " " })) : token
        if !startsWord, let open, start - open.end > Self.maxJoinGap {
            // Long after the open word ended: the recognizer lost this word's start (it can emit the comma after a
            // word it missed seconds later). Joined, the old word would stretch across everything in between.
            guard piece.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            startsWord = true
        }
        if startsWord || open == nil {
            if let open, !open.text.isEmpty { finished.append(open) }
            open = LiveWord(text: piece, start: start, end: end)
        } else {
            open?.text += piece
            open?.end = end
        }
    }
}

enum LiveTranscriptBuilder {
    /// Silence on one channel longer than this ends an utterance.
    static let utteranceGap: TimeInterval = 0.8
    /// A speaker's paragraph also breaks after this much silence, so a monologue doesn't become one block.
    static let paragraphGap: TimeInterval = 6

    /// Each channel's words grouped into utterances (broken by silence), all channels in time order.
    static func utterances(_ channels: [(speaker: String, words: [LiveWord])]) -> [LiveTurn] {
        var utterances: [(order: Int, turn: LiveTurn)] = []
        for (index, channel) in channels.enumerated() {
            var current: LiveTurn?
            for word in channel.words where !word.text.isEmpty {
                if var c = current, word.start - c.end <= utteranceGap {
                    c.text += " " + word.text
                    c.end = max(c.end, word.end)
                    current = c
                } else {
                    if let c = current { utterances.append((index, c)) }
                    current = LiveTurn(speaker: channel.speaker, start: word.start, end: word.end, text: word.text)
                }
            }
            if let c = current { utterances.append((index, c)) }
        }
        return utterances
            .sorted { $0.turn.start != $1.turn.start ? $0.turn.start < $1.turn.start : $0.order < $1.order }
            .map(\.turn)
    }

    /// Interleave the channels into speaker turns. Grouping into utterances first means crosstalk or echo gives
    /// whole phrases in time order rather than words alternating between speakers. Only utterances starting at
    /// or after `since` are included.
    static func turns(_ channels: [(speaker: String, words: [LiveWord])], since: TimeInterval = 0) -> [LiveTurn] {
        var turns: [LiveTurn] = []
        for u in utterances(channels) where u.start >= since {
            if var last = turns.last, last.speaker == u.speaker, u.start - last.end <= paragraphGap {
                last.text += " " + u.text
                last.end = max(last.end, u.end)
                turns[turns.count - 1] = last
            } else {
                turns.append(u)
            }
        }
        return turns
    }

    /// How far back the recognizers may still add words: their look-ahead plus a margin.
    static let settleDelay: TimeInterval = 4

    /// A time before which the transcript won't change, given how much audio each channel's recognizer has
    /// heard: asking again with this as `since` returns only new text (the utterance in progress comes again,
    /// longer). Never inside an utterance, so none is cut in two.
    static func settledUntil(_ channels: [(speaker: String, words: [LiveWord])], heard: [TimeInterval]) -> TimeInterval {
        var settled = max(0, (heard.min() ?? 0) - settleDelay)
        // Newest first, so pulling back to one utterance's start can pull back again for an earlier overlapping one.
        for u in utterances(channels).reversed() where u.start < settled && u.end + utteranceGap > settled {
            settled = u.start
        }
        return settled
    }

    /// `[mm:ss] Speaker: text` lines.
    static func format(_ turns: [LiveTurn]) -> String {
        turns.map { "[\(timestamp($0.start))] \($0.speaker): \($0.text)" }.joined(separator: "\n\n")
    }

    static func timestamp(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// The attendees other than the user: those matching the user's names are left out; with no names set,
/// the calendar lists the user first.
func remoteAttendeeNames(_ attendees: [String], primaryUserNames: [String]) -> [String] {
    var remote = attendees.filter { !matchesAlias($0, aliases: primaryUserNames) }
    if !attendees.isEmpty && remote.count == attendees.count && remote.count > 1 && primaryUserNames.isEmpty {
        remote.removeFirst()
    }
    return remote
}

/// Audio joining a recording's timeline: samples, or a stretch of silence (a gap in what a source delivered),
/// kept as a count so a long gap costs nothing.
enum TimelineAudio: Sendable {
    case samples([Float])
    case silence(Int)

    var count: Int {
        switch self {
        case .samples(let s): return s.count
        case .silence(let n): return n
        }
    }
}

/// Audio waiting for a recognizer, in arrival order, at most about `capacity` samples: beyond that whole chunks
/// are dropped from the front (never copying what's kept) and `skipped` is set.
struct AudioBacklog {
    let capacity: Int
    private var chunks: [TimelineAudio] = []
    private var head = 0
    /// Timeline index of the first waiting sample.
    private(set) var start = 0
    private(set) var count = 0
    /// Audio was dropped since the last `take`.
    private(set) var skipped = false
    var end: Int { start + count }

    init(capacity: Int) { self.capacity = capacity }

    /// Returns how many samples were dropped to stay within capacity.
    @discardableResult
    mutating func append(_ audio: TimelineAudio) -> Int {
        guard audio.count > 0 else { return 0 }
        chunks.append(audio)
        count += audio.count
        var dropped = 0
        while count > capacity, head < chunks.count {
            let first = chunks[head]
            let over = count - capacity
            if case .silence(let n) = first, n > over {
                // Shorten a long silence instead of dropping it whole.
                chunks[head] = .silence(n - over)
                drop(over, &dropped)
                break
            }
            // Drop whole chunks (what's left may fall a chunk under capacity), but never the newest.
            guard chunks.count - head > 1 else { break }
            head += 1
            drop(first.count, &dropped)
        }
        compact()
        return dropped
    }

    private mutating func drop(_ n: Int, _ dropped: inout Int) {
        start += n
        count -= n
        dropped += n
        skipped = true
    }

    /// Up to `max` samples from the front, silence filled in.
    mutating func take(max: Int) -> (start: Int, samples: [Float], skipped: Bool) {
        let from = start
        var out: [Float] = []
        out.reserveCapacity(min(max, count))
        while out.count < max, head < chunks.count {
            let room = max - out.count
            switch chunks[head] {
            case .samples(let s) where s.count <= room:
                out.append(contentsOf: s)
                head += 1
            case .samples(let s):
                out.append(contentsOf: s[..<room])
                chunks[head] = .samples(Array(s[room...]))
            case .silence(let n) where n <= room:
                out.append(contentsOf: repeatElement(0, count: n))
                head += 1
            case .silence(let n):
                out.append(contentsOf: repeatElement(0, count: room))
                chunks[head] = .silence(n - room)
            }
        }
        start += out.count
        count -= out.count
        let wasSkipped = skipped
        skipped = false
        compact()
        return (from, out, wasSkipped)
    }

    mutating func removeAll() {
        start += count
        count = 0
        chunks = []
        head = 0
    }

    /// Forget consumed chunks now and then, so the array doesn't grow and isn't shifted on every call.
    private mutating func compact() {
        if head == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 256 && head * 2 > chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
    }
}
