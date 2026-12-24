import Foundation
import TapeCore
import os

/// Writes the recap with Claude over the Messages API (raw HTTP: there's no Swift SDK). Streamed, as a long
/// transcript and a thorough recap take a while; adaptive thinking at high effort on Claude 5 models and
/// automatic server-side fallback on Claude Opus 5.
struct Claude {
    static let model = ProcessingConfig.defaultAnthropicSummaryModel
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    let key: String
    private let endpoint: URL
    private let session: URLSession
    private let log = Logger(subsystem: "io.github.h-thavy.tape", category: "claude")

    init(key: String, endpoint: URL = Self.endpoint, session: URLSession = .shared) {
        self.key = key
        self.endpoint = endpoint
        self.session = session
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func recap(system: String, request text: String, model: String = Claude.model) async throws -> String {
        let resolvedModel = ProcessingConfig.normalizedModel(model, fallback: Self.model)
        let adaptiveThinking = ProcessingConfig.supportsAdaptiveThinking(claudeModel: resolvedModel)
        let serverFallback = ProcessingConfig.supportsServerSideFallback(claudeModel: resolvedModel)
        var body: [String: Any] = [
            "model": resolvedModel,
            "max_tokens": adaptiveThinking ? 64_000 : 16_384,
            "stream": true,
            "system": system,
            "messages": [["role": "user", "content": text]],
        ]
        if adaptiveThinking {
            body["thinking"] = ["type": "adaptive"]
            body["output_config"] = ["effort": "high"]
        }
        if serverFallback {
            body["fallbacks"] = "default"
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if serverFallback {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "No reply from Claude.") }
        guard http.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            throw Self.failure(status: http.statusCode, body: data)
        }

        var parser = ClaudeSSEParser(initialModel: resolvedModel)
        for try await line in bytes.lines {
            parser.consume(line: line)
        }
        log.notice("Recap from \(parser.activeModel, privacy: .public), stop reason \(parser.stopReason ?? "-", privacy: .public), \(parser.text.count) characters")
        switch parser.finalize() {
        case .ok(let recap, _):
            return recap
        case .streamError(let message):
            throw Failure(message: "Claude stopped with an error: \(message)")
        case .refusal:
            throw Failure(message: "Claude declined to write this recap.")
        case .maxTokens:
            throw Failure(message: "Claude cut the recap short. Your transcript is saved; try again.")
        case .incomplete:
            throw Failure(message: "Claude did not finish the recap. Your transcript is saved; try again.")
        case .empty:
            throw Failure(message: "Claude's reply was empty.")
        }
    }

    private static func failure(status: Int, body: Data) -> Failure {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let message = error?["message"] as? String ?? "unknown"
        switch status {
        case 401, 403: return Failure(message: "Anthropic didn't accept the API key. Check it in Settings.")
        case 429: return Failure(message: "Anthropic's rate limit was reached. Try again in a minute.")
        case 529: return Failure(message: "Claude is overloaded right now. Try again in a few minutes.")
        default: return Failure(message: "Claude error \(status): \(message)")
        }
    }
}
