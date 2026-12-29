import Foundation
import Combine
import CWhisper
#if canImport(CTranscribe)
import CTranscribe
#endif
import os.log

private let engineLogger = Logger(subsystem: "com.corvin.engine", category: "transcription")

// TranscriptionResult is defined in Shared/Networking/TranscriptionModels.swift

/// Progress through the chunk list of a single transcription.
/// A struct rather than a tuple so it is `Equatable` and SwiftUI can diff it.
struct ChunkProgress: Equatable {
    var current: Int = 0
    var total: Int = 0

    static let none = ChunkProgress()
}

/// A segment of one `transcribeWindow` run. Times are seconds from the start
/// of the window.
struct WhisperSegment {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    let noSpeechProbability: Float
    let words: [TimedWord]
}

struct WhisperWindowResult {
    let segments: [WhisperSegment]
    let language: String
}

/// What a file transcription asks of the engine beyond plain text.
struct TranscriptionOptions {
    /// Terms the decoder should expect. Given to every chunk, since chunks are
    /// decoded independently.
    var prompt: String?
    /// Terms to fit into a prompt of at most `promptTokens` on the
    /// transcription thread, where the model is already loaded and locked —
    /// dictation passes its dictionary this way instead of fitting it up front.
    /// Ignored when `prompt` is set.
    var promptTerms: [String]?
    var promptTokens = 200
    /// Collect per-word timestamps, which attributing words to speakers needs.
    var wordTimestamps = false
    /// Which model to run. `nil` is the app's active model; any other id is
    /// loaded for this run alone and the active model is left where it is —
    /// History re-transcribes a file with a model of its own choosing while
    /// dictation keeps using the active one.
    var modelID: String?
    /// Drop what is not speech: ring tones, music, applause. Whisper describes
    /// such audio ("ДИНАМИЧНАЯ МУЗЫКА", "[Аплодисменты]") instead of ignoring
    /// it, which in a call transcript would become a turn of its own with a
    /// timestamp. Off for dictation, where the audio is a person talking into a
    /// microphone on purpose.
    var suppressNonSpeech = false
    /// Beam search (5 beams, 5 candidates on fallback) instead of greedy
    /// decoding. On poor audio — a far end held away from the mouth, a line
    /// breaking up — greedy decoding locks onto one invented sentence and
    /// repeats it to the end of the chunk; on the same audio beam search
    /// recovers what was said, for 20–50% more time. Worth it for a recording
    /// transcribed in the background, not for dictation someone is waiting on.
    var beamSearch = false

    static let plain = TranscriptionOptions()
}

/// `TranscriptionResult` plus word timings. A separate type because the
/// keyboard extension compiles `TranscriptionResult` without Shared/Core.
struct TimedTranscriptionResult {
    let text: String
    let language: String
    /// Seconds from the start of the audio. Empty unless `wordTimestamps`.
    let words: [TimedWord]
}

class TranscriptionEngine: ObservableObject {
    private let modelManager: ModelManager
    private var whisperContext: OpaquePointer?
    #if canImport(CTranscribe)
    /// The loaded model when it is not whisper. At most one of this
    /// and `whisperContext` is set; both live under `whisperLock` and the
    /// same generation counter.
    private var transcribeModel: TranscribeCppModel?
    #endif
    /// Languages of the loaded model when it is not whisper. Such a model does
    /// not say which one it heard, see `SpokenLanguage`.
    private var loadedLanguages: [String]?
    private var loadedModelId: String?
    private let whisperLock = NSLock()
    /// The last fitted prompt, under `whisperLock`: streaming dictation asks
    /// for the same terms every second, and tokenising them each time is waste.
    private var promptCache: (terms: [String], maxTokens: Int, modelID: String?, fitted: (prompt: String?, used: Int))?
    private var keepAliveTimer: DispatchSourceTimer?
    /// Interval between keep-alive pings that prevent macOS from paging model out of RAM
    private let keepAliveInterval: TimeInterval = 120 // 2 minutes
    /// How many times one chunk may be redone after a model swap before the run
    /// is called off. Guards against two jobs trading the model forever.
    private static let maxChunkRetries = 5

    /// Bumped every time the whisper context is freed. Replaces the old
    /// `shouldAbort` bool, which `unloadModel()` reset to `false` on its way
    /// out: a chunk loop that had been signalled to stop would find the flag
    /// clear again and call `whisper_full` on the pointer that had just been
    /// freed. A counter is never "un-signalled", so a run that started on
    /// generation N stays invalid forever once the context moves to N+1.
    private var modelGeneration: Int = 0
    private let generationLock = NSLock()

    /// Chunk progress of whatever transcription ran most recently. Shared
    /// across callers by nature — per-call progress goes through the
    /// `onProgress` closure of `transcribe(audioData:onProgress:shouldYield:)`.
    @Published var chunkProgress: ChunkProgress = .none

    private var modelReplaced: AnyCancellable?
    private var activeModelChanged: AnyCancellable?
    /// One preparation at a time, in the order the models were chosen.
    private let preparationQueue = DispatchQueue(label: "corvin.model-preparation", qos: .userInitiated)

    init(modelManager: ModelManager) {
        self.modelManager = modelManager
        modelReplaced = modelManager.modelFileReplaced.sink { [weak self] id in
            DispatchQueue.global(qos: .userInitiated).async { self?.reload(replacedModelID: id) }
        }
        // The model active at launch is warmed up by the app itself.
        activeModelChanged = modelManager.$activeModel
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            // @Published fires before the value is set; one turn later it is.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.prepareActiveModel() }
    }

