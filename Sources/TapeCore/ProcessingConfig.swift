import Foundation

/// Pure model-selection, provider-routing, chunk-planning, and response-parsing helpers for Tape's processing pipeline.
public enum ProcessingConfig {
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

    public enum ThinkingSetting: Equatable, Sendable {
        /// Transcription-only models reject `thinkingConfig`.
        case none
        /// Legacy Gemini 2.5 models that accept explicit token budgets (`thinkingBudget: 0`).
        case budget(Int)
        /// Gemini 3.x / 4.x / Helium models that take `thinkingLevel` (`"low"`, `"medium"`, `"high"`).
        case level(String)
    }

    public struct AudioSpan: Equatable, Sendable {
        public let start: Double
        public let length: Double

        public init(start: Double, length: Double) {
            self.start = start
            self.length = length
        }
    }

    public static let defaultTranscriptionModel = "gemini-helium"
    public static let defaultFallbackModel = "gemini-3.5-flash"
    public static let defaultGeminiSummaryModel = "gemini-helium"
    public static let defaultAnthropicSummaryModel = "claude-opus-5-5"

    public static let transcriptionModelPresets = [
        "gemini-helium",
        "gemini-3.8-flash",
        "gemini-3.5-flash",
        "gemini-3.5-transcribe",
    ]

    public static let geminiSummaryModelPresets = [
        "gemini-helium",
        "gemini-3.5-flash",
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

    /// Trims whitespace and strips an accidental leading `models/` resource prefix.
    public static func normalizedModel(_ raw: String?, fallback: String) -> String {
        var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.lowercased().hasPrefix("models/") {
            value = String(value.dropFirst("models/".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value.isEmpty ? fallback : value
    }

    /// Honors an explicit override (`gemini` / `anthropic` / `claude`), otherwise uses the user's preference.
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

    /// Selects the right `thinkingConfig` shape per Gemini model family:
    /// - transcription-only models take no `thinkingConfig`;
    /// - Gemini 2.5 models accept `thinkingBudget: 0`;
    /// - Gemini 3.x / 4.x / Helium / Neon and custom IDs default to `thinkingLevel: "low"` (Gemini 4+ deprecates
    ///   or rejects `thinkingBudget: 0`).
    public static func thinkingSetting(for model: String) -> ThinkingSetting {
        let lower = normalizedModel(model, fallback: "").lowercased()
        if lower.contains("transcribe") { return .none }
        if lower.hasPrefix("gemini-2.5") { return .budget(0) }
        return .level("low")
    }

    public static func thinkingConfigDictionary(for model: String) -> [String: Any]? {
        switch thinkingSetting(for: model) {
        case .none: nil
        case .budget(let tokens): ["thinkingBudget": tokens]
        case .level(let level): ["thinkingLevel": level]
        }
    }

    /// Claude 5 models (Opus, Sonnet, Fable) support adaptive thinking and 64k max output tokens.
    public static func supportsAdaptiveThinking(claudeModel: String) -> Bool {
        let lower = claudeModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("claude-opus-5")
            || lower.hasPrefix("claude-sonnet-5")
            || lower.hasPrefix("claude-fable-5")
    }

    /// Server-side refusal fallback (`fallbacks: "default"` + beta header) is supported on Claude Opus 5.
    public static func supportsServerSideFallback(claudeModel: String) -> Bool {
        let lower = claudeModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("claude-opus-5")
    }

    /// Splits `duration` seconds into parts of `partLength` seconds, keeping short recordings whole (up to
    /// `partLength * 1.2`) and folding tiny trailing slivers (`< minimumTail`) into the previous part so a
    /// 600.02 s file never produces a 0.02 s final part.
    public static func partSpans(
        duration: Double,
        partLength: Double = 300,
        minimumTail: Double = 30
    ) -> [AudioSpan] {
        guard duration > 0, partLength > 0 else { return [AudioSpan(start: 0, length: max(0, duration))] }
        guard duration > partLength * 1.2 else { return [AudioSpan(start: 0, length: duration)] }
        var spans: [AudioSpan] = []
        var start: Double = 0
        while start < duration {
            let remaining = duration - start
            if remaining <= partLength + minimumTail {
                spans.append(AudioSpan(start: start, length: remaining))
                break
            }
            spans.append(AudioSpan(start: start, length: partLength))
            start += partLength
        }
        return spans
    }
}

/// Pure parser for Gemini `generateContent` JSON replies.
public enum GeminiResponseParser {
    public enum Outcome: Equatable, Sendable {
        case ok(String)
        case truncated(reason: String, partial: String)
        case empty(reason: String)
        case invalidJSON
    }

    public static func parse(_ data: Data) -> Outcome {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .invalidJSON
        }
        let candidate = (json["candidates"] as? [[String: Any]])?.first
        let parts = ((candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let feedback = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String
        let finishReason = candidate?["finishReason"] as? String
        let reason = finishReason ?? feedback ?? "no reason given"

        guard !text.isEmpty else {
            return .empty(reason: reason)
        }
        if let finishReason, finishReason != "STOP" {
            return .truncated(reason: finishReason, partial: text)
        }
        return .ok(text)
    }
}

/// Pure stateful parser for Anthropic Messages API server-sent events (SSE).
/// Per Anthropic's server-side fallback docs, a mid-stream `fallback` block hands over seamlessly from the
/// text already streamed (nothing already received is withdrawn), with the target model at `block.to.model`.
public struct ClaudeSSEParser: Sendable {
    public enum FinishOutcome: Equatable, Sendable {
        case ok(text: String, model: String)
        case refusal
        case maxTokens
        case streamError(String)
        case incomplete(stopReason: String?)
        case empty
    }

    public private(set) var text = ""
    public private(set) var activeModel: String
    public private(set) var stopReason: String?
    public private(set) var finished = false
    public private(set) var errorMessage: String?
    private var textBlocks = Set<Int>()

    public init(initialModel: String) {
        self.activeModel = initialModel
    }

    public mutating func consume(line: String) {
        guard line.hasPrefix("data: "),
              let data = line.dropFirst(6).data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }

        switch type {
        case "message_start":
            if let name = (event["message"] as? [String: Any])?["model"] as? String {
                activeModel = name
            }
        case "content_block_start":
            let block = event["content_block"] as? [String: Any]
            let index = event["index"] as? Int ?? -1
            if block?["type"] as? String == "text" {
                textBlocks.insert(index)
            }
            if block?["type"] as? String == "fallback" {
                if let to = (block?["to"] as? [String: Any])?["model"] as? String {
                    activeModel = to
                } else if let legacy = block?["model"] as? String {
                    activeModel = legacy
                }
            }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            if let index = event["index"] as? Int, textBlocks.contains(index),
               delta?["type"] as? String == "text_delta",
               let piece = delta?["text"] as? String {
                text += piece
            }
        case "message_delta":
            if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String {
                stopReason = reason
            }
        case "message_stop":
            finished = true
        case "error":
            errorMessage = ((event["error"] as? [String: Any])?["message"] as? String) ?? "unknown"
        default:
            break
        }
    }

    public func finalize() -> FinishOutcome {
        if let errorMessage { return .streamError(errorMessage) }
        switch stopReason {
        case "refusal":
            return .refusal
        case "max_tokens":
            return .maxTokens
        default:
            guard finished, stopReason == "end_turn" else {
                return .incomplete(stopReason: stopReason)
            }
            let recap = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !recap.isEmpty else { return .empty }
            return .ok(text: recap, model: activeModel)
        }
    }
}
