// Swift -> ObjC bridge to SpeechAnalyzer (iOS 26+) for the on-device auto captions. Transcription is
// on-device only. Audio is decoded with AVAssetReader because AVAudioFile / SpeechAnalyzer(inputAudioFile:)
// fail on Reddit's sidx CMAF files. Speech is weak-linked and every entry point is guarded by
// `#available(iOS 26, macOS 26, *)`, so the tweak still loads (and reports unsupported) on older systems.

import AVFoundation
import CoreMedia
import Foundation
import os
#if canImport(Speech)
// Weak import: a plain import can emit a strong LC_LOAD_DYLIB with Xcode 26's autolinker, which would stop the tweak loading below iOS 26.
@_weakLinked import Speech
#endif

// Counts, durations and errors only. NEVER log transcript text or URLs.
private let captionLog = Logger(subsystem: "apollofix", category: "AutoCaptions")

@objc(ApolloCaptionTranscriber)
public final class ApolloCaptionTranscriber: NSObject {
    @objc public static let shared = ApolloCaptionTranscriber()

    // Raw values mirror ApolloCaptionModelState in ApolloAutoCaptionsService.h.
    private enum ModelStateRaw {
        static let unsupported = 0
        static let notInstalled = 1
        static let downloading = 2
        static let ready = 3
        static let failed = 4
    }

    // Serial queue rather than NSLock: NSLock.lock()/unlock() are unavailable from async contexts
    // (an error in Swift 6 mode), and this state is touched from async functions and Task closures.
    // Only ever used through withState; never nest withState calls (sync on the same queue deadlocks).
    private let stateQueue = DispatchQueue(label: "app.apolloreborn.captiontranscriber.state")
    private func withState<T>(_ body: () throws -> T) rethrows -> T {
        return try stateQueue.sync(execute: body)
    }
    private var jobs: [String: Task<Void, Never>] = [:]
    private var jobGenerations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 0
    private var installTask: Task<Void, Never>?
    private var installGeneration: UInt64 = 0
    private var installFailed = false