    /// Loads and warms up a model as soon as it is chosen, or downloaded as the
    /// first one. Left to the first dictation, this made it take 15 s on an
    /// iPhone: load the file, then compile the Metal shaders.
    private func prepareActiveModel() {
        let id = modelManager.activeModel?.id
        modelManager.preparingModelID = id
        guard let id else { return }
        flog("preparing model \(id)")
        preparationQueue.async { [weak self] in
            // Chosen and changed again meanwhile: only the last one matters.
            guard let self, self.modelManager.activeModel?.id == id else { return }
            let started = Date()
            self.warmup()
            flog("model \(id) prepared in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            DispatchQueue.main.async {
                if self.modelManager.preparingModelID == id { self.modelManager.preparingModelID = nil }
            }
        }
    }

    /// The model in memory, `nil` while none is. For tests: takes `whisperLock`.
    var preparedModelID: String? {
        whisperLock.lock()
        defer { whisperLock.unlock() }
        return loadedModelId
    }

    /// An updated model keeps its id, so nothing else would notice that the
    /// copy in memory is the old one. Waits for the chunk in flight; a longer
    /// run picks the new copy up at its next chunk, as after a model swap.
    private func reload(replacedModelID id: String) {
        whisperLock.lock()
        guard loadedModelId == id else {
            whisperLock.unlock()
            return
        }
        flog("model \(id) was updated, reloading")
        bumpGeneration()
        freeContextLocked()
        promptCache = nil
        whisperLock.unlock()
        if modelManager.activeModel?.id == id { warmup() }
    }

