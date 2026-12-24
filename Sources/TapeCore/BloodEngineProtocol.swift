import Foundation

/// Pure CLI protocol helpers for the Blood-powered `tape-engine` processing binary.
public enum BloodEngineProtocol {
    public enum SummaryProvider: String, Equatable, Sendable {
        case gemini
        case anthropic
    }

    public static let defaultTranscriptionModel = "gemini-4-helium"
    public static let defaultFallbackModel = "gemini-3.5-flash"
    public static let defaultGeminiSummaryModel = "gemini-4-helium"
    public static let defaultAnthropicSummaryModel = "claude-opus-5-5"
    public static let progressPrefix = "PROGRESS:"

    /// Extracts a user-facing progress message from a stderr line emitted by `tape-engine`.
    public static func parseProgressLine(_ line: String) -> String? {
        guard line.hasPrefix(progressPrefix) else { return nil }
        let msg = String(line.dropFirst(progressPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? nil : msg
    }

    /// Chooses the summary provider: honors an explicit override (`gemini` / `anthropic`),
    /// otherwise uses Anthropic when an Anthropic key is configured and Gemini otherwise.
    public static func selectSummaryProvider(
        hasAnthropicKey: Bool,
        override: String? = nil
    ) -> SummaryProvider {
        if let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            if raw == "gemini" { return .gemini }
            if raw == "anthropic" || raw == "claude" { return .anthropic }
        }
        return hasAnthropicKey ? .anthropic : .gemini
    }

    public static func transcribeArguments(
        audioPath: String,
        promptFilePath: String,
        outputPath: String,
        model: String = defaultTranscriptionModel,
        fallbackModel: String = defaultFallbackModel,
        thinkingLevel: String = "off",
        chunkSeconds: Int = 180
    ) -> [String] {
        [
            "transcribe",
            "--audio", audioPath,
            "--prompt-file", promptFilePath,
            "--output", outputPath,
            "--model", model,
            "--fallback-model", fallbackModel,
            "--thinking-level", thinkingLevel,
            "--chunk-seconds", String(chunkSeconds),
        ]
    }

    public static func summarizeArguments(
        systemFilePath: String,
        requestFilePath: String,
        outputPath: String,
        provider: SummaryProvider,
        model: String? = nil
    ) -> [String] {
        let resolvedModel = model ?? (provider == .anthropic ? defaultAnthropicSummaryModel : defaultGeminiSummaryModel)
        return [
            "summarize",
            "--system-file", systemFilePath,
            "--request-file", requestFilePath,
            "--output", outputPath,
            "--provider", provider.rawValue,
            "--model", resolvedModel,
        ]
    }
}
