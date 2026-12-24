import AppKit
import TapeCore
import os

/// Turns each finished recording into a transcript (Gemini) and a recap (Claude), one recording at a time.
/// The transcript is kept, so a failed recap is retried without transcribing again.
@MainActor
final class Processor {
    static let shared = Processor()

    private var running = false
    private let log = Logger(subsystem: "io.github.h-thavy.tape", category: "processor")

    private var library: Library { Library.shared }

    /// Queues a recording (or makes the recap again).
    func process(_ id: String, again: Bool = false) {
        guard let item = library.item(id) else { return }
        if again {
            try? FileManager.default.removeItem(at: library.recapURL(item))
        }
        library.update(id) {
            $0.status = .queued
            $0.detail = nil
        }
        runNext()
    }

    /// Runs whatever is waiting: after launch, and when the API keys are saved.
    func resume() {
        for item in library.items where item.status == .waitingForKeys {
            library.update(item.id) { $0.status = .queued }
        }
        runNext()
    }

    private func runNext() {
        guard !running, let next = library.items.reversed().first(where: { $0.status == .queued }) else { return }
        let bloodEngine = BloodEngine.locate()
        let geminiKey = APIKeys.get(.gemini)
        let anthropicKey = APIKeys.get(.anthropic)
        let summaryProvider = BloodEngineProtocol.selectSummaryProvider(
            preferred: Settings.summaryProvider,
            override: ProcessInfo.processInfo.environment["TAPE_SUMMARY_PROVIDER"]
        )
        let sttModel = Settings.transcriptionModel
        let summaryModel = Settings.summaryModel

        guard let geminiKey else {
            markWaitingForKeys(message: summaryProvider == .anthropic
                ? "Add your Gemini and Anthropic API keys in Settings to get the recap."
                : "Add your Gemini API key in Settings to get the recap.")
            return
        }
        if summaryProvider == .anthropic && anthropicKey == nil {
            markWaitingForKeys(message: "Add your Anthropic API key in Settings, or switch Recap provider to Gemini.")
            return
        }

        running = true
        Task {
            await run(
                next,
                geminiKey: geminiKey,
                anthropicKey: anthropicKey,
                sttModel: sttModel,
                summaryProvider: summaryProvider,
                summaryModel: summaryModel,
                bloodEngine: bloodEngine
            )
            running = false
            runNext()
        }
    }

    private func markWaitingForKeys(message: String) {
        for item in library.items where item.status == .queued {
            library.update(item.id) {
                $0.status = .waitingForKeys
                $0.detail = message
            }
        }
    }

    private func run(
        _ item: RecordingItem,
        geminiKey: String,
        anthropicKey: String?,
        sttModel: String,
        summaryProvider: BloodEngineProtocol.SummaryProvider,
        summaryModel: String,
        bloodEngine: BloodEngine?
    ) async {
        let id = item.id
        let started = Date()
        do {
            var transcript = library.transcript(item)
            if transcript?.isEmpty != false {
                library.update(id) { $0.status = .transcribing; $0.detail = "Preparing the audio…" }
                let text: String
                if let bloodEngine {
                    log.notice("Transcribing \(id, privacy: .public) with Blood engine (\(sttModel, privacy: .public))")
                    text = try await bloodEngine.transcribe(
                        library.audioURL(item),
                        prompt: RecapPrompts.transcription,
                        model: sttModel,
                        geminiKey: geminiKey
                    ) { message in
                        Task { @MainActor in self.library.update(id) { $0.detail = message } }
                    }
                } else {
                    let gemini = Gemini(key: geminiKey)
                    text = try await gemini.transcribe(library.audioURL(item), prompt: RecapPrompts.transcription, model: sttModel) { message in
                        Task { @MainActor in self.library.update(id) { $0.detail = message } }
                    }
                }
                try text.write(to: library.transcriptURL(item), atomically: true, encoding: .utf8)
                transcript = text
                log.notice("Transcribed \(id, privacy: .public) in \(Int(Date().timeIntervalSince(started))) s (\(text.count) characters)")
            }
            library.update(id) { $0.status = .writing; $0.detail = "Writing the recap…" }
            let date = item.created.formatted(.dateTime.day().month(.wide).year().hour().minute())
            // A name given meanwhile is what the recording is called.
            let name = library.item(id)?.name
            let request = RecapPrompts.recapRequest(
                recording: name ?? item.id, named: name != nil, date: date, seconds: item.duration, app: item.app,
                transcriptFile: library.transcriptURL(item).lastPathComponent, transcript: transcript ?? "")
            // The topic times are kept beside the recap, so the .md is only the recap.
            let rawRecap: String
            if let bloodEngine {
                let summaryKey: String
                switch summaryProvider {
                case .anthropic:
                    guard let anthropicKey else {
                        throw BloodEngine.Failure(message: "Add your Anthropic API key in Settings, or switch Recap provider to Gemini.")
                    }
                    summaryKey = anthropicKey
                case .gemini:
                    summaryKey = geminiKey
                }
                log.notice("Summarizing \(id, privacy: .public) with Blood engine (\(summaryProvider.rawValue, privacy: .public) / \(summaryModel, privacy: .public))")
                rawRecap = try await bloodEngine.summarize(
                    system: RecapPrompts.recapSystem,
                    request: request,
                    provider: summaryProvider,
                    model: summaryModel,
                    apiKey: summaryKey
                ) { message in
                    Task { @MainActor in self.library.update(id) { $0.detail = message } }
                }
            } else {
                switch summaryProvider {
                case .gemini:
                    log.notice("Summarizing \(id, privacy: .public) with Gemini (\(summaryModel, privacy: .public))")
                    rawRecap = try await Gemini(key: geminiKey).recap(system: RecapPrompts.recapSystem, request: request, model: summaryModel)
                case .anthropic:
                    guard let anthropicKey else {
                        throw BloodEngine.Failure(message: "Add your Anthropic API key in Settings, or switch Recap provider to Gemini.")
                    }
                    rawRecap = try await Claude(key: anthropicKey).recap(system: RecapPrompts.recapSystem, request: request, model: summaryModel)
                }
            }
            let (reply, times) = RecapFormat.splitTopicTimes(rawRecap)
            let recap = RecapFormat.flattened(reply)
            try (recap + "\n").write(to: library.recapURL(item), atomically: true, encoding: .utf8)
            library.update(id) {
                $0.status = .ready
                $0.detail = nil
                $0.topicTimes = times.isEmpty ? nil : times
                $0.title = RecapFormat.title(of: recap)
                // Not named after the meeting (or by you): named after what it was about.
                if $0.name == nil, let title = $0.title, !Library.fileSafe(title).isEmpty { $0.name = Library.fileSafe(title) }
            }
            log.notice("Recap for \(id, privacy: .public) ready after \(Int(Date().timeIntervalSince(started))) s")
            let named = library.applyName(id)
            let title = library.item(named)?.displayTitle ?? "Your meeting"
            let topics = RecapDocument(recap).sections.filter { $0.number != nil }.count
            Toast.shared.show(.init(
                id: "recap", symbol: "doc.text", title: "Recap ready",
                message: topics > 0 ? "\(title) · \(topics) topic\(topics == 1 ? "" : "s")" : title,
                primary: .init(title: "Open") { MainWindow.shared.show(recording: named) },
                timeout: 10))
        } catch {
            log.error("Processing \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            library.update(id) {
                $0.status = .failed
                $0.detail = error.localizedDescription
            }
            library.applyName(id)
        }
    }
}
