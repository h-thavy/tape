import AVFoundation
import CryptoKit
import Foundation
import TapeCore
import os

/// Transcribes recordings with Gemini (`gemini-helium` by default, with `gemini-3.5-flash` fallback) over
/// `generateContent`, and can also write meeting recaps directly with Gemini when no Anthropic key is used.
/// Long recordings are converted once to 16 kHz mono AAC, transcribed with piece 0 establishing speaker context
/// followed by up to 3 parallel pieces, checkpointed per piece for resumable retry, and recursively split down
/// to 45 s on content failures so one bad stretch never costs a whole meeting.
struct Gemini: Sendable {
    static let model = ProcessingConfig.defaultTranscriptionModel
    /// Fallback when the primary model stops on a stretch (e.g. finish reason OTHER) or returns 404.
    static let fallbackModel = ProcessingConfig.defaultFallbackModel
    static let base = URL(string: "https://generativelanguage.googleapis.com")!

    let key: String
    private let endpoint: URL
    private let session: URLSession
    private let maximumConcurrentPieces: Int
    private let log = Logger(subsystem: "io.github.h-thavy.tape", category: "gemini")

    init(
        key: String,
        endpoint: URL = Self.base,
        session: URLSession = .shared,
        maximumConcurrentPieces: Int = 3
    ) {
        self.key = key
        self.endpoint = endpoint
        self.session = session
        self.maximumConcurrentPieces = max(1, min(maximumConcurrentPieces, 3))
    }

    struct Failure: LocalizedError {
        let message: String
        /// Eligible for `withRetry` backoff (transient 429/5xx, network errors, or content failures).
        var retryable = false
        /// Content failure on the audio span itself (empty/truncated/no timed lines) — eligible for recursive
        /// halving and, at `<= 2 * smallest`, marking a gap. Rate limits (429) and server outages (5xx) are NOT
        /// splittable: they fail cleanly while keeping the checkpoint intact.
        var splittable = false
        /// Eligible to try `fallbackModel` on the same upload (content failures or HTTP 404 unknown model).
        var allowFallback = false
        var errorDescription: String? { message }
    }

    /// Recordings longer than `partLength * 1.2` (6 min) go in 5-minute parts: fast 3-way parallelism after
    /// part 1 establishes speaker labels, and less likely to stall or hit output limits.
    static let partLength: Double = 5 * 60
    /// The smallest stretch a failing part is split into.
    static let smallest: Double = 45
    static let gapMark = "Couldn't be transcribed:"

    private static let safetySettings: [[String: String]] = [
        "HARM_CATEGORY_HATE_SPEECH",
        "HARM_CATEGORY_HARASSMENT",
        "HARM_CATEGORY_SEXUALLY_EXPLICIT",
        "HARM_CATEGORY_DANGEROUS_CONTENT",
    ].map { ["category": $0, "threshold": "OFF"] }

    private struct Checkpoint: Codable, Sendable {
        var fingerprint: String
        var preparedDigest: String?
        var pieces: [String: String] = [:]
        var split: Set<String> = []
    }

    /// Serializes checkpoint mutations and atomic disk writes while parallel pieces finish out of order.
    private actor CheckpointStore {
        private var state: Checkpoint
        private let url: URL?

        init(_ state: Checkpoint, url: URL?) {
            self.state = state
            self.url = url
        }

        func text(_ key: String) -> String? { state.pieces[key] }
        func wasSplit(_ key: String) -> Bool { state.split.contains(key) }

        func complete(_ key: String, text: String) throws {
            state.pieces[key] = text
            try save()
        }

        func split(_ key: String) throws {
            state.split.insert(key)
            try save()
        }

        private func save() throws {
            guard let url else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        }
    }

