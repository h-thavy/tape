import AppKit
import TapeCore
import os

/// Turns each finished recording into a transcript (Gemini) and a recap (Gemini by default, or Claude when
/// chosen in Settings), one recording at a time. The transcript is kept, so a failed recap is retried without
/// transcribing again; in-progress transcription checkpoints are cleaned up once the full transcript is saved.
@MainActor
final class Processor {
    static let shared = Processor()

    private var running = false
    private let log = Logger(subsystem: "io.github.h-thavy.tape", category: "processor")

    private var library: Library { Library.shared }

    /// Queues a recording (or makes the recap again).
    func process(_ id: String, again: Bool = false) {
        guard let item = library.item(id), !item.isWorking else { return }
        if again {
            try? FileManager.default.removeItem(at: library.recapURL(item))
        }
        library.update(id) {
            $0.status = .queued
            $0.detail = nil
        }
        runNext()
    }

    /// Runs whatever is waiting: after launch, and when the API keys or recap provider are saved.
    func resume() {
        for item in library.items where item.status == .waitingForKeys {
            library.update(item.id) { $0.status = .queued }
        }
        runNext()
    }

    private func runNext() {
        guard !running, let next = library.items.reversed().first(where: { $0.status == .queued }) else { return }
        let geminiKey = APIKeys.get(.gemini)
        let anthropicKey = APIKeys.get(.anthropic)
        let summaryProvider = ProcessingConfig.selectSummaryProvider(
            preferred: Settings.summaryProvider,
            override: ProcessInfo.processInfo.environment["TAPE_SUMMARY_PROVIDER"]
        )
        let sttModel = Settings.transcriptionModel
        let summaryModel = Settings.summaryModel(for: summaryProvider)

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
                gemini: Gemini(key: geminiKey),
                claude: anthropicKey.map { Claude(key: $0) },
                sttModel: sttModel,
                summaryProvider: summaryProvider,
                summaryModel: summaryModel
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
        gemini: Gemini,
        claude: Claude?,
        sttModel: String,
        summaryProvider: ProcessingConfig.SummaryProvider,
        summaryModel: String
    ) async {
        let id = item.id
        let started = Date()
        do {
            var transcript = library.transcript(item)
            if transcript?.isEmpty != false {
                library.update(id) { $0.status = .transcribing; $0.detail = "Preparing the audio…" }
                let checkpoint = library.checkpointURL(for: item.id)
                let text = try await gemini.transcribe(
                    library.audioURL(item),
                    prompt: RecapPrompts.transcription,
                    model: sttModel,
                    checkpoint: checkpoint,
                    preparedDuration: { seconds in
                        self.library.update(id) { $0.duration = seconds }
                    }
                ) { message in
                    Task { @MainActor in self.library.update(id) { $0.detail = message } }
                }
                try text.write(to: library.transcriptURL(item), atomically: true, encoding: .utf8)
                library.removeCheckpoints(for: id)
                transcript = text
                log.notice("Transcribed \(id, privacy: .public) with \(sttModel, privacy: .public) in \(Int(Date().timeIntervalSince(started))) s (\(text.count) characters)")
            }
            library.update(id) { $0.status = .writing; $0.detail = "Writing the recap…" }
            let date = item.created.formatted(.dateTime.day().month(.wide).year().hour().minute())
            // A name given meanwhile is what the recording is called.
            let name = library.item(id)?.name
            let duration = library.item(id)?.duration ?? item.duration
            let request = RecapPrompts.recapRequest(
                recording: name ?? item.id, named: name != nil, date: date, seconds: duration, app: item.app,
                transcriptFile: library.transcriptURL(item).lastPathComponent, transcript: transcript ?? "")
            let rawRecap: String
            switch summaryProvider {
            case .gemini:
                log.notice("Summarizing \(id, privacy: .public) with Gemini (\(summaryModel, privacy: .public))")
                rawRecap = try await gemini.recap(system: RecapPrompts.recapSystem, request: request, model: summaryModel)
            case .anthropic:
                guard let claude else {
                    throw Claude.Failure(message: "Add your Anthropic API key in Settings, or switch Recap provider to Gemini.")
                }
                log.notice("Summarizing \(id, privacy: .public) with Claude (\(summaryModel, privacy: .public))")
                rawRecap = try await claude.recap(system: RecapPrompts.recapSystem, request: request, model: summaryModel)
            }
            // The topic times are kept beside the recap, so the .md is only the recap.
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
