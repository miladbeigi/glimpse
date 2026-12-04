import Foundation
import WhisperKit

/// Which speech model turns a recording into text.
enum SpeechModelChoice: String, Codable, CaseIterable, Identifiable {
    /// Parakeet for the European languages it knows, Whisper for everything else.
    case automatic
    case parakeet
    case whisper
    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .parakeet: return "Parakeet"
        case .whisper: return "Whisper"
        }
    }
}

/// The languages Parakeet v3 transcribes (the 25 European languages of its model card).
let parakeetLanguages: Set<String> = [
    "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
    "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
]

/// Lazily downloads (first use, ~630 MB) and loads Whisper large-v3 turbo.
actor WhisperModels {
    static let shared = WhisperModels()
    static let model = "openai_whisper-large-v3-v20240930_turbo_632MB"

    private var kit: WhisperKit?

    /// Models live next to Glimpse's other data, not in ~/Documents (WhisperKit's default).
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Glimpse/Models/whisper", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func whisper() async throws -> WhisperKit {
        if let kit { return kit }
        log("📝 Loading Whisper \(Self.model) (downloaded on first use)…")
        let config = WhisperKitConfig(model: Self.model, downloadBase: Self.folder, verbose: false,
                                      logLevel: .error, prewarm: true, load: true, download: true)
        let k = try await WhisperKit(config)
        kit = k
        log("✅ Whisper ready")
        return k
    }

    /// The language spoken in a recording: Whisper's language probabilities summed over a few of the
    /// loudest 30-second stretches (the start alone is often greetings or silence).
    func detectLanguage(samples16k: [Float]) async throws -> String? {
        try await detectLanguages(samples16k: samples16k).first
    }

    /// Languages heard in a recording, most likely first.
    func detectLanguages(samples16k: [Float]) async throws -> [String] {
        let window = 16_000 * 30
        guard samples16k.count >= 16_000 * 2 else { return [] }
        let k = try await whisper()
        var starts: [Int] = []
        if samples16k.count <= window {
            starts = [0]
        } else {
            // Rank 30 s windows by loudness and take the 4 loudest.
            let step = max(window, (samples16k.count - window) / 12)
            var ranked: [(Int, Float)] = []
            var s = 0
            while s + window <= samples16k.count {
                var energy: Float = 0
                var i = s
                while i < s + window { energy += samples16k[i] * samples16k[i]; i += 160 }
                ranked.append((s, energy))
                s += step
            }
            starts = ranked.sorted { $0.1 > $1.1 }.prefix(4).map(\.0)
        }
        var total: [String: Float] = [:]
        for start in starts {
            let clip = Array(samples16k[start..<min(start + window, samples16k.count)])
            guard let r = try? await k.detectLangauge(audioArray: clip) else { continue }
            if r.langProbs.isEmpty { total[r.language, default: 0] += 1 }
            for (lang, p) in r.langProbs { total[lang, default: 0] += p }
        }
        return total.sorted { $0.value > $1.value }.map(\.key)
    }
}

/// `whisperkit`: on-device Whisper large-v3 turbo, for any of Whisper's ~100 languages. With no language
/// set it detects the language every 30 seconds, so a call that switches between Persian and English
/// keeps both.
struct WhisperTranscriptionProvider: TranscriptionProvider {
    let id = "whisperkit"
    let name = "Whisper large-v3 turbo"

    var isAvailable: Bool {
        get async { (try? await WhisperModels.shared.whisper()) != nil }
    }

    func transcribe(audioPath: URL, language: String?) async throws -> TranscriptionOutput {
        do {
            return try await ASRGate.shared.run {
                let kit = try await WhisperModels.shared.whisper()
                // The scripts this meeting is written in: the chosen language (and English, which people mix
                // in), or the two languages heard most. Lines in any other script are Whisper inventing text
                // in silence ("Продолжение следует..." over hold music).
                var languages = language.map { [$0, "en"] } ?? []
                if languages.isEmpty, let samples = try? await AudioSampleCache.shared.samples16k(for: audioPath) {
                    languages = Array((try? await WhisperModels.shared.detectLanguages(samples16k: samples))?.prefix(2) ?? [])
                }
                let scripts = Set(languages.map(Script.of(language:)))
                let options = DecodingOptions(
                    task: .transcribe, language: language, temperature: 0,
                    usePrefillPrompt: language != nil, detectLanguage: language == nil,
                    skipSpecialTokens: true, wordTimestamps: true, chunkingStrategy: .vad)
                let results = try await kit.transcribe(audioPath: audioPath.path, decodeOptions: options)
                let merged = TranscriptionUtilities.mergeTranscriptionResults(results)
                let kept = Self.keep(merged.segments, scripts: scripts)
                let segments = kept.compactMap { s -> TranscriptSegment? in
                    let text = Self.clean(s.text)
                    return text.isEmpty ? nil : TranscriptSegment(start: Double(s.start), end: Double(s.end), text: text)
                }
                let words = kept.flatMap { $0.words ?? [] }.map {
                    TimedWord(start: Double($0.start), end: Double($0.end), text: $0.word.hasPrefix(" ") ? $0.word : " " + $0.word)
                }
                let duration = Double(merged.segments.last?.end ?? 0)
                log("📝 Whisper: \(segments.count) segments, language \(merged.language)")
                return TranscriptionOutput(text: segments.map(\.text).joined(separator: " "), segments: segments,
                                           duration: duration, words: words)
            }
        } catch {
            throw ProviderError.transcriptionFailed(error.localizedDescription)
        }
    }

