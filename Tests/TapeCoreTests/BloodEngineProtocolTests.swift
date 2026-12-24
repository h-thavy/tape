import XCTest
@testable import TapeCore

final class BloodEngineProtocolTests: XCTestCase {
    func testParseProgressLineExtractsMessages() {
        XCTAssertEqual(BloodEngineProtocol.parseProgressLine("PROGRESS:Preparing the audio…"), "Preparing the audio…")
        XCTAssertEqual(BloodEngineProtocol.parseProgressLine("PROGRESS:  Transcribing 4 parts in parallel…  "), "Transcribing 4 parts in parallel…")
        XCTAssertNil(BloodEngineProtocol.parseProgressLine("PROGRESS:   "))
        XCTAssertNil(BloodEngineProtocol.parseProgressLine("some diagnostic line"))
    }

    func testSelectSummaryProviderHonorsOverrideAndFallback() {
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(hasAnthropicKey: true), .anthropic)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(hasAnthropicKey: false), .gemini)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(hasAnthropicKey: true, override: "gemini"), .gemini)
        XCTAssertEqual(BloodEngineProtocol.selectSummaryProvider(hasAnthropicKey: false, override: "claude"), .anthropic)
    }

    func testTranscribeAndSummarizeArguments() {
        let tArgs = BloodEngineProtocol.transcribeArguments(
            audioPath: "/tmp/a.m4a",
            promptFilePath: "/tmp/p.txt",
            outputPath: "/tmp/out.txt"
        )
        XCTAssertEqual(tArgs.first, "transcribe")
        XCTAssertTrue(tArgs.contains("--model"))
        XCTAssertTrue(tArgs.contains("gemini-4-helium"))
        XCTAssertTrue(tArgs.contains("--fallback-model"))
        XCTAssertTrue(tArgs.contains("gemini-3.5-flash"))

        let sArgs = BloodEngineProtocol.summarizeArguments(
            systemFilePath: "/tmp/sys.txt",
            requestFilePath: "/tmp/req.txt",
            outputPath: "/tmp/recap.md",
            provider: .gemini
        )
        XCTAssertEqual(sArgs.first, "summarize")
        XCTAssertTrue(sArgs.contains("gemini"))
        XCTAssertTrue(sArgs.contains("gemini-4-helium"))
    }
}
