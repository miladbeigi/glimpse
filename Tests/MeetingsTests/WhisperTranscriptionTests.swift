import Foundation
import WhisperKit
import XCTest
@testable import Meetings

final class WhisperTranscriptionTests: XCTestCase {
    func testCleanRemovesSpecialTokens() {
        XCTAssertEqual(WhisperTranscriptionProvider.clean("<|0.00|> سلام، خوبی؟<|2.40|>"), "سلام، خوبی؟")
        XCTAssertEqual(WhisperTranscriptionProvider.clean("<|fa|><|transcribe|> Hello "), "Hello")
    }

    func testKeepDropsSilenceAndRepeats() {
        func seg(_ text: String, noSpeech: Float = 0.1, logprob: Float = -0.2) -> TranscriptionSegment {
            TranscriptionSegment(text: text, avgLogprob: logprob, noSpeechProb: noSpeech)
        }
        let kept = WhisperTranscriptionProvider.keep([
            seg(" سلام"), seg(" Thank you.", noSpeech: 0.9, logprob: -1.2), seg(" Okay."), seg(" Okay."), seg(" خداحافظ"),
        ])
        XCTAssertEqual(kept.map(\.text), [" سلام", " Okay.", " خداحافظ"])
    }

    func testKeepDropsTextInOtherScripts() {
        let segs = [" Продолжение следует...", " سلام، حالتون چطوره؟", " CEC بری جلو", " Paragraph 4.1.", " .", " 字幕", " 5"]
            .map { TranscriptionSegment(text: $0) }
        let kept = WhisperTranscriptionProvider.keep(segs, scripts: [.arabic, .latin])
        XCTAssertEqual(kept.map(\.text), [" سلام، حالتون چطوره؟", " CEC بری جلو", " Paragraph 4.1.", " 5"])
    }

    func testScriptOfLanguage() {
        XCTAssertEqual(Script.of(language: "fa"), .arabic)
        XCTAssertEqual(Script.of(language: "en"), .latin)
        XCTAssertEqual(Script.dominant(in: "Продолжение"), .cyrillic)
        XCTAssertEqual(Script.dominant(in: "日本語のテキスト"), .kana)
        XCTAssertNil(Script.dominant(in: " ... "))
    }

    func testSettingPicksProvider() {
        var s = SettingsData()
        XCTAssertEqual(s.speechModel, .automatic)
        XCTAssertEqual(s.transcriptionProviderId, "automatic")
        s.speechModel = .whisper
        XCTAssertEqual(s.transcriptionProviderId, "whisperkit")
        s.speechModel = .parakeet
        XCTAssertEqual(s.transcriptionProviderId, "fluidaudio-parakeet")
        XCTAssertTrue(SettingsData.languages.contains("fa"))
        XCTAssertFalse(parakeetLanguages.contains("fa"))
    }

    func testOldSettingsFileDefaultsToAutomatic() throws {
        let old = #"{"language":"auto","liveTranscript":true}"#.data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(SettingsData.self, from: old).speechModel, .automatic)
    }

    /// Runs the real models on a recording. Downloads Whisper on first run, so only when asked:
    /// GLIMPSE_WHISPER_WAV=/path/to/recording.wav [GLIMPSE_WHISPER_OUT=/path/out.txt] swift test --filter WhisperTranscriptionTests
    func testAutomaticOnRecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["GLIMPSE_WHISPER_WAV"] else { throw XCTSkip("set GLIMPSE_WHISPER_WAV") }
        let wav = URL(fileURLWithPath: path)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let left = dir.appendingPathComponent("local.wav"), right = dir.appendingPathComponent("remote.wav")
        try WAVInfo.splitStereo(wav, left: left, right: right)

        let provider = AutomaticTranscriptionProvider(parakeet: FluidAudioTranscriptionProvider(), whisper: WhisperTranscriptionProvider())
        var report = ""
        for (name, url) in [("local", left), ("remote", right)] {
            let samples = try await AudioSampleCache.shared.samples16k(for: url)
            let lang = try await WhisperModels.shared.detectLanguage(samples16k: samples)
            let t0 = Date()
            let out = try await provider.transcribe(audioPath: url, language: nil)
            let secs = Date().timeIntervalSince(t0)
            report += "== \(name): detected \(lang ?? "?"), \(out.segments.count) segments, \(out.words.count) words, \(Int(secs)) s\n"
            for s in out.segments { report += String(format: "[%6.1f] ", s.start) + s.text + "\n" }
            XCTAssertFalse(out.segments.isEmpty)
            await AudioSampleCache.shared.clear()
        }
        if let outPath = ProcessInfo.processInfo.environment["GLIMPSE_WHISPER_OUT"] {
            try report.write(toFile: outPath, atomically: true, encoding: .utf8)
        } else {
            print(report)
        }
    }
}
