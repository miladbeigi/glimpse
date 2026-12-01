import AVFoundation
import Combine
import FluidAudio
import Foundation

/// The live transcript of the recording in progress: shown in the panel above the recording pill and read by
/// the meeting_live_transcript tool. Rough by design (no speaker separation beyond mic vs. call audio); the
/// transcript written after the recording stops replaces it.
@MainActor
final class LiveTranscriptStore: ObservableObject {
    static let shared = LiveTranscriptStore()

    enum State: Equatable {
        case off
        /// Downloading (first use) or loading the speech model; audio is kept and transcribed once it's ready.
        case loading
        case live
        case failed(String)
    }

    @Published private(set) var state: State = .off
    /// Kept up to date only while `showsTurns` (the panel is open); otherwise built when asked for.
    @Published private(set) var turns: [LiveTurn] = []
    var showsTurns = false {
        didSet { if showsTurns { turns = LiveTranscriptBuilder.turns(channels) } }
    }
    private(set) var title = ""
    /// Changes with every recording, so a transcriber still winding down can't write into the next one.
    private(set) var session = UUID()
    private var speakers: [String] = []
    private var words: [[LiveWord]] = []
    private var heard: [TimeInterval] = []
    private var failed: Set<Int> = []

    var channels: [(speaker: String, words: [LiveWord])] { Array(zip(speakers, words)) }
    /// Speakers whose channel stopped transcribing while the other goes on.
    var failedSpeakers: [String] { failed.sorted().compactMap { $0 < speakers.count ? speakers[$0] : nil } }

    /// A failed channel no longer holds the cursor back.
    var settledUntil: TimeInterval {
        let working = heard.indices.filter { !failed.contains($0) }.map { heard[$0] }
        return LiveTranscriptBuilder.settledUntil(channels, heard: working.isEmpty ? heard : working)
    }

    func begin(title: String, speakers: [String]) -> UUID {
        session = UUID()
        self.title = title
        self.speakers = speakers
        words = speakers.map { _ in [] }
        heard = speakers.map { _ in 0 }
        failed = []
        turns = []
        state = .loading
        return session
    }

    func end() {
        session = UUID()
        state = .off
        turns = []
        words = []
        heard = []
        speakers = []
        failed = []
    }

    fileprivate func set(_ state: State, session: UUID) {
        guard session == self.session, self.state != .off else { return }
        self.state = state
    }

    fileprivate func update(channel: Int, words newWords: [LiveWord]?, heard time: TimeInterval, session: UUID) {
        guard session == self.session, state != .off, channel < words.count else { return }
        heard[channel] = time
        if let newWords {
            words[channel] = newWords
            if showsTurns { turns = LiveTranscriptBuilder.turns(channels) }
        }
    }

    /// One channel's recognizer gave up; the transcript fails only when every channel has.
    fileprivate func channelFailed(_ channel: Int, message: String, session: UUID) {
        guard session == self.session, state != .off else { return }
        failed.insert(channel)
        if failed.count >= speakers.count { state = .failed(message) }
    }
}

/// Transcribes a recording while it happens. Each channel (microphone, call audio) streams through its own
/// recognizer, so the text is labelled by channel the way the final transcript's local channel is.
final class LiveTranscriber: @unchecked Sendable {
    /// Audio waiting for one channel's recognizer.
    private final class Feed {
        let lock = NSLock()
        var backlog = AudioBacklog(capacity: Int(LiveTranscriber.maxBacklogSeconds * LiveTranscriber.inputRate))
        /// Its recognizer stopped (failed, or the transcriber was stopped): new audio is not kept.
        var closed = false
    }

    /// Kept while the model loads or the recognizer falls behind; older audio is dropped beyond it.
    static let maxBacklogSeconds: Double = 120
    fileprivate static let inputRate = CanonicalAudio.sampleRate
    private static let modelRate: Double = 16_000

    private let feeds = [Feed(), Feed()]
    private let family: UnifiedModelFamily
    /// Touched on the main actor only.
    private var task: Task<Void, Never>?
    private var loggedDrop = false
    /// Models loaded: stopping then waits for the recognizers to wind down and free them. While still
    /// downloading or loading it doesn't wait (that can take minutes); the task frees them when loading ends.
    private let readyLock = NSLock()
    private var _ready = false
    private var ready: Bool {
        get { readyLock.withLock { _ready } }
        set { readyLock.withLock { _ready = newValue } }
    }

    init(language: String) {
        family = Self.family(for: language)
    }

    /// English uses the English model; any other choice (auto-detect included) the multilingual one.
    static func family(for language: String) -> UnifiedModelFamily {
        language == "en" ? .parakeetEnglish : .nemotronMultilingual(NemotronUnifiedLanguage(rawValue: language) ?? .auto)
    }