    func transcribe(
        _ original: URL,
        prompt: String,
        model: String = Gemini.model,
        checkpoint: URL? = nil,
        preparedDuration: @escaping @MainActor @Sendable (Double) -> Void = { _ in },
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let resolvedModel = ProcessingConfig.normalizedModel(model, fallback: Self.model)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tape-gemini-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let fingerprint = try Self.digest(
            original,
            suffix: "\(resolvedModel)|\(Self.fallbackModel)|\(Int(Self.partLength))|\(prompt)"
        )
        var state = Checkpoint(fingerprint: fingerprint)
        let cachedAudio = checkpoint?.deletingPathExtension().appendingPathExtension("m4a")
        var audio = original

        if let checkpoint,
           let data = try? Data(contentsOf: checkpoint),
           let saved = try? JSONDecoder().decode(Checkpoint.self, from: data),
           saved.fingerprint == fingerprint,
           let cachedAudio,
           let expected = saved.preparedDigest,
           FileManager.default.fileExists(atPath: cachedAudio.path),
           (try? Self.digest(cachedAudio)) == expected {
            state = saved
            audio = cachedAudio
            log.notice("Resuming transcription from checkpoint (\(saved.pieces.count) saved pieces)")
        } else {
            progress("Preparing the audio…")
            let speech = folder.appendingPathComponent("speech.m4a")
            do {
                try await Self.speechAudio(original, to: speech)
                let size = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
                log.notice("Audio for Gemini: \(size(original) / 1024) KB → \(size(speech) / 1024) KB")
                if let cachedAudio, let checkpoint {
                    try FileManager.default.createDirectory(at: cachedAudio.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if FileManager.default.fileExists(atPath: cachedAudio.path) {
                        _ = try FileManager.default.replaceItemAt(cachedAudio, withItemAt: speech)
                    } else {
                        try FileManager.default.moveItem(at: speech, to: cachedAudio)
                    }
                    audio = cachedAudio
                    state.preparedDigest = try Self.digest(cachedAudio)
                    try FileManager.default.createDirectory(at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try JSONEncoder().encode(state).write(to: checkpoint, options: .atomic)
                } else {
                    audio = speech
                }
            } catch {
                log.error("Couldn't convert the audio (\(error.localizedDescription, privacy: .public)); sending it as it is")
            }
        }

        let duration = (try? await AVURLAsset(url: audio).load(.duration).seconds) ?? 0
        if duration.isFinite && duration > 0 {
            await preparedDuration(duration)
        }
        let spans = ProcessingConfig.partSpans(duration: duration, partLength: Self.partLength)
        let count = spans.count
        let store = CheckpointStore(state, url: checkpoint)
        let sharedAudio = audio

        func part(_ index: Int, previous: String?) async throws -> String {
            let chunk = spans[index]
            let result = try await span(
                of: sharedAudio,
                from: chunk.start,
                length: chunk.length,
                whole: count == 1,
                part: count > 1 ? (index + 1, count) : nil,
                previous: previous,
                model: resolvedModel,
                basePrompt: prompt,
                store: store,
                in: folder
            ) { message in
                progress(count == 1 ? message : "Part \(index + 1) of \(count): \(message.lowercased())")
            }
            if count > 1 { log.notice("Transcribed part \(index + 1) of \(count)") }
            return result
        }

        var transcript: [String] = []
        if count == 1 {
            transcript.append(try await part(0, previous: nil))
        } else {
            // Part 1 runs first to establish consistent speaker labels, then subsequent windows run up to 3-way parallel.
            // Note: parallel parts in the same window share the previous window's tail, so brand-new speakers
            // introduced simultaneously in sibling parts may receive the same label; the recap attributes by role.
            transcript.append(try await part(0, previous: nil))
            for lower in stride(from: 1, to: count, by: maximumConcurrentPieces) {
                let previous = transcript.last.map(Self.tail)
                let upper = min(lower + maximumConcurrentPieces, count)
                let batch = await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                    for index in lower..<upper {
                        group.addTask {
                            do { return (index, .success(try await part(index, previous: previous))) }
                            catch { return (index, .failure(error)) }
                        }
                    }
                    // Drain the full window even on error so completed peers save checkpoints and clean up uploads.
                    var results: [(Int, Result<String, Error>)] = []
                    for await result in group { results.append(result) }
                    return results.sorted { $0.0 < $1.0 }
                }
                for (_, result) in batch {
                    transcript.append(try result.get())
                }
            }
        }

        let text = transcript.joined(separator: "\n\n")
        // Nothing but gaps: that's a failure, not a transcript.
        guard text.components(separatedBy: "\n").contains(where: { !$0.isEmpty && !$0.contains(Self.gapMark) }) else {
            throw Failure(
                message: "Gemini couldn't transcribe any of the recording; it stops without saying why (\"OTHER\"). Try again later.",
                retryable: true
            )
        }
        return text
    }

    /// `length` seconds of the recording from `start`, transcribed, with times on the whole recording's clock.
    /// When Gemini hits a content failure (empty, truncated, or untimed reply), the stretch is split in two and
    /// each half tried on its own, down to `smallest`, where what still fails is marked as a gap. Rate limits
    /// (429) and server outages (5xx) propagate cleanly so the checkpoint stays intact for retry.
    private func span(
        of audio: URL,
        from start: Double,
        length: Double,
        whole: Bool,
        part: (Int, Int)? = nil,
        previous: String?,
        model: String,
        basePrompt: String,
        store: CheckpointStore,
        in folder: URL,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let key = "\(Int((start * 1000).rounded())):\(Int((length * 1000).rounded()))"
        if !whole, let saved = await store.text(key), !saved.isEmpty {
            progress("Reusing saved transcript…")
            return saved
        }

        let alreadySplit = whole ? false : await store.wasSplit(key)
        if !alreadySplit {
            let file: URL
            if whole {
                file = audio
            } else {
                file = folder.appendingPathComponent("span-\(Int(start))-\(Int(start + length))-\(UUID().uuidString).m4a")
                try await Self.cut(audio, from: start, length: length, to: file)
            }
            defer { if !whole { try? FileManager.default.removeItem(at: file) } }

            let prompt: String
            if whole {
                prompt = basePrompt
            } else {
                let suffix = part.map { RecapPrompts.transcription(part: $0.0, of: $0.1, previous: previous) }
                    ?? RecapPrompts.transcription(continuing: previous)
                if basePrompt == RecapPrompts.transcription {
                    prompt = suffix
                } else {
                    prompt = basePrompt + suffix.replacingOccurrences(of: RecapPrompts.transcription, with: "")
                }
            }

            do {
                let text = try await withRetry(tries: length > 2 * Self.smallest ? 2 : 3) {
                    let raw = try await transcribeFile(file, prompt: prompt, model: model, progress: progress)
                    guard !whole else { return raw }
                    // An answer without timed lines would otherwise be dropped whole, losing the stretch unnoticed.
                    let cleaned = Transcript.cleanedPart(raw)
                    guard !cleaned.isEmpty else {
                        log.error("Gemini's answer had no timed lines (\(raw.count) characters)")
                        throw Failure(
                            message: "Gemini's answer had no timed lines.",
                            retryable: true,
                            splittable: true,
                            allowFallback: true
                        )
                    }
                    return cleaned
                }
                let result = whole ? text : Transcript.shifted(text, by: start)
                if !whole && !result.contains(Self.gapMark) {
                    try? await store.complete(key, text: result)
                }
                return result
            } catch let failure as Failure where failure.splittable {
                let end = start + length
                guard length > 2 * Self.smallest else {
                    log.error("Gave up on \(Transcript.stamp(start), privacy: .public)–\(Transcript.stamp(end), privacy: .public)")
                    return "[\(Transcript.stamp(start))] [\(Self.gapMark) \(Transcript.stamp(start))–\(Transcript.stamp(end))]"
                }
                if !whole { try? await store.split(key) }
                log.notice("Splitting \(Transcript.stamp(start), privacy: .public)–\(Transcript.stamp(end), privacy: .public) in two")
                progress("Retrying in smaller pieces…")
            }
        }

        let half = (length / 2).rounded()
        let first = try await span(
            of: audio, from: start, length: half, whole: false, previous: previous,
            model: model, basePrompt: basePrompt, store: store, in: folder, progress: progress
        )
        let second = try await span(
            of: audio, from: start + half, length: length - half, whole: false,
            previous: Self.tail(first), model: model, basePrompt: basePrompt, store: store, in: folder, progress: progress
        )
        let combined = first + "\n\n" + second
        if !whole && !combined.contains(Self.gapMark) {
            try? await store.complete(key, text: combined)
        }
        return combined
    }

    /// The last lines of a transcript, for the next part to carry on from.
    private static func tail(_ text: String) -> String {
        text.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.contains(gapMark) }.suffix(12).joined(separator: "\n")
    }

