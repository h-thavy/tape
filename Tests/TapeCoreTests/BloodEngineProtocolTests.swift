import XCTest
@testable import TapeCore

final class BloodEngineProtocolTests: XCTestCase {
    func testParseProgressLineExtractsMessages() {
        XCTAssertEqual(BloodEngineProtocol.parseProgressLine("PROGRESS:Preparing the audio…"), "Preparing the audio…")
        XCTAssertEqual(BloodEngineProtocol.parseProgressLine("PROGRESS:  Transcribing 4 parts in parallel…  "), "Transcribing 4 parts in parallel…")
        XCTAssertNil(BloodEngineProtocol.parseProgressLine("PROGRESS:   "))
        XCTAssertNil(BloodEngineProtocol.parseProgressLine("some diagnostic line"))
    }

    func testSelectSummaryProviderDefaultsToGeminiAndHonorsOverride() {
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(), .gemini)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(preferred: .anthropic), .anthropic)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(preferred: .anthropic, override: "gemini"), .gemini)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(preferred: .gemini, override: "claude"), .anthropic)
    }

    func testNormalizedModelFallsBackOnBlank() {
        XCTAssertEqual(BloodEngineProtocol.normalizedModel("  gemini-4-neon  ", fallback: "gemini-3.5-flash"), "gemini-4-neon")
        XCTAssertEqual(BloodEngineProtocol.normalizedModel("   ", fallback: "gemini-4-helium"), "gemini-4-helium")
        XCTAssertEqual(BloodEngineProtocol.normalizedModel(nil, fallback: "gemini-4-helium"), "gemini-4-helium")
    }

    func testTranscribeAndSummarizeArguments() {
        let tArgs = BloodEngineProtocol.transcribeArguments(
            audioPath: "/tmp/a.m4a",
            promptFilePath: "/tmp/p.txt",
            outputPath: "/tmp/out.txt"
        )
        XCTAssertEqual(tArgs.first, "transcribe")
        XCTAssertTrue(tArgs.contains("gemini-4-helium"))
        XCTAssertTrue(tArgs.contains("gemini-3.5-flash"))
        XCTAssertTrue(tArgs.contains("90"))

        let sArgs = BloodEngineProtocol.summarizeArguments(
            systemFilePath: "/tmp/sys.txt",
            requestFilePath: "/tmp/req.txt",
            outputPath: "/tmp/recap.md",
            provider: .gemini
        )
        XCTAssertEqual(sArgs.first, "summarize")
        XCTAssertTrue(sArgs.contains("gemini"))
        XCTAssertTrue(sArgs.contains("gemini-3.5-flash"))

        let customArgs = BloodEngineProtocol.summarizeArguments(
            systemFilePath: "/tmp/sys.txt",
            requestFilePath: "/tmp/req.txt",
            outputPath: "/tmp/recap.md",
            provider: .gemini,
            model: "gemini-4-helium"
        )
        XCTAssertTrue(customArgs.contains("gemini-4-helium"))
    }
}