    /// From the capture queue: a channel's next audio on the recording timeline (pauses left out).
    func ingest(_ channel: CombinedAudioCapture.Channel, _ audio: TimelineAudio) {
        let feed = feeds[channel.rawValue]
        let dropped = feed.lock.withLock { feed.closed ? 0 : feed.backlog.append(audio) }
        if dropped > 0 && !loggedDrop {
            loggedDrop = true
            log("⚠️ Live transcript is behind; skipping older audio (the final transcript still has it)")
        }
    }

    /// Transcribe into the store's `session`.
    @MainActor
    func start(session: UUID) {
        let store = LiveTranscriptStore.shared
        let family = self.family
        task = Task.detached(priority: .utility) { [self] in
            var managers: [StreamingUnifiedAsrManager] = []
            do {
                log("📝 Loading live transcription model \(family.displayName) (downloaded on first use)…")
                // One after the other: both use the same files, and the first may download them.
                for _ in feeds {
                    let manager = StreamingUnifiedAsrManager(config: UnifiedConfig(family: family))
                    try await manager.loadModels()
                    managers.append(manager)
                    try Task.checkCancellation()
                }
                log("✅ Live transcription ready")
                ready = true
                await store.set(.live, session: session)
                await withTaskGroup(of: Void.self) { group in
                    for (index, manager) in managers.enumerated() {
                        group.addTask { await self.run(channel: index, manager: manager, store: store, session: session) }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    log("❌ Live transcription unavailable: \(error.localizedDescription)")
                    await store.set(.failed(error.localizedDescription), session: session)
                }
                close()
            }
            for manager in managers { await manager.cleanup() }
        }
    }

    /// Stop at once: no more audio is kept and the recognizers wind down in the background.
    @MainActor
    func cancel() {
        close()
        task?.cancel()
    }

    /// Stop, and once loaded, wait for the recognizers to free their models.
    @MainActor
    func stop() async {
        cancel()
        if ready { await task?.value }
        task = nil
    }

    private func close() {
        for feed in feeds { feed.lock.withLock { feed.closed = true; feed.backlog.removeAll() } }
    }

    /// Timeline index up to which some channel has delivered audio.
    private var timelineEnd: Int {
        feeds.map { f in f.lock.withLock { f.backlog.end } }.max() ?? 0
    }

    private func run(channel: Int, manager: StreamingUnifiedAsrManager, store: LiveTranscriptStore, session: UUID) async {
        let feed = feeds[channel]
        let name = channel == 0 ? "microphone" : "call audio"
        var assembler = LiveWordAssembler()
        var downsampler = Downsampler(from: Self.inputRate, to: Self.modelRate)
        // Recording time of the recognizer's zero: it starts at the first audio it gets, and over after a skip.
        var origin: TimeInterval?
        var failures = 0
        while !Task.isCancelled {
            let next = feed.lock.withLock { feed.backlog.take(max: Int(10 * Self.inputRate)) }
            if next.skipped, origin != nil {
                try? await manager.reset()
                downsampler = Downsampler(from: Self.inputRate, to: Self.modelRate)
                assembler.endWord()
                origin = nil
            }
            guard !next.samples.isEmpty else {
                // Nothing new on this channel: it has heard everything recorded so far.
                await store.update(channel: channel, words: nil, heard: Double(timelineEnd) / Self.inputRate, session: session)
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            let base = origin ?? Double(next.start) / Self.inputRate
            origin = base
            var newWords: [LiveWord]?
            do {
                guard let buffer = downsampler.convert(next.samples) else { continue }
                try await manager.appendAudio(buffer)
                try await manager.processBufferedAudio()
                let tokens = await manager.consumeTokenTimings()
                if !tokens.isEmpty {
                    for t in tokens { assembler.add(token: t.token, start: base + t.startTime, end: base + t.endTime) }
                    newWords = assembler.words
                }
                failures = 0
            } catch {
                if Task.isCancelled { return }
                failures += 1
                log("⚠️ Live transcription error on the \(name): \(error.localizedDescription)")
                if failures >= 5 {
                    log("❌ Live transcription of the \(name) stopped")
                    feed.lock.withLock { feed.closed = true; feed.backlog.removeAll() }
                    await store.channelFailed(channel, message: error.localizedDescription, session: session)
                    return
                }
            }
            let caughtUp = feed.lock.withLock { feed.backlog.count == 0 }
            let heard = Double(caughtUp ? timelineEnd : next.start + next.samples.count) / Self.inputRate
            await store.update(channel: channel, words: newWords, heard: heard, session: session)
        }
    }
}

/// 48 kHz → 16 kHz for the recognizer, through one converter so its filter state carries across chunks.
private struct Downsampler {
    private let converter: AVAudioConverter?
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let ratio: Double

    init(from inputRate: Double, to outputRate: Double) {
        input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false)!
        output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false)!
        converter = AVAudioConverter(from: input, to: output)
        ratio = outputRate / inputRate
    }

    func convert(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let converter,
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
              let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 256)
        else { return nil }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}
