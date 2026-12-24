import Foundation

/// Pure CLI protocol and model-selection helpers for the Blood-powered `tape-engine` processing binary.
public enum BloodEngineProtocol {
    public enum SummaryProvider: String, CaseIterable, Equatable, Sendable {
        case gemini
        case anthropic

        public var displayName: String {
            switch self {
            case .gemini: "Gemini"
            case .anthropic: "Claude (Anthropic)"
            }
        }
    }

    public static let defaultTranscriptionModel = "gemini-4-helium"
    public static let defaultFallbackModel = "gemini-3.5-flash"
    public static let defaultGeminiSummaryModel = "gemini-3.5-flash"
    public static let defaultAnthropicSummaryModel = "claude-opus-5-5"
    public static let progressPrefix = "PROGRESS:"

    public static let transcriptionModelPresets = [
        "gemini-4-helium",
        "gemini-3.5-transcribe",
        "gemini-3.8-flash",
        "gemini-3.5-flash",
    ]

    public static let geminiSummaryModelPresets = [
        "gemini-3.5-flash",
        "gemini-4-helium",
        "gemini-4-neon",
    ]

    public static let anthropicSummaryModelPresets = [
        "claude-opus-5-5",
    ]

    public static func defaultSummaryModel(for provider: SummaryProvider) -> String {
        switch provider {
        case .gemini: defaultGeminiSummaryModel
        case .anthropic: defaultAnthropicSummaryModel
        }
    }

    public static func normalizedModel(_ raw: String?, fallback: String) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Extracts a user-facing progress message from a stderr line emitted by `tape-engine`.
    public static func parseProgressLine(_ line: String) -> String? {
        guard line.hasPrefix(progressPrefix) else { return nil }
        let msg = String(line.dropFirst(progressPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? nil : msg
    }

    /// Chooses the summary provider: honors an explicit override (`gemini` / `anthropic`),
    /// otherwise uses the user's preferred provider (defaults to `.gemini` — no Anthropic key required).
    public static func selectSummaryProvider(
        preferred: SummaryProvider = .gemini,
        override: String? = nil
    ) -> SummaryProvider {
        if let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            if raw == "gemini" { return .gemini }
            if raw == "anthropic" || raw == "claude" { return .anthropic }
        }
        return preferred
    }

    public static func transcribeArguments(
        audioPath: String,
        promptFilePath: String,
        outputPath: String,
        model: String = defaultTranscriptionModel,
        fallbackModel: String = defaultFallbackModel,
        thinkingLevel: String = "off",
        chunkSeconds: Int = 90
    ) -> [String] {
        [
            "transcribe",
            "--audio", audioPath,
            "--prompt-file", promptFilePath,
            "--output", outputPath,
            "--model", normalizedModel(model, fallback: defaultTranscriptionModel),
            "--fallback-model", normalizedModel(fallbackModel, fallback: defaultFallbackModel),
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
        let resolvedModel = normalizedModel(model, fallback: defaultSummaryModel(for: provider))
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