    private func transcribeFile(
        _ audio: URL,
        prompt: String,
        model: String = Gemini.model,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        progress("Uploading…")
        let file = try await upload(audio)
        do {
            try await waitUntilActive(file.name)
            progress("Transcribing…")
            let text: String
            do {
                text = try await generate(prompt: prompt, fileURI: file.uri, mimeType: file.mimeType, model: model)
            } catch let failure as Failure where failure.allowFallback && model != Self.fallbackModel {
                log.notice("\(model, privacy: .public) failed (\(failure.message, privacy: .public)); trying \(Self.fallbackModel, privacy: .public)")
                do {
                    let fallback = try await generate(prompt: prompt, fileURI: file.uri, mimeType: file.mimeType, model: Self.fallbackModel)
                    log.notice("\(Self.fallbackModel, privacy: .public) transcribed it")
                    text = fallback
                } catch let fallbackError as Failure where !fallbackError.splittable {
                    // Never mask a fallback rate limit, auth error, or outage as a splittable content failure.
                    log.error("\(Self.fallbackModel, privacy: .public) failed: \(fallbackError.message, privacy: .public)")
                    throw fallbackError
                } catch {
                    log.error("\(Self.fallbackModel, privacy: .public) failed too: \(error.localizedDescription, privacy: .public)")
                    throw failure
                }
            }
            await removeUpload(file.name)
            return text
        } catch {
            await removeUpload(file.name)
            throw error
        }
    }

