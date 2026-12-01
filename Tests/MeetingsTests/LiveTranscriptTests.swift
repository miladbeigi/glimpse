import XCTest
@testable import Meetings

final class LiveTranscriptTests: XCTestCase {
    private func words(_ spec: [(String, Double)]) -> [LiveWord] {
        spec.map { LiveWord(text: $0.0, start: $0.1, end: $0.1 + 0.3) }
    }

    func testAssemblesSubwordTokensAcrossBatches() {
        var a = LiveWordAssembler()
        a.add(token: "▁Hel", start: 1.0, end: 1.1)
        a.add(token: "lo", start: 1.1, end: 1.2)
        // A batch ended mid-word: the word stays open and the next batch finishes it.
        XCTAssertEqual(a.words.map(\.text), ["Hello"])
        a.add(token: ",", start: 1.2, end: 1.25)
        a.add(token: "▁wor", start: 1.4, end: 1.5)
        a.add(token: "<blank>", start: 1.5, end: 1.5)
        a.add(token: "ld", start: 1.5, end: 1.7)
        XCTAssertEqual(a.words.map(\.text), ["Hello,", "world"])
        XCTAssertEqual(a.words[0].start, 1.0)
        XCTAssertEqual(a.words[0].end, 1.25)
        XCTAssertEqual(a.words[1].end, 1.7)
    }

    func testLatePiecesDontStretchTheOpenWord() {
        var a = LiveWordAssembler()
        a.add(token: "▁review", start: 3.4, end: 3.6)
        // "Great," was missed except for its comma, seconds later; then a word piece without a boundary marker.
        a.add(token: ",", start: 10.6, end: 10.7)
        a.add(token: "en", start: 10.8, end: 10.9)
        a.add(token: "▁we", start: 11.0, end: 11.1)
        XCTAssertEqual(a.words.map(\.text), ["review", "en", "we"])
        XCTAssertEqual(a.words[0].end, 3.6)
        XCTAssertEqual(a.words[1].start, 10.8)
    }

    func testEndWordStartsANewWord() {
        var a = LiveWordAssembler()
        a.add(token: "▁rec", start: 0, end: 0.1)
        a.endWord()
        // After a restart the recognizer may begin without a boundary marker.
        a.add(token: "ording", start: 50, end: 50.2)
        XCTAssertEqual(a.words.map(\.text), ["rec", "ording"])
    }

    func testInterleavesChannelsByUtterance() {
        let me = words([("Hi", 0), ("there.", 0.4), ("How", 5), ("are", 5.3), ("you?", 5.6)])
        // The other side answers while the user is still finishing, word times overlapping.
        let them = words([("Good,", 1.5), ("thanks.", 1.9), ("Fine", 5.4)])
        let turns = LiveTranscriptBuilder.turns([("Me", me), ("Sam", them)])
        XCTAssertEqual(turns.map(\.speaker), ["Me", "Sam", "Me", "Sam"])
        XCTAssertEqual(turns.map(\.text), ["Hi there.", "Good, thanks.", "How are you?", "Fine"])
        XCTAssertEqual(LiveTranscriptBuilder.format(Array(turns.prefix(2))), "[00:00] Me: Hi there.\n\n[00:01] Sam: Good, thanks.")
    }

    func testMergesASpeakersUtterancesUntilALongPause() {
        let me = words([("One.", 0), ("Two.", 2), ("Three.", 20)])
        let turns = LiveTranscriptBuilder.turns([("Me", me), ("Others", [])])
        XCTAssertEqual(turns.map(\.text), ["One. Two.", "Three."])
    }

    func testSinceReturnsOnlyLaterUtterances() {
        let me = words([("Old", 0), ("words.", 0.3), ("New", 10), ("words.", 10.3)])
        let turns = LiveTranscriptBuilder.turns([("Me", me)], since: 10)
        XCTAssertEqual(turns.map(\.text), ["New words."])
    }

    func testSettledTimeNeverSplitsAnUtterance() {
        let me = words([("Early.", 0), ("Still", 20), ("talking", 20.5), ("now", 21)])
        // Heard up to 25 s: settled would be 21 s, inside the utterance that began at 20 s.
        XCTAssertEqual(LiveTranscriptBuilder.settledUntil([("Me", me)], heard: [25]), 20)
        // The slower channel holds it back.
        XCTAssertEqual(LiveTranscriptBuilder.settledUntil([("Me", me), ("Others", [])], heard: [40, 10]), 6)
        XCTAssertEqual(LiveTranscriptBuilder.settledUntil([("Me", [])], heard: [2]), 0)
    }

    func testModelFamilyFollowsLanguage() {
        XCTAssertEqual(LiveTranscriber.family(for: "en"), .parakeetEnglish)
        XCTAssertEqual(LiveTranscriber.family(for: "fr"), .nemotronMultilingual(.fr))
        XCTAssertEqual(LiveTranscriber.family(for: "auto"), .nemotronMultilingual(.auto))
        // Languages the model lacks fall back to auto-detect.
        XCTAssertEqual(LiveTranscriber.family(for: "ja"), .nemotronMultilingual(.auto))
    }

    func testRemoteAttendees() {
        XCTAssertEqual(remoteAttendeeNames(["me@x.com", "sam@x.com"], primaryUserNames: []), ["sam@x.com"])
        XCTAssertEqual(remoteAttendeeNames(["Alex Doe", "sam@x.com", "kim@x.com"], primaryUserNames: ["Alex"]), ["sam@x.com", "kim@x.com"])
        XCTAssertEqual(remoteAttendeeNames([], primaryUserNames: []), [])
    }

    func testBacklogTakesInOrderWithSilenceFilledIn() {
        var b = AudioBacklog(capacity: 100)
        b.append(.samples([1, 2, 3]))
        b.append(.silence(4))
        b.append(.samples([5]))
        let first = b.take(max: 5)
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.samples, [1, 2, 3, 0, 0])
        XCTAssertFalse(first.skipped)
        let rest = b.take(max: 10)
        XCTAssertEqual(rest.start, 5)
        XCTAssertEqual(rest.samples, [0, 0, 5])
        XCTAssertEqual(b.count, 0)
        XCTAssertEqual(b.end, 8)
        XCTAssertEqual(b.take(max: 10).samples, [])
    }

    func testBacklogDropsWholeChunksFromTheFront() {
        var b = AudioBacklog(capacity: 10)
        for i in 0..<5 { b.append(.samples([Float](repeating: Float(i), count: 4))) }
        // 20 samples arrived, room for 10: the oldest whole chunks go.
        XCTAssertLessThanOrEqual(b.count, 12)
        XCTAssertGreaterThanOrEqual(b.count, 8)
        let next = b.take(max: 100)
        XCTAssertTrue(next.skipped)
        XCTAssertEqual(next.start, 20 - next.samples.count)
        XCTAssertEqual(next.samples.last, 4)
        XCTAssertFalse(b.take(max: 1).skipped)
    }

    func testBacklogShortensAHugeSilence() {
        var b = AudioBacklog(capacity: 10)
        b.append(.silence(1_000_000))
        b.append(.samples([7]))
        XCTAssertEqual(b.count, 10)
        XCTAssertEqual(b.start, 1_000_001 - 10)
        let next = b.take(max: 100)
        XCTAssertTrue(next.skipped)
        XCTAssertEqual(next.samples.count, 10)
        XCTAssertEqual(next.samples.last, 7)
    }
}