    // Every callback to ObjC goes through the main queue (FIFO, so words blocks precede completion).
    private static func deliver(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    // MARK: Support / model

    @objc public func checkSupport(_ completion: @escaping (Bool) -> Void) {
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            Task {
                var supported = false
                if SpeechTranscriber.isAvailable,
                   await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) != nil {
                    supported = true
                }
                Self.deliver { completion(supported) }
            }
            return
        }
        #endif
        Self.deliver { completion(false) }
    }

    @objc public func modelState(_ completion: @escaping (Int) -> Void) {
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            Task {
                let raw = await self.currentModelState()
                Self.deliver { completion(raw) }
            }
            return
        }
        #endif
        Self.deliver { completion(ModelStateRaw.unsupported) }
    }

    #if canImport(Speech)
    @available(iOS 26.0, macOS 26.0, *)
    private func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func currentModelState() async -> Int {
        let (installing, failed) = withState { (installTask != nil, installFailed) }
        if installing { return ModelStateRaw.downloading }
        if failed { return ModelStateRaw.failed }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            return ModelStateRaw.unsupported
        }
        let transcriber = makeTranscriber(locale: locale)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return ModelStateRaw.ready
        case .supported: return ModelStateRaw.notInstalled
        case .downloading: return ModelStateRaw.notInstalled
        case .unsupported: return ModelStateRaw.unsupported
        @unknown default: return ModelStateRaw.unsupported
        }
    }
    #endif

    @objc public func installModel(_ completion: @escaping (Bool) -> Void) {
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            withState {
                if let existing = installTask {
                    // Join the in-flight install and report its outcome.
                    Task {
                        await existing.value
                        let ok = self.withState { !self.installFailed }
                        Self.deliver { completion(ok) }
                    }
                    return
                }
                installFailed = false
                installGeneration += 1
                let generation = installGeneration
                // Held across create+store: the body's cleanup takes the state queue too, so it cannot beat the store.
                installTask = Task {
                    var success = false
                    do {
                        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
                            throw CancellationError()
                        }
                        let transcriber = self.makeTranscriber(locale: locale)
                        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                            try await request.downloadAndInstall()
                        }
                        success = true
                    } catch {
                        captionLog.error("model install failed: \(error.localizedDescription, privacy: .public)")
                    }
                    self.withState {
                        self.installFailed = !success
                        if self.installGeneration == generation { self.installTask = nil }
                    }
                    Self.deliver { completion(success) }
                }
            }
            return
        }
        #endif
        Self.deliver { completion(false) }
    }

    // MARK: Jobs

    /// Must be called on the main queue. Callbacks are delivered on the main queue, and each one re-checks
    /// that its job is still current within the same main-queue turn, so a cancel made on the main queue
    /// always prevents later callbacks.
    @objc public func transcribeFile(at url: URL, jobID: String,
                                     words: @escaping ([String], [NSNumber], [NSNumber]) -> Void,
                                     completion: @escaping (Bool) -> Void) {
        assert(Thread.isMainThread, "ApolloCaptionTranscriber.transcribeFile must be called on the main queue")
        #if canImport(Speech)
        if #available(iOS 26.0, macOS 26.0, *) {
            withState {
                jobs[jobID]?.cancel()
                nextGeneration += 1
                let generation = nextGeneration
                jobGenerations[jobID] = generation
                jobs[jobID] = Task {
                    let ok = await self.run(url: url, jobID: jobID, generation: generation, words: words)
                    Self.deliver {
                        if self.isCurrent(jobID, generation) {
                            completion(ok)
                        }
                        self.finishJob(jobID, generation)
                    }
                }
            }
            return
        }
        #endif
        Self.deliver { completion(false) }
    }

    /// Must be called on the main queue. Callbacks are delivered on the main queue, and each one re-checks
    /// that its job is still current within the same main-queue turn, so a cancel made on the main queue
    /// always prevents later callbacks.
    @objc public func cancelJob(_ jobID: String) {
        assert(Thread.isMainThread, "ApolloCaptionTranscriber.cancelJob must be called on the main queue")
        let task = withState { () -> Task<Void, Never>? in
            jobGenerations.removeValue(forKey: jobID)
            return jobs.removeValue(forKey: jobID)
        }
        task?.cancel()
    }

    private func isCurrent(_ jobID: String, _ generation: UInt64) -> Bool {
        return withState { jobGenerations[jobID] == generation }
    }

    private func finishJob(_ jobID: String, _ generation: UInt64) {
        withState {
            if jobGenerations[jobID] == generation {
                jobGenerations.removeValue(forKey: jobID)
                jobs.removeValue(forKey: jobID)
            }
        }
    }

    // MARK: Decode + transcribe

    #if canImport(Speech)
    @available(iOS 26.0, macOS 26.0, *)
    private func run(url: URL, jobID: String, generation: UInt64,
                     words: @escaping ([String], [NSNumber], [NSNumber]) -> Void) async -> Bool {
        let started = Date()
        var collector: Task<Int, Error>?
        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else { return false }
            let transcriber = makeTranscriber(locale: locale)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return false }

            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return false }
            let reader = try AVAssetReader(asset: asset)

            let isFloat = format.commonFormat == .pcmFormatFloat32
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: isFloat ? 32 : 16,
                AVLinearPCMIsFloatKey: isFloat,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: !format.isInterleaved,
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }

            // Bounded analyzer input. The reader decodes far faster than the analyzer
            // consumes, so an unbounded stream would queue the whole decoded file. The
            // stream holds at most `capacity` buffers; a second stream of permits (one
            // yielded per buffer the analyzer pulls) lets the reader await capacity
            // instead of yielding past it, so the bounded stream never drops audio.
            let capacity = 8
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
            let (permitStream, permitContinuation) = AsyncStream<Void>.makeStream()
            defer { permitContinuation.finish() }
            let analyzerInput = stream.map { @Sendable input -> AnalyzerInput in
                permitContinuation.yield(())
                return input
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])

            // Start collecting before the analyzer so no early result is missed.
            let resultsTask = Task { () throws -> Int in
                // Wake a reader waiting for a permit if the analyzer stops consuming.
                defer { permitContinuation.finish() }
                var resultCount = 0
                for try await result in transcriber.results {
                    resultCount += 1
                    var texts: [String] = [], starts: [NSNumber] = [], ends: [NSNumber] = []
                    for run in result.text.runs {
                        guard let range = run.audioTimeRange else { continue }
                        let text = String(result.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        if text.isEmpty { continue }
                        texts.append(text); starts.append(NSNumber(value: range.start.seconds)); ends.append(NSNumber(value: range.end.seconds))
                    }
                    if texts.isEmpty { continue }
                    Self.deliver { [weak self] in
                        guard let self = self, self.isCurrent(jobID, generation) else { return }
                        words(texts, starts, ends)
                    }
                }
                return resultCount
            }
            collector = resultsTask

            try await analyzer.start(inputSequence: analyzerInput)

            var frames: AVAudioFrameCount = 0
            var yielded = 0
            var inputFailed = false
            var permits = permitStream.makeAsyncIterator()
            while let sampleBuffer = output.copyNextSampleBuffer() {
                if Task.isCancelled { break }
                let n = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
                guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n) else { continue }
                buffer.frameLength = n
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(n), into: buffer.mutableAudioBufferList)
                if status != noErr { continue }
                frames += n
                // Back-pressure: once `capacity` buffers are in flight, wait for the
                // analyzer to take one. nil means the permits ended or we were cancelled.
                if yielded >= capacity {
                    guard await permits.next() != nil else {
                        if !Task.isCancelled { inputFailed = true }
                        break
                    }
                }
                switch continuation.yield(AnalyzerInput(buffer: buffer)) {
                case .enqueued:
                    yielded += 1
                case .dropped:
                    captionLog.error("analyzer input dropped a buffer")
                    inputFailed = true
                case .terminated:
                    inputFailed = true
                @unknown default:
                    inputFailed = true
                }
                if inputFailed { break }
                await Task.yield()
            }
            continuation.finish()

            if Task.isCancelled || inputFailed || reader.status == .failed {
                reader.cancelReading()
                await analyzer.cancelAndFinishNow()
                resultsTask.cancel()
                captionLog.info("transcription aborted (cancelled=\(Task.isCancelled), inputFailed=\(inputFailed), readerStatus=\(reader.status.rawValue))")
                return false
            }

            try await withTaskCancellationHandler {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }

            let resultCount = try await resultsTask.value
            captionLog.info("transcribed results=\(resultCount) frames=\(frames) seconds=\(Double(frames) / format.sampleRate) elapsed=\(Date().timeIntervalSince(started))")
            return !Task.isCancelled
        } catch {
            collector?.cancel()
            captionLog.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
    #endif
}