    private func removeUpload(_ name: String) async {
        // Detached cleanup so task cancellation doesn't leave uploaded audio behind on Google's servers.
        await Task.detached(priority: .utility) { [self] in
            do { try await self.delete(name) }
            catch { self.log.error("Couldn't delete uploaded audio from Gemini: \(error.localizedDescription, privacy: .public)") }
        }.value
    }

    /// Per-model generation configuration: `thinkingLevel: "low"` for Gemini 3.x / 4.x / Helium,
    /// `thinkingBudget: 0` for legacy Gemini 2.5 models, and omitted on transcription-only models.
    static func generationConfig(for model: String) -> [String: Any] {
        var config: [String: Any] = ["temperature": 0, "maxOutputTokens": 65_536, "responseMimeType": "text/plain"]
        if let thinking = ProcessingConfig.thinkingConfigDictionary(for: model) {
            config["thinkingConfig"] = thinking
        }
        return config
    }

    /// Writes a meeting recap directly with Gemini (no Anthropic key required).
    func recap(system: String, request text: String, model: String = ProcessingConfig.defaultGeminiSummaryModel) async throws -> String {
        let resolvedModel = ProcessingConfig.normalizedModel(model, fallback: ProcessingConfig.defaultGeminiSummaryModel)
        var genConfig: [String: Any] = ["temperature": 0.2, "maxOutputTokens": 65_536]
        if let thinking = ProcessingConfig.thinkingConfigDictionary(for: resolvedModel) {
            genConfig["thinkingConfig"] = thinking
        }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": [["text": text]]]],
            "generationConfig": genConfig,
            "safetySettings": Self.safetySettings,
        ]
        return try await withRetry(tries: 2) {
            var call = request("v1beta/models/\(resolvedModel):generateContent", method: "POST", timeout: 600)
            call.setValue("application/json", forHTTPHeaderField: "Content-Type")
            call.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, _) = try await send(call)
            switch GeminiResponseParser.parse(data) {
            case .ok(let reply):
                return reply
            case .truncated(let reason, _):
                let message = reason == "MAX_TOKENS"
                    ? "Gemini cut the recap short. Your transcript is saved; try again."
                    : "Gemini did not finish the recap (\(reason)). Your transcript is saved; try again."
                throw Failure(message: message, retryable: true)
            case .empty(let reason):
                throw Failure(message: "Gemini's recap reply was empty (\(reason)).", retryable: true)
            case .invalidJSON:
                throw Failure(message: "Gemini's reply was unexpected.", retryable: true)
            }
        }
    }

    /// The transcript through generateContent: one request that waits for the answer (up to 20 minutes).
    private func generate(prompt: String, fileURI: String, mimeType: String, model: String = Gemini.model) async throws -> String {
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt], ["file_data": ["mime_type": mimeType, "file_uri": fileURI]]]]],
            "generationConfig": Self.generationConfig(for: model),
            "safetySettings": Self.safetySettings,
        ]
        var call = request("v1beta/models/\(model):generateContent", method: "POST", timeout: 1200)
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await send(call)
        switch GeminiResponseParser.parse(data) {
        case .ok(let text):
            return text
        case .truncated(let reason, _):
            log.error("generateContent stopped early with finishReason \(reason, privacy: .public)")
            throw Failure(
                message: "Gemini stopped transcribing early (\(reason)).",
                retryable: true,
                splittable: true,
                allowFallback: true
            )
        case .empty(let reason):
            log.error("generateContent gave no text (\(reason, privacy: .public))")
            throw Failure(
                message: "Gemini returned no transcript (\(reason)).",
                retryable: true,
                splittable: true,
                allowFallback: true
            )
        case .invalidJSON:
            throw Failure(message: "Gemini's reply was unexpected.", retryable: true)
        }
    }

    /// Tries `tries` times in all (waiting 5, then 20 seconds) when Gemini fails on its side, hits rate limits,
    /// or the network drops; not for a refused key or an unknown model.
    private func withRetry(tries: Int = 3, _ work: () async throws -> String) async throws -> String {
        var attempt = 1
        while true {
            do {
                return try await work()
            } catch let failure as Failure where failure.retryable && attempt < tries {
                log.notice("Gemini failed (\(failure.message, privacy: .public)); trying again")
            } catch let error as URLError where attempt < tries {
                log.notice("Network error (\(error.localizedDescription, privacy: .public)); trying again")
            }
            try await Task.sleep(for: .seconds(attempt == 1 ? 5 : 20))
            attempt += 1
        }
    }

    private static func digest(_ url: URL, suffix: String = "") throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        if !suffix.isEmpty { hash.update(data: Data(suffix.utf8)) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The audio as speech for Gemini: 16 kHz mono AAC at 48 kbps (a call's 48 kHz stereo is reduced to this by
    /// Gemini anyway).
    private static func speechAudio(_ source: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure(message: "The recording has no audio.") }
        let reader = try AVAssetReader(asset: asset)
        let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                  AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                                  AVLinearPCMIsNonInterleaved: false]
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: pcm)
        reader.add(readerOutput)
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? Failure(message: "Couldn't convert the audio.")
        }
        writer.startSession(atSourceTime: .zero)
        let queue = DispatchQueue(label: "tape.speech-audio")
        let finished: Bool = await withCheckedContinuation { done in
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    guard let buffer = readerOutput.copyNextSampleBuffer() else {
                        input.markAsFinished()
                        done.resume(returning: reader.status == .completed)
                        return
                    }
                    if !input.append(buffer) {
                        reader.cancelReading()
                        done.resume(returning: false)
                        return
                    }
                }
            }
        }
        guard finished else {
            writer.cancelWriting()
            throw writer.error ?? reader.error ?? Failure(message: "Couldn't convert the audio.")
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(message: "Couldn't convert the audio.") }
    }

    /// `length` seconds of `audio` from `start`, as an .m4a (copied as it is when it's AAC, else re-encoded).
    private static func cut(_ audio: URL, from start: Double, length: Double, to output: URL) async throws {
        let asset = AVURLAsset(url: audio)
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A] {
            guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            try? FileManager.default.removeItem(at: output)
            export.outputURL = output
            export.outputFileType = .m4a
            export.timeRange = range
            await export.export()
            if export.status == .completed { return }
        }
        throw Failure(message: "Couldn't split the recording into parts for Gemini.")
    }

    // MARK: - Files API

    struct UploadedFile {
        let name: String
        let uri: String
        let mimeType: String
    }

    func upload(_ audio: URL) async throws -> UploadedFile {
        let size = (try FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? Int) ?? 0
        let mimeType = await Library.audioTypes[audio.pathExtension.lowercased()] ?? "audio/m4a"
        var start = request("upload/v1beta/files", method: "POST")
        start.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        start.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        start.setValue(String(size), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        start.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        start.setValue("application/json", forHTTPHeaderField: "Content-Type")
        start.httpBody = try JSONSerialization.data(withJSONObject: ["file": ["display_name": audio.lastPathComponent]])
        let (_, startResponse) = try await send(start)
        guard let uploadURL = (startResponse.value(forHTTPHeaderField: "x-goog-upload-url")).flatMap(URL.init(string:)) else {
            throw Failure(message: "Gemini didn't accept the upload.")
        }
        var upload = URLRequest(url: uploadURL, timeoutInterval: 600)
        upload.httpMethod = "POST"
        upload.setValue(String(size), forHTTPHeaderField: "Content-Length")
        upload.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        upload.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        let (data, response) = try await session.upload(for: upload, fromFile: audio)
        try check(data, response)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let file = json["file"] as? [String: Any], let name = file["name"] as? String, let uri = file["uri"] as? String
        else { throw Failure(message: "Gemini's upload reply was unexpected.") }
        log.notice("Uploaded \(size) bytes as \(name, privacy: .public)")
        return UploadedFile(name: name, uri: uri, mimeType: (file["mimeType"] as? String) ?? mimeType)
    }

    /// Audio is processed for a moment after upload before it can be used.
    func waitUntilActive(_ name: String) async throws {
        for _ in 0..<120 {
            let (data, _) = try await send(request("v1beta/\(name)", method: "GET"))
            let state = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["state"] as? String
            if state == nil || state == "ACTIVE" { return }
            if state == "FAILED" { throw Failure(message: "Gemini couldn't read the recording.") }
            try await Task.sleep(for: .seconds(2))
        }
        throw Failure(message: "Gemini took too long to take the recording in.")
    }

    func delete(_ name: String) async throws {
        _ = try await send(request("v1beta/\(name)", method: "DELETE"))
    }

    // MARK: - HTTP

    private func request(_ path: String, method: String, timeout: TimeInterval = 120) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        try check(data, response)
        return (data, response as! HTTPURLResponse)
    }

    private func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "No reply from Gemini.") }
        guard !(200..<300).contains(http.statusCode) else { return }
        // The error comes as {"error": {...}}, or sometimes as [{"error": {...}}].
        let json = try? JSONSerialization.jsonObject(with: data)
        let body = (json as? [String: Any]) ?? (json as? [[String: Any]])?.first
        let message = (body?["error"] as? [String: Any])?["message"] as? String
        switch http.statusCode {
        case 400 where message?.lowercased().contains("api key") == true, 401, 403:
            throw Failure(message: "Gemini didn't accept the API key. Check it in Settings.")
        case 404:
            throw Failure(
                message: "Gemini model not found (\(message ?? "404")). Check the model ID in Settings.",
                retryable: false,
                splittable: false,
                allowFallback: true
            )
        case 429:
            throw Failure(
                message: "Gemini's rate limit or quota was reached. Try again in a while.",
                retryable: true,
                splittable: false
            )
        default:
            throw Failure(
                message: "Gemini error \(http.statusCode): \(message ?? "unknown")",
                retryable: http.statusCode >= 500,
                splittable: false
            )
        }
    }
}

extension Gemini {
    /// Test: the same upload sent once to each model, with what came back (TAPE_TEST_MODELS_ON).
    func compare(_ audio: URL, models: [String], prompt: String) async -> String {
        guard let file = try? await upload(audio) else { return "upload failed" }
        defer { Task { try? await delete(file.name) } }
        try? await waitUntilActive(file.name)
        var report: [String] = []
        for model in models {
            let started = Date()
            do {
                let text = try await generate(prompt: prompt, fileURI: file.uri, mimeType: file.mimeType, model: model)
                let lines = text.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
                report.append("\(model): OK in \(Int(Date().timeIntervalSince(started))) s, \(lines.count) timed lines, last \(lines.last?.prefix(9) ?? "-")")
            } catch {
                report.append("\(model): FAILED in \(Int(Date().timeIntervalSince(started))) s: \(error.localizedDescription)")
            }
        }
        return report.joined(separator: "\n")
    }
}
