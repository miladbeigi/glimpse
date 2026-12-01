import AVFoundation
import XCTest
@testable import Meetings

/// Runs the real streaming model on speech made with `say`, one voice per channel. Downloads the model on first
/// run, so it only runs when asked: GLIMPSE_LIVE_ASR=<language> (e.g. auto or en) swift test --filter LiveTranscriberIntegration
@MainActor
final class LiveTranscriberIntegrationTests: XCTestCase {
    func testTranscribesBothChannelsWhileFed() async throws {
        guard let language = ProcessInfo.processInfo.environment["GLIMPSE_LIVE_ASR"] else { throw XCTSkip("set GLIMPSE_LIVE_ASR") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("live-asr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let a = try speech("Good morning everyone. Let's start with the quarterly budget review.", voice: "Samantha", in: dir)
        let b = try speech("Thanks. The marketing numbers look much better than last month.", voice: "Daniel", in: dir)
        let c = try speech("Great, then we can approve the new hiring plan today.", voice: "Samantha", in: dir)
        let rate = 48_000, gap = rate
        // Mic: a, silence while the call speaks b, then c. Call: silence, b, silence.
        let mic = a + [Float](repeating: 0, count: gap + b.count + gap) + c + [Float](repeating: 0, count: 4 * rate)
        let call = [Float](repeating: 0, count: a.count + gap) + b + [Float](repeating: 0, count: gap + c.count + 4 * rate)

        let store = LiveTranscriptStore.shared
        let session = store.begin(title: "Test", speakers: ["Me", "Sam"])
        store.showsTurns = true
        let transcriber = LiveTranscriber(language: language)
        transcriber.start(session: session)
        let started = Date()
        // Feed in 100 ms chunks at 10x real time, as the capture would (faster, to keep the test short).
        let step = rate / 10
        for offset in stride(from: 0, to: max(mic.count, call.count), by: step) {
            transcriber.ingest(.mic, .samples(Array(mic[offset..<min(offset + step, mic.count)])))
            transcriber.ingest(.system, .samples(Array(call[offset..<min(offset + step, call.count)])))
            try await Task.sleep(for: .milliseconds(10))
        }
        // Wait for the model (first run downloads it) and the last words.
        let deadline = Date().addingTimeInterval(Double(ProcessInfo.processInfo.environment["GLIMPSE_LIVE_WAIT"] ?? "900") ?? 900)
        while Date() < deadline {
            if case .failed(let message) = store.state { XCTFail("failed: \(message)"); break }
            if store.state == .live, store.turns.count >= 3, store.turns.last?.text.lowercased().contains("today") == true { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let text = LiveTranscriptBuilder.format(store.turns)
        print("Live transcript after \(Int(Date().timeIntervalSince(started))) s:\n\(text)\nsettled until \(store.settledUntil)")
        await transcriber.stop()
        store.end()
        store.showsTurns = false

        XCTAssertEqual(store.turns.count, 0)
        let lower = text.lowercased()
        for word in ["morning", "budget", "marketing", "hiring"] { XCTAssertTrue(lower.contains(word), "missing \(word)") }
        let speakers = text.split(separator: "\n").filter { !$0.isEmpty }.map { $0.split(separator: ":").dropFirst().first.map(String.init) ?? "" }
        XCTAssertGreaterThanOrEqual(speakers.count, 3)
    }

    /// 48 kHz mono samples of `text` spoken by `voice`.
    private func speech(_ text: String, voice: String, in dir: URL) throws -> [Float] {
        let url = dir.appendingPathComponent("\(UUID().uuidString).wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", url.path, "--data-format=LEF32@48000", text]
        try say.run()
        say.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
