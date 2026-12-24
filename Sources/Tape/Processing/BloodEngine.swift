import Foundation
import TapeCore
import os

/// Runs the native Blood `tape-engine` binary for parallel VAD-chunked Gemini transcription
/// and Gemini/Claude meeting recaps, streaming `PROGRESS:` updates back to Tape's UI.
struct BloodEngine: Sendable {
    let executableURL: URL
    private let log = Logger(subsystem: "io.github.h-thavy.tape", category: "blood-engine")

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Locates the `tape-engine` executable unless `TAPE_ENGINE=swift` explicitly disables it.
    static func locate() -> BloodEngine? {
        let env = ProcessInfo.processInfo.environment
        if env["TAPE_ENGINE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "swift" {
            return nil
        }
        var candidates: [URL] = []
        if let override = env["TAPE_ENGINE_BIN"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(exeDir.appendingPathComponent("tape-engine"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("engine/tape-engine"))
        let home = FileManager.default.homeDirectoryForCurrentUser
        candidates.append(home.appendingPathComponent(".local/bin/tape-engine"))

        let fm = FileManager.default
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return BloodEngine(executableURL: url)
        }
        return nil
    }

    static var isAvailable: Bool { locate() != nil }

    func transcribe(
        _ audio: URL,
        prompt: String,
        model: String = BloodEngineProtocol.defaultTranscriptionModel,
        geminiKey: String,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let env = ProcessInfo.processInfo.environment
        let resolvedModel = env["TAPE_STT_MODEL"]?.nonEmpty ?? model
        let fallbackModel = env["TAPE_STT_FALLBACK_MODEL"]?.nonEmpty ?? BloodEngineProtocol.defaultFallbackModel
        let thinking = env["TAPE_STT_THINKING"]?.nonEmpty ?? "off"
        let chunkSecs = env["TAPE_CHUNK_SECONDS"].flatMap(Int.init) ?? 90

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tape-blood-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let promptURL = workDir.appendingPathComponent("prompt.txt")
        let outputURL = workDir.appendingPathComponent("transcript.txt")
        try prompt.write(to: promptURL, atomically: true, encoding: .utf8)

        let args = BloodEngineProtocol.transcribeArguments(
            audioPath: audio.path,
            promptFilePath: promptURL.path,
            outputPath: outputURL.path,
            model: resolvedModel,
            fallbackModel: fallbackModel,
            thinkingLevel: thinking,
            chunkSeconds: chunkSecs
        )

        var childEnv = ProcessInfo.processInfo.environment
        childEnv["GEMINI_API_KEY"] = geminiKey

        try await run(arguments: args, environment: childEnv, progress: progress)
        let text = try String(contentsOf: outputURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw Failure(message: "Blood engine produced an empty transcript.")
        }
        return text
    }

    func summarize(
        system: String,
        request: String,
        provider: BloodEngineProtocol.SummaryProvider,
        model: String? = nil,
        apiKey: String,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let env = ProcessInfo.processInfo.environment
        let envOverride: String? = switch provider {
        case .gemini: env["TAPE_SUMMARY_GEMINI_MODEL"]?.nonEmpty
        case .anthropic: env["TAPE_SUMMARY_CLAUDE_MODEL"]?.nonEmpty
        }
        let resolvedModel = envOverride ?? model

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tape-blood-sum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let systemURL = workDir.appendingPathComponent("system.txt")
        let requestURL = workDir.appendingPathComponent("request.txt")
        let outputURL = workDir.appendingPathComponent("recap.md")
        try system.write(to: systemURL, atomically: true, encoding: .utf8)
        try request.write(to: requestURL, atomically: true, encoding: .utf8)

        let args = BloodEngineProtocol.summarizeArguments(
            systemFilePath: systemURL.path,
            requestFilePath: requestURL.path,
            outputPath: outputURL.path,
            provider: provider,
            model: resolvedModel
        )

        var childEnv = ProcessInfo.processInfo.environment
        switch provider {
        case .gemini: childEnv["GEMINI_API_KEY"] = apiKey
        case .anthropic: childEnv["ANTHROPIC_API_KEY"] = apiKey
        }

        try await run(arguments: args, environment: childEnv, progress: progress)
        let recap = try String(contentsOf: outputURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recap.isEmpty else {
            throw Failure(message: "Blood engine produced an empty recap.")
        }
        return recap
    }

    private func run(
        arguments: [String],
        environment: [String: String],
        progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let exeURL = self.executableURL
        let logger = self.log
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = exeURL
                proc.arguments = arguments
                proc.environment = environment
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice

                let stderrPipe = Pipe()
                proc.standardError = stderrPipe

                let lock = NSLock()
                var stderrBuffer = Data()
                var errorLines: [String] = []

                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    lock.lock()
                    stderrBuffer.append(chunk)
                    while let nl = stderrBuffer.firstIndex(of: 0x0A) {
                        let lineData = stderrBuffer.subdata(in: 0..<nl)
                        stderrBuffer.removeSubrange(0...nl)
                        if let line = String(data: lineData, encoding: .utf8) {
                            if let msg = BloodEngineProtocol.parseProgressLine(line) {
                                progress(msg)
                            } else {
                                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { errorLines.append(trimmed) }
                            }
                        }
                    }
                    lock.unlock()
                }

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let tail = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    lock.lock()
                    if !tail.isEmpty { stderrBuffer.append(tail) }
                    if !stderrBuffer.isEmpty, let rem = String(data: stderrBuffer, encoding: .utf8) {
                        for line in rem.components(separatedBy: .newlines) {
                            if let msg = BloodEngineProtocol.parseProgressLine(line) {
                                progress(msg)
                            } else {
                                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { errorLines.append(trimmed) }
                            }
                        }
                    }
                    let finalErrors = errorLines
                    lock.unlock()

                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let detail = finalErrors.last ?? "tape-engine exited with status \(proc.terminationStatus)"
                        logger.error("tape-engine failed (\(proc.terminationStatus)): \(detail, privacy: .public)")
                        continuation.resume(throwing: Failure(message: detail))
                    }
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: Failure(message: "Could not start tape-engine: \(error.localizedDescription)"))
                }
            }
        }
    }
}

private extension String {
    var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