    /// Start periodic silent inference to keep model memory pages hot in RAM.
    /// macOS pages out inactive memory to swap; this prevents that for the whisper model.
    func startKeepAlive() {
        stopKeepAlive()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .background))
        timer.schedule(deadline: .now() + keepAliveInterval, repeating: keepAliveInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            // Tiny 0.1s silent buffer — just enough to touch model memory pages
            let samples = [Float](repeating: 0, count: 1600)
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            params.n_threads = 1
            params.print_progress = false
            // Skip the tick rather than queue behind a real transcription —
            // the pages are hot anyway while one is running, and waiting here
            // only lines this up to clobber ctx the moment the lock is free.
            guard self.whisperLock.try() else {
                flog("keepAlive: skipped, transcription in progress")
                return
            }
            defer { self.whisperLock.unlock() }
            // Read the context under the lock, never from outside it.
            #if canImport(CTranscribe)
            if let model = self.transcribeModel {
                _ = try? model.run([Float](repeating: 0, count: 16000), language: nil,
                                   wordTimestamps: false, shouldAbort: { false })
                flog("keepAlive: model memory touched")
                return
            }
            #endif
            guard let ctx = self.whisperContext else { return }
            samples.withUnsafeBufferPointer { ptr in
                _ = whisper_full(ctx, params, ptr.baseAddress, Int32(samples.count))
            }
            flog("keepAlive: model memory touched")
        }
        timer.resume()
        keepAliveTimer = timer
        flog("keepAlive: started (interval=\(Int(keepAliveInterval))s)")
    }

    func stopKeepAlive() {
        if let timer = keepAliveTimer {
            timer.cancel()
            keepAliveTimer = nil
            flog("keepAlive: stopped")
        }
    }

    func loadModel() throws {
        guard let model = modelManager.activeModel else {
            engineLogger.error("no active model")
            throw TranscriptionError.noModel
        }
        try loadModel(model)
    }

    /// Load one specific model. The override path must not read `activeModel`:
    /// a job with a model of its own runs while the active model stays put.
    private func loadModel(_ model: WhisperModel) throws {
        let path = modelManager.modelPath(for: model).path
        engineLogger.info("loading model: \(model.name) from: \(path)")
        engineLogger.info("file exists: \(FileManager.default.fileExists(atPath: path))")

        if model.family != .whisper {
            try loadTranscribeModel(model, path: path)
            return
        }

        // whisper_init_from_file from whisper.cpp
        var params = whisper_context_default_params()
        #if os(iOS)
        #if targetEnvironment(simulator)
        // The simulator's Metal device reports recommendedMaxWorkingSetSize = 0
        // and aborts on the model's buffer allocation. CPU is slow here but it
        // is the only way the app runs at all under the simulator.
        params.use_gpu = false
        flog("GPU disabled (simulator has no usable Metal device)")
        #else
        // Enable Metal GPU on iOS for faster transcription
        params.use_gpu = true
        flog("GPU enabled for iOS (Metal)")
        #endif
        #endif
        flog("calling whisper_init_from_file_with_params...")
        whisperContext = whisper_init_from_file_with_params(path, params)
        if whisperContext == nil {
            flog("whisper_init returned nil")
            throw TranscriptionError.modelLoadFailed
        }
        loadedModelId = model.id
        loadedLanguages = model.languages
        setModelLoaded(true)
        flog("model loaded successfully")
    }

    private func loadTranscribeModel(_ model: WhisperModel, path: String) throws {
        #if canImport(CTranscribe)
        #if targetEnvironment(simulator)
        let useGPU = false  // same reason as whisper's use_gpu above
        #else
        let useGPU = true
        #endif
        do {
            transcribeModel = try TranscribeCppModel(path: path, useGPU: useGPU)
        } catch {
            flog("transcribe.cpp load failed: \(error)")
            throw TranscriptionError.modelLoadFailed
        }
        loadedModelId = model.id
        loadedLanguages = model.languages
        setModelLoaded(true)
        flog("model loaded successfully (\(model.family.rawValue))")
        #else
        flog("\(model.family.rawValue) models are not supported in this build")
        throw TranscriptionError.modelLoadFailed
        #endif
    }

    /// Whether any model is loaded. Caller holds `whisperLock`.
    private var hasContextLocked: Bool {
        #if canImport(CTranscribe)
        if transcribeModel != nil { return true }
        #endif
        return whisperContext != nil
    }

    /// Longest chunk the loaded model takes in one pass. Caller holds `whisperLock`.
    private var maxChunkSamplesLocked: Int {
        #if canImport(CTranscribe)
        if let transcribeModel { return transcribeModel.maxSamples }
        #endif
        return 25 * 16000
    }

    /// - Parameters:
    ///   - onProgress: per-call chunk progress `(current, total)`, called off
    ///     the main thread. Use this instead of `chunkProgress` when more than
    ///     one transcription can be in flight (the batch queue plus the hotkey
    ///     flow) — the published property belongs to whoever ran last.
    ///   - shouldYield: polled between chunks; while it returns `true` the run
    ///     parks itself instead of taking the lock. `whisperLock` only spans a
    ///     single chunk, so without this a live dictation would queue behind a
    ///     25-second batch chunk before *each* of its own chunks.
    ///   - shouldCancel: polled between chunks and from whisper's
    ///     `abort_callback`, so a long file stops within the chunk in flight
    ///     rather than at its end. Throws `CancellationError` once it fires.
    func transcribe(audioData: Data,
                    onProgress: ((Int, Int) -> Void)? = nil,
                    shouldYield: (() -> Bool)? = nil,
                    shouldCancel: (() -> Bool)? = nil) async throws -> TranscriptionResult {
        let result = try await transcribeTimed(audioData: audioData, options: .plain,
                                               onProgress: onProgress, shouldYield: shouldYield,
                                               shouldCancel: shouldCancel)
        return TranscriptionResult(text: result.text, language: result.language)
    }

    /// `transcribe(audioData:)` with a vocabulary prompt and word timestamps,
    /// for file transcription.
    func transcribeTimed(audioData: Data,
                         options: TranscriptionOptions,
                         onProgress: ((Int, Int) -> Void)? = nil,
                         shouldYield: (() -> Bool)? = nil,
                         shouldCancel: (() -> Bool)? = nil) async throws -> TimedTranscriptionResult {
        engineLogger.info("transcribe called, audioData: \(audioData.count) bytes")

        // Minimum ~0.5s of audio at 16kHz 16-bit mono = 16000 bytes
        if audioData.count < 16000 {
            flog("audio too short: \(audioData.count) bytes, skipping whisper_full")
            return TimedTranscriptionResult(text: "", language: "", words: [])
        }

        flog("starting transcription with \(audioData.count) bytes of audio")
        return try await run(options: options, onProgress: onProgress,
                             shouldYield: shouldYield, shouldCancel: shouldCancel) {
            audioData.withUnsafeBytes { buffer -> [Float] in
                let int16Buffer = buffer.bindMemory(to: Int16.self)
                return int16Buffer.map { Float($0) / 32768.0 }
            }
        }
    }

    /// The longest leading run of `terms` whose prompt fits in `maxTokens`,
    /// and that prompt.
    ///
    /// Whisper keeps at most n_text_ctx/2 (224) prompt tokens and silently
    /// drops the *start* of a longer prompt — the terms listed first, which
    /// users put first because they matter most. Trimming here keeps them and
    /// tells the caller how many made it.
    ///
    /// Blocks: may load the model and takes `whisperLock`. Call off the main thread.
    /// - Parameter modelID: the model the prompt is for; nil = the active one.
    func fitPrompt(terms: [String], modelID: String? = nil, maxTokens: Int = 200) throws -> (prompt: String?, used: Int) {
        guard !terms.isEmpty else { return (nil, 0) }
        _ = try prepareContext(modelID: modelID)

        whisperLock.lock()
        defer { whisperLock.unlock() }
        guard hasContextLocked else { throw TranscriptionError.noModel }
        return fittedPromptLocked(terms: terms, maxTokens: maxTokens)
    }

    /// `fitPrompt` for a caller already holding `whisperLock` on a loaded model.
    private func fittedPromptLocked(terms: [String], maxTokens: Int) -> (prompt: String?, used: Int) {
        // A model without prompt support: no terms fit.
        guard !terms.isEmpty, let ctx = whisperContext else { return (nil, 0) }
        if let cache = promptCache, cache.terms == terms, cache.maxTokens == maxTokens,
           cache.modelID == loadedModelId {
            return cache.fitted
        }
        var fitted: (prompt: String?, used: Int) = (nil, 0)
        for count in 1...terms.count {
            let candidate = Self.prompt(from: Array(terms.prefix(count)))
            guard whisper_token_count(ctx, candidate) <= maxTokens else { break }
            fitted = (candidate, count)
        }
        promptCache = (terms, maxTokens, loadedModelId, fitted)
        return fitted
    }

    /// Terms as the decoder should see them: a plain comma-separated list
    /// reads like prior speech, which is what an initial prompt stands for.
    static func prompt(from terms: [String]) -> String {
        terms.joined(separator: ", ") + "."
    }

    /// `transcribe(audioData:)` for audio that is already 16 kHz mono Float32.
    func transcribe(samples: [Float],
                    options: TranscriptionOptions = .plain,
                    onProgress: ((Int, Int) -> Void)? = nil,
                    shouldYield: (() -> Bool)? = nil,
                    shouldCancel: (() -> Bool)? = nil) async throws -> TranscriptionResult {
        // Minimum ~0.5s of audio at 16kHz
        if samples.count < 8000 {
            flog("audio too short: \(samples.count) samples, skipping whisper_full")
            return TranscriptionResult(text: "", language: "")
        }

        flog("starting transcription with \(samples.count) samples of audio")
        let result = try await run(options: options, onProgress: onProgress,
                                   shouldYield: shouldYield, shouldCancel: shouldCancel) {
            samples
        }
        return TranscriptionResult(text: result.text, language: result.language)
    }

    /// - Parameter loadSamples: runs on the transcription thread, so turning a
    ///   long file's bytes into floats stays off the cooperative pool.
    private func run(options: TranscriptionOptions,
                     onProgress: ((Int, Int) -> Void)?,
                     shouldYield: (() -> Bool)?,
                     shouldCancel: (() -> Bool)?,
                     loadSamples: @escaping () -> [Float]) async throws -> TimedTranscriptionResult {
        return try await withCheckedThrowingContinuation { continuation in
            var thread: Thread!
            thread = Thread {
                // Loading happens here rather than in the async prologue: it
                // takes `whisperLock`, and blocking a cooperative-pool thread
                // on a lock held for a whole 25-second chunk is exactly what
                // that pool must never do.
                var myGeneration: Int
                self.setUnloadRequested(false)
                do {
                    myGeneration = try self.prepareContext(modelID: options.modelID)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                var samples = loadSamples()

                // Log audio stats
                var maxAmp = samples.map { abs($0) }.max() ?? 0
                let avgAmp = samples.map { abs($0) }.reduce(0, +) / Float(max(samples.count, 1))
                let nonSilent = samples.filter { abs($0) > 0.01 }.count
                flog("audio stats: maxAmp=\(String(format: "%.4f", maxAmp)), avgAmp=\(String(format: "%.6f", avgAmp)), nonSilent=\(nonSilent)/\(samples.count) (\(String(format: "%.1f", Float(nonSilent) / Float(max(samples.count, 1)) * 100))%)")

                // Normalize if too quiet
                if maxAmp > 0.001 && maxAmp < 0.15 {
                    let gain = min(0.5 / maxAmp, 20.0)
                    flog("normalizing: gain=\(String(format: "%.1f", gain))x")
                    for i in samples.indices { samples[i] *= gain }
                    maxAmp = samples.map { abs($0) }.max() ?? 0
                }

                // Split into chunks (~25s each, cut at silence) for reliable processing
                self.whisperLock.lock()
                let chunkSize = self.maxChunkSamplesLocked
                let prompt = options.prompt
                    ?? options.promptTerms.flatMap { self.fittedPromptLocked(terms: $0, maxTokens: options.promptTokens).prompt }
                self.whisperLock.unlock()
                if options.prompt == nil, let prompt { flog("prompt: \(prompt)") }
                let chunks = Self.splitAtSilence(samples: samples, maxChunkSize: chunkSize)
                flog("split into \(chunks.count) chunks (\(String(format: "%.1f", Float(samples.count) / 16000.0))s total)")

                // Chunks are contiguous, so each starts where the previous ended.
                // Whisper times words from the start of its chunk; this puts
                // them back on the file's timeline.
                var chunkOffsets: [Int] = []
                var nextOffset = 0
                for chunk in chunks {
                    chunkOffsets.append(nextOffset)
                    nextOffset += chunk.count
                }

                DispatchQueue.main.async { self.chunkProgress = ChunkProgress(current: 0, total: chunks.count) }
                onProgress?(0, chunks.count)

                var abortToken = AbortToken(engine: self, generation: myGeneration,
                                            shouldCancel: shouldCancel)

                var fullText = ""
                var words: [TimedWord] = []
                var detectedLang = ""
                var cancelled = false

                // Indexed rather than `for in`: a chunk interrupted by a model
                // swap is retried on the reloaded context. Breaking out instead
                // would return half a transcript as a success.
                var idx = 0
                var retries = 0
                var failure: Error?
                while idx < chunks.count {
                    let chunk = chunks[idx]

                    // Step aside for the live dictation flow rather than
                    // interleaving chunk-for-chunk with it. Parked for the
                    // whole dictation, so a job running its own model does not
                    // fight dictation over which model is resident.
                    while shouldYield?() == true, shouldCancel?() != true, !self.isUnloadRequested() {
                        Thread.sleep(forTimeInterval: 0.1)
                    }

                    if shouldCancel?() == true {
                        flog("transcription cancelled at chunk \(idx)")
                        cancelled = true
                        break
                    }

                    if self.isUnloadRequested() {
                        flog("transcription stopped at chunk \(idx): model unloaded")
                        cancelled = true
                        break
                    }

                    // Someone swapped the model: dictation loads the active
                    // one, another job may load its own. Take the context back
                    // and redo this chunk.
                    if self.currentGeneration() != myGeneration {
                        guard retries < Self.maxChunkRetries else {
                            flog("transcription gave up on chunk \(idx): the model kept changing")
                            failure = TranscriptionError.transcriptionFailed
                            break
                        }
                        retries += 1
                        do {
                            myGeneration = try self.prepareContext(modelID: options.modelID)
                            abortToken = AbortToken(engine: self, generation: myGeneration,
                                                    shouldCancel: shouldCancel)
                            flog("chunk \(idx + 1): context re-acquired after a model swap")
                        } catch {
                            failure = error
                            break
                        }
                        continue
                    }

                    DispatchQueue.main.async { self.chunkProgress = ChunkProgress(current: idx + 1, total: chunks.count) }
                    onProgress?(idx + 1, chunks.count)
                    flog("chunk \(idx+1)/\(chunks.count): \(chunk.count) samples (\(String(format: "%.1f", Float(chunk.count) / 16000.0))s)")

                    var params = whisper_full_default_params(
                        options.beamSearch ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
                    if options.beamSearch {
                        params.beam_search.beam_size = 5
                        params.greedy.best_of = 5
                    }
                    params.language = nil
                    params.translate = false
                    params.n_threads = Int32(max(1, ProcessInfo.processInfo.activeProcessorCount - 2))
                    params.print_progress = false
                    params.token_timestamps = options.wordTimestamps
                    params.suppress_nst = options.suppressNonSpeech

                    // The token carries the generation this run started on, so
                    // the callback aborts only for *its own* invalidation and
                    // not for some unrelated later reload.
                    params.abort_callback = { userData in
                        guard let ptr = userData else { return false }
                        let token = Unmanaged<AbortToken>.fromOpaque(ptr).takeUnretainedValue()
                        return token.engine.currentGeneration() != token.generation
                            || token.shouldCancel?() == true
                    }
                    params.abort_callback_user_data = Unmanaged.passUnretained(abortToken).toOpaque()

                    // The lock has to span the result readout, not just the run:
                    // the segment texts live inside ctx and the next whisper_full
                    // on the same ctx frees them. Reading them unlocked let the
                    // keepAlive tick overwrite the buffer mid-copy, which handed
                    // String(cString:) bytes that changed after it had validated
                    // them — an ill-formed String that later trapped in AppKit.
                    self.whisperLock.lock()

                    #if canImport(CTranscribe)
                    if let model = self.transcribeModel, self.currentGeneration() == myGeneration {
                        let chunkStart = TimeInterval(chunkOffsets[idx]) / 16000
                        do {
                            let token = abortToken
                            let out = try model.run(chunk, language: nil, wordTimestamps: options.wordTimestamps,
                                                    shouldAbort: {
                                token.engine.currentGeneration() != token.generation
                                    || token.shouldCancel?() == true
                            })
                            let languages = self.loadedLanguages ?? []
                            self.whisperLock.unlock()
                            // Chunks come back without a leading space, unlike
                            // whisper's segments.
                            let text = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !text.isEmpty { fullText += (fullText.isEmpty ? "" : " ") + text }
                            words += out.words.map {
                                TimedWord(text: $0.text, start: $0.start + chunkStart, end: $0.end + chunkStart)
                            }
                            if detectedLang.isEmpty {
                                detectedLang = SpokenLanguage.guess(from: fullText, among: languages)
                            }
                            flog("chunk \(idx+1) done, total text length: \(fullText.count)")
                        } catch is CancellationError {
                            // Stopped by the callback: the top of the loop
                            // tells a cancel, an unload and a model swap apart.
                            self.whisperLock.unlock()
                            flog("chunk \(idx + 1): aborted")
                            continue
                        } catch {
                            self.whisperLock.unlock()
                            flog("transcribe.cpp failed on chunk \(idx): \(error)")
                        }
                        idx += 1
                        retries = 0
                        continue
                    }
                    #endif

                    // Re-read the context every chunk instead of capturing it
                    // once before the loop: between two chunks the model can be
                    // swapped out from under us and the old pointer freed.
                    guard let ctx = self.whisperContext, self.currentGeneration() == myGeneration else {
                        self.whisperLock.unlock()
                        flog("chunk \(idx + 1): context released under us, retrying")
                        continue
                    }

                    let result = withExtendedLifetime(abortToken) {
                        Self.withOptionalCString(prompt) { promptPtr in
                            var runParams = params
                            runParams.initial_prompt = promptPtr
                            // Without this whisper conditions only the first
                            // window on the prompt; a chunk is often longer.
                            runParams.carry_initial_prompt = promptPtr != nil
                            return chunk.withUnsafeBufferPointer { ptr in
                                whisper_full(ctx, runParams, ptr.baseAddress, Int32(chunk.count))
                            }
                        }
                    }

                    if result != 0 {
                        self.whisperLock.unlock()
                        if self.currentGeneration() != myGeneration || self.isUnloadRequested() {
                            // Aborted through the callback, not a decode failure.
                            flog("chunk \(idx + 1): aborted, retrying on a fresh context")
                            continue
                        }
                        flog("whisper_full failed on chunk \(idx)")
                        idx += 1
                        retries = 0
                        continue
                    }

                    let nSegments = whisper_full_n_segments(ctx)
                    let chunkStart = TimeInterval(chunkOffsets[idx]) / 16000
                    for i in 0..<nSegments {
                        guard let segText = whisper_full_get_segment_text(ctx, i) else { continue }
                        let text = String(cString: segText)
                        if let prompt, Self.isPromptEcho(text, prompt: prompt) {
                            flog("chunk \(idx+1): dropped segment repeating the prompt")
                            continue
                        }
                        if options.suppressNonSpeech {
                            let silence = whisper_full_get_segment_no_speech_prob(ctx, i)
                            if silence > Self.nonSpeechProbability {
                                flog("chunk \(idx+1): dropped '\(text.prefix(40))' (no speech, p=\(silence))")
                                continue
                            }
                            if Self.isSoundEvent(text) {
                                flog("chunk \(idx+1): dropped '\(text.prefix(40))' (a described sound)")
                                continue
                            }
                        }
                        fullText += text
                        if options.wordTimestamps {
                            words += Self.readWords(ctx, segment: i, offset: chunkStart)
                        }
                    }

                    if detectedLang.isEmpty {
                        let langId = whisper_full_lang_id(ctx)
                        detectedLang = String(cString: whisper_lang_str(langId))
                    }
                    self.whisperLock.unlock()
                    flog("chunk \(idx+1) done, total text length: \(fullText.count)")
                    idx += 1
                    retries = 0
                }

                DispatchQueue.main.async { self.chunkProgress = .none }

                if let failure {
                    continuation.resume(throwing: failure)
                    return
                }

                if cancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                // Belt and braces: re-decode before publishing. A String that
                // claims to hold valid UTF-8 but doesn't will trap the moment
                // AppKit walks it as UTF-16 — better a row of ￼ than a SIGTRAP.
                let text = String(decoding: Array(fullText.utf8), as: UTF8.self)
                flog("all chunks done, raw text='\(text.prefix(200))', lang=\(detectedLang)")

                var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Filter out whisper hallucination tokens on silence
                let blanks: Set<String> = ["[BLANK_AUDIO]", "(BLANK_AUDIO)", "[silence]", "(silence)"]
                if blanks.contains(cleaned) {
                    flog("filtered hallucination: '\(cleaned)'")
                    cleaned = ""
                }
                words.removeAll { blanks.contains($0.text) }
                if cleaned.isEmpty { words = [] }

                continuation.resume(returning: TimedTranscriptionResult(
                    text: cleaned,
                    language: detectedLang,
                    words: words
                ))
            }
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    /// One whisper run over a short window of live audio, for streaming.
    ///
    /// Synchronous: it blocks the caller for the whole run, so call it from a
    /// queue of your own, never the main thread or the cooperative pool.
    /// Unlike `transcribe`, it does not chunk, normalise or filter — the
    /// streaming recognizer owns those decisions.
    ///
    /// - Parameters:
    ///   - prompt: text the decoder treats as what was said just before.
    ///   - promptTerms: dictionary terms, fitted into `promptTokens` and put
    ///     before `prompt`. Whisper keeps the *last* 224 prompt tokens, so the
    ///     two together must fit or the terms are what gets dropped.
    ///   - language: whisper language code, or nil to auto-detect.
    func transcribeWindow(samples: [Float], prompt: String?,
                          promptTerms: [String]? = nil, promptTokens: Int = 100,
                          language: String?) throws -> WhisperWindowResult {
        // The model can be swapped or updated under a live dictation. The words
        // so far are typed already, so redo the window rather than end there.
        for _ in 0..<Self.maxChunkRetries {
            do {
                return try transcribeWindowOnce(samples: samples, prompt: prompt, promptTerms: promptTerms,
                                                promptTokens: promptTokens, language: language)
            } catch is CancellationError where !isUnloadRequested() {
                flog("streaming window: model changed, retrying")
            }
        }
        throw CancellationError()
    }

    private func transcribeWindowOnce(samples: [Float], prompt: String?, promptTerms: [String]?,
                                      promptTokens: Int, language: String?) throws -> WhisperWindowResult {
        let myGeneration = try prepareContext()

        // whisper_full produces no segments for input under a second.
        var input = samples
        let minSamples = 16000 + 1600
        if input.count < minSamples {
            input += [Float](repeating: 0, count: minSamples - input.count)
        }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.translate = false
        params.n_threads = Int32(max(1, ProcessInfo.processInfo.activeProcessorCount - 2))
        params.print_progress = false
        params.no_context = true
        params.token_timestamps = true
        params.suppress_nst = true

        let abortToken = AbortToken(engine: self, generation: myGeneration, shouldCancel: nil)
        params.abort_callback = { userData in
            guard let ptr = userData else { return false }
            let token = Unmanaged<AbortToken>.fromOpaque(ptr).takeUnretainedValue()
            return token.engine.currentGeneration() != token.generation
        }
        params.abort_callback_user_data = Unmanaged.passUnretained(abortToken).toOpaque()

        // Held through the readout: segment and token texts live inside ctx.
        whisperLock.lock()
        defer { whisperLock.unlock() }
        guard let ctx = whisperContext, currentGeneration() == myGeneration else {
            // Streaming is whisper-only; `DictationCoordinator` never starts it
            // on a model without `supportsStreaming`.
            if hasContextLocked, currentGeneration() == myGeneration { throw TranscriptionError.transcriptionFailed }
            throw CancellationError()
        }

        let dictionary = promptTerms.flatMap { fittedPromptLocked(terms: $0, maxTokens: promptTokens).prompt }
        let fullPrompt = [dictionary, prompt].compactMap { $0 }.joined(separator: " ")

        let status: Int32 = withExtendedLifetime(abortToken) {
            Self.withOptionalCString(language) { languagePtr in
                Self.withOptionalCString(fullPrompt.isEmpty ? nil : fullPrompt) { promptPtr in
                    var runParams = params
                    runParams.language = languagePtr
                    runParams.initial_prompt = promptPtr
                    return input.withUnsafeBufferPointer { ptr in
                        whisper_full(ctx, runParams, ptr.baseAddress, Int32(ptr.count))
                    }
                }
            }
        }
        guard status == 0 else {
            if currentGeneration() != myGeneration { throw CancellationError() }
            throw TranscriptionError.transcriptionFailed
        }

        var segments: [WhisperSegment] = []
        for i in 0..<whisper_full_n_segments(ctx) {
            let words = Self.readWords(ctx, segment: i, offset: 0)
            let text = whisper_full_get_segment_text(ctx, i).map { String(decoding: Self.bytes(of: $0), as: UTF8.self) } ?? ""
            if let dictionary, Self.isPromptEcho(text, prompt: dictionary) {
                flog("transcribeWindow: dropped segment repeating the dictionary")
                continue
            }
            segments.append(WhisperSegment(
                text: text,
                start: Double(whisper_full_get_segment_t0(ctx, i)) / 100,
                end: Double(whisper_full_get_segment_t1(ctx, i)) / 100,
                noSpeechProbability: whisper_full_get_segment_no_speech_prob(ctx, i),
                words: words
            ))
        }

        let language = String(cString: whisper_lang_str(whisper_full_lang_id(ctx)))
        return WhisperWindowResult(segments: segments, language: language)
    }

    /// Words of segment `segment` from the last `whisper_full` on `ctx`, with
    /// `offset` seconds added to their times. Needs `token_timestamps` on that
    /// run; the caller holds `whisperLock`, since token texts live inside ctx.
    private static func readWords(_ ctx: OpaquePointer, segment i: Int32, offset: TimeInterval) -> [TimedWord] {
        let eot = whisper_token_eot(ctx)
        var words: [TimedWord] = []
        var wordBytes: [UInt8] = []
        var wordStart: Int64 = 0
        var wordEnd: Int64 = 0

        // Bytes, not Strings, until a word is complete: BPE tokens split
        // Cyrillic letters mid-character, so a single token is often not
        // valid UTF-8 on its own.
        func finishWord() {
            let text = String(decoding: wordBytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                words.append(TimedWord(text: text,
                                       start: offset + Double(wordStart) / 100,
                                       end: offset + Double(wordEnd) / 100))
            }
            wordBytes = []
        }

        for j in 0..<whisper_full_n_tokens(ctx, i) {
            guard whisper_full_get_token_id(ctx, i, j) < eot,
                  let tokenText = whisper_full_get_token_text(ctx, i, j) else { continue }
            let bytes = Self.bytes(of: tokenText)
            if bytes.first == 0x20, !wordBytes.isEmpty {
                finishWord()
            }
            let data = whisper_full_get_token_data(ctx, i, j)
            if wordBytes.isEmpty {
                wordStart = data.t0
            }
            wordBytes += bytes
            wordEnd = data.t1
        }
        finishWord()
        return words
    }

    /// How sure whisper has to be that a segment holds no speech before it is
    /// dropped. Only consulted with `suppressNonSpeech`, and deliberately
    /// close to certainty: dropping a segment takes its words with it, and a
    /// reply left without words disappears from a call transcript. Segments
    /// straddling a compacted stream's separator carry a raised probability
    /// even when someone is talking, which is the other reason not to be brave
    /// here. Ring tones and music are caught by `isSoundEvent` anyway.
    static let nonSpeechProbability: Float = 0.9

    /// Whisper describes audio it cannot transcribe rather than staying quiet:
    /// "[Аплодисменты]", "(phone ringing)", "ДИНАМИЧНАЯ МУЗЫКА". One bracketed
    /// phrase, or several words in capitals with no punctuation at all —
    /// neither is how a person's speech comes back. Shouting does come back in
    /// capitals, but it keeps its commas and exclamation marks, and one
    /// bracketed aside inside a sentence keeps the sentence.
    static func isSoundEvent(_ segment: String) -> Bool {
        let text = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        for pair in [("[", "]"), ("(", ")")] where text.hasPrefix(pair.0) && text.hasSuffix(pair.1) {
            // Not "[Музыка] я вас слушаю [Аплодисменты]", which would take the
            // speech between them along with it.
            let inside = text.dropFirst().dropLast()
            if !inside.contains(where: { "[]()".contains($0) }) { return true }
        }
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard words.count >= 2, !text.contains(where: { ",.!?…".contains($0) }) else { return false }
        let letters = text.filter { $0.isLetter }
        guard letters.count >= 6 else { return false }
        return letters.allSatisfy { $0.isUppercase }
    }

    /// Whisper given a prompt sometimes "transcribes" silence as the prompt
    /// itself. A segment whose letters are a substantial run of the prompt's
    /// is that echo, not speech.
    static func isPromptEcho(_ segment: String, prompt: String) -> Bool {
        func letters(_ s: String) -> String {
            String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        let seg = letters(segment)
        let full = letters(prompt)
        guard !seg.isEmpty, !full.isEmpty else { return false }
        return seg.count >= min(20, full.count) && full.contains(seg)
    }

    private static func bytes(of cString: UnsafePointer<CChar>) -> [UInt8] {
        Array(UnsafeBufferPointer(start: UnsafeRawPointer(cString).assumingMemoryBound(to: UInt8.self),
                                  count: strlen(cString)))
    }

    private static func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) throws -> R) rethrows -> R {
        guard let string else { return try body(nil) }
        return try string.withCString(body)
    }

    /// Never waits on `whisperLock`: iOS reads this on the main thread when the
    /// app becomes active, while a warmup may hold the lock for as long as a
    /// first Metal compile takes — 1.5.4 did take the lock here, and the
    /// launch watchdog (0x8BADF00D) killed the app on a hot iPhone.
    var isModelLoaded: Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return modelLoaded
    }

    /// Mirrors `hasContextLocked` for `isModelLoaded`. Written under
    /// `whisperLock` (where the context changes), read under `generationLock`.
    private var modelLoaded = false

    private func setModelLoaded(_ loaded: Bool) {
        generationLock.lock()
        modelLoaded = loaded
        generationLock.unlock()
    }

    func unloadModel() {
        stopKeepAlive()
        setUnloadRequested(true)
        // Bump before taking the lock: an in-flight whisper_full polls the
        // generation through abort_callback, unwinds, and hands us the lock.
        bumpGeneration()
        whisperLock.lock()
        freeContextLocked()
        whisperLock.unlock()
    }

    /// Make sure the context matches the active model and return the
    /// generation this run is entitled to use.
    ///
    /// All of it under the lock: unlocked, two callers could both decide the
    /// model needed swapping and the loser would free the context the winner
    /// was already running on.
    /// - Parameter modelID: `nil` for the active model; otherwise that model,
    ///   which must be downloaded.
    private func prepareContext(modelID: String? = nil) throws -> Int {
        whisperLock.lock()
        defer { whisperLock.unlock() }

        let wanted: WhisperModel?
        if let modelID {
            wanted = modelManager.models.first { $0.id == modelID && $0.isDownloaded }
        } else {
            wanted = modelManager.activeModel
        }
        guard let model = wanted else { throw TranscriptionError.noModel }
        if !hasContextLocked || loadedModelId != model.id {
            engineLogger.info("need to load/reload model (ctx=\(self.hasContextLocked ? "set" : "nil"), loaded=\(self.loadedModelId ?? "nil"), wanted=\(model.id))")
            bumpGeneration()
            freeContextLocked()
            try loadModel(model)
        }
        guard hasContextLocked else { throw TranscriptionError.noModel }
        return currentGeneration()
    }

    /// Set while the model is torn down for good (quit, iOS background). A run
    /// treats it as a stop; a mere model swap only makes the run reload.
    private var unloadRequested = false

    private func setUnloadRequested(_ requested: Bool) {
        generationLock.lock()
        unloadRequested = requested
        generationLock.unlock()
    }

    private func isUnloadRequested() -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return unloadRequested
    }

    private func currentGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return modelGeneration
    }

    /// Invalidate every transcription currently running on this context.
    private func bumpGeneration() {
        generationLock.lock()
        modelGeneration &+= 1
        generationLock.unlock()
    }

    /// Free the whisper context. Caller must hold `whisperLock` and must have
    /// bumped the generation first, or an in-flight run will keep using it.
    private func freeContextLocked() {
        guard hasContextLocked else { return }
        flog("unloading model (loadedModelId=\(loadedModelId ?? "nil"))")
        if let ctx = whisperContext { whisper_free(ctx) }
        whisperContext = nil
        #if canImport(CTranscribe)
        transcribeModel = nil
        #endif
        loadedModelId = nil
        loadedLanguages = nil
        setModelLoaded(false)
    }

    /// Ties an `abort_callback` to the generation its run started on.
    /// A C function pointer cannot capture, so the pair travels as user data.
    private final class AbortToken {
        let engine: TranscriptionEngine
        let generation: Int
        let shouldCancel: (() -> Bool)?
        init(engine: TranscriptionEngine, generation: Int, shouldCancel: (() -> Bool)?) {
            self.engine = engine
            self.generation = generation
            self.shouldCancel = shouldCancel
        }
    }

    /// Ensure model is loaded, reload if needed (e.g. after memory warning)
    func ensureModelLoaded() {
        guard modelManager.activeModel != nil else { return }
        if !isModelLoaded {
            flog("ensureModelLoaded: model not in memory, reloading")
            warmup()
        }
    }

    /// Preload model + warm up Metal shaders with a tiny silent transcription
    func warmup() {
        // 1 second of silence at 16kHz
        let samples = [Float](repeating: 0, count: 16000)
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
        params.print_progress = false
        whisperLock.lock()
        defer { whisperLock.unlock() }
        // Another model in memory is as good as none: warming that one up would
        // leave the load to the first dictation.
        if !hasContextLocked || loadedModelId != modelManager.activeModel?.id {
            if hasContextLocked {
                bumpGeneration()
                freeContextLocked()
                promptCache = nil
            }
            try? loadModel()
        }
        #if canImport(CTranscribe)
        if let model = transcribeModel {
            _ = try? model.run(samples, language: nil, wordTimestamps: false, shouldAbort: { false })
            return
        }
        #endif
        guard let ctx = whisperContext else { return }
        samples.withUnsafeBufferPointer { ptr in
            _ = whisper_full(ctx, params, ptr.baseAddress, Int32(samples.count))
        }
    }

    /// Split audio samples into chunks at silence boundaries.
    /// Each chunk is at most maxChunkSize samples, split at the quietest point near the boundary.
    private static func splitAtSilence(samples: [Float], maxChunkSize: Int) -> [[Float]] {
        guard samples.count > maxChunkSize else {
            return [samples]
        }

        var chunks = [[Float]]()
        var offset = 0

        while offset < samples.count {
            let remaining = samples.count - offset
            if remaining <= maxChunkSize {
                chunks.append(Array(samples[offset...]))
                break
            }

            // Look for quietest spot in the last 20% of the chunk window
            let searchStart = offset + Int(Double(maxChunkSize) * 0.8)
            let searchEnd = min(offset + maxChunkSize, samples.count)
            let windowSize = 800 // ~50ms at 16kHz

            var bestPos = searchEnd
            var bestEnergy: Float = .greatestFiniteMagnitude

            var pos = searchStart
            while pos + windowSize <= searchEnd {
                var energy: Float = 0
                for j in pos..<(pos + windowSize) {
                    energy += samples[j] * samples[j]
                }
                if energy < bestEnergy {
                    bestEnergy = energy
                    bestPos = pos + windowSize / 2
                }
                pos += windowSize / 2 // step by half window
            }

            chunks.append(Array(samples[offset..<bestPos]))
            offset = bestPos
        }

        return chunks
    }

    deinit {
        stopKeepAlive()
        unloadModel()
    }

    enum TranscriptionError: LocalizedError {
        case noModel
        case modelLoadFailed
        case transcriptionFailed

        var errorDescription: String? {
            switch self {
            case .noModel: return "engine.noModel".localized
            case .modelLoadFailed: return "engine.modelLoadFailed".localized
            case .transcriptionFailed: return "engine.transcriptionFailed".localized
            }
        }
    }
}