    /// Drop what Whisper invents in silence: segments it thinks hold no speech, lines without a word or number,
    /// lines in a script none of the meeting's languages use, and a line repeated back to back.
    static func keep(_ segments: [TranscriptionSegment], scripts: Set<Script> = []) -> [TranscriptionSegment] {
        var out: [TranscriptionSegment] = []
        for s in segments {
            if s.noSpeechProb > 0.6 && s.avgLogprob < -0.8 { continue }
            let text = clean(s.text)
            guard text.unicodeScalars.contains(where: { $0.properties.isAlphabetic || $0.properties.numericType != nil }) else { continue }
            if let script = Script.dominant(in: text), !scripts.isEmpty, !scripts.contains(script) { continue }
            if let last = out.last, clean(last.text) == clean(s.text), !clean(s.text).isEmpty { continue }
            out.append(s)
        }
        return out
    }

    /// Segment text without any leftover special tokens (`<|0.00|>`, `<|fa|>`).
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// `automatic`: Parakeet when the recording is in one of its languages (fast), Whisper otherwise.
/// With the language setting on Auto-detect, Whisper listens to a few stretches of the recording
/// first and picks.
struct AutomaticTranscriptionProvider: TranscriptionProvider {
    let id = "automatic"
    let name = "Automatic"
    let parakeet: TranscriptionProvider
    let whisper: TranscriptionProvider

    var isAvailable: Bool { get async { await parakeet.isAvailable } }

    func transcribe(audioPath: URL, language: String?) async throws -> TranscriptionOutput {
        if let language {
            return parakeetLanguages.contains(language)
                ? try await parakeet.transcribe(audioPath: audioPath, language: language)
                : try await whisper.transcribe(audioPath: audioPath, language: language)
        }
        let detected: String?
        do {
            let samples = try await AudioSampleCache.shared.samples16k(for: audioPath)
            detected = try await WhisperModels.shared.detectLanguage(samples16k: samples)
        } catch {
            log("⚠️ Language detection failed (\(error.localizedDescription)); using Parakeet")
            detected = nil
        }
        guard let detected, !parakeetLanguages.contains(detected) else {
            log("📝 \(audioPath.lastPathComponent): \(detected ?? "unknown") → Parakeet")
            return try await parakeet.transcribe(audioPath: audioPath, language: detected)
        }
        // Whisper keeps detecting per 30 s, so mixed-language calls keep their English parts.
        log("📝 \(audioPath.lastPathComponent): \(detected) → Whisper")
        return try await whisper.transcribe(audioPath: audioPath, language: nil)
    }
}

/// The writing system of a line, to tell real speech from text Whisper made up in another language.
enum Script: Hashable {
    case latin, arabic, cyrillic, greek, hebrew, devanagari, han, kana, hangul, thai, other

    static func of(language: String) -> Script {
        switch language {
        case "fa", "ar", "ur", "ps", "sd", "ug": return .arabic
        case "ru", "uk", "bg", "sr", "mk", "be", "kk", "mn", "tg", "ba", "tt": return .cyrillic
        case "el": return .greek
        case "he", "yi": return .hebrew
        case "hi", "mr", "ne", "sa": return .devanagari
        case "zh", "yue": return .han
        case "ja": return .kana
        case "ko": return .hangul
        case "th": return .thai
        default: return .latin
        }
    }

    /// The script most of the letters belong to; nil when there are no letters. Han characters count
    /// as kana for a line that also has kana (Japanese).
    static func dominant(in text: String) -> Script? {
        var counts: [Script: Int] = [:]
        for u in text.unicodeScalars where u.properties.isAlphabetic {
            let v = u.value
            let s: Script
            switch v {
            case 0x41...0x24F, 0x1E00...0x1EFF: s = .latin
            case 0x600...0x6FF, 0x750...0x77F, 0xFB50...0xFDFF, 0xFE70...0xFEFF: s = .arabic
            case 0x400...0x52F: s = .cyrillic
            case 0x370...0x3FF: s = .greek
            case 0x590...0x5FF: s = .hebrew
            case 0x900...0x97F: s = .devanagari
            case 0x3040...0x30FF: s = .kana
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: s = .han
            case 0xAC00...0xD7AF, 0x1100...0x11FF: s = .hangul
            case 0xE00...0xE7F: s = .thai
            default: s = .other
            }
            counts[s, default: 0] += 1
        }
        if counts[.kana] != nil, let han = counts.removeValue(forKey: .han) { counts[.kana, default: 0] += han }
        return counts.max { $0.value < $1.value }?.key
    }
}
