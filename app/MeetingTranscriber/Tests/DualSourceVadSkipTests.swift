import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// Issue #46, the dual-source half of #43: with VAD on, a track VAD finds no
/// speech in must never reach the ASR — it would invent lines out of the
/// silence — while the raw tracks, the viability verdict and the timeline stay
/// exactly as they were. VAD off keeps transcribing every track.
@MainActor
final class DualSourceVadSkipTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "dualvadsilence")
    }

    private func silenceTrack(_ name: String) throws -> URL {
        let url = tmpDir.appendingPathComponent(name)
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.0, count: 5 * AudioConstants.targetSampleRate),
            sampleRate: AudioConstants.targetSampleRate,
            url: url,
        )
        return url
    }

    /// A VAD that fails on every file: the per-track check must fail open
    /// (#46 review), so the engine still sees the track.
    private final class ThrowingVAD: BatchVADing {
        func detectSpeech(samples _: [Float]) throws -> VadSegmentMap {
            throw NSError(domain: "ThrowingVAD", code: 1, userInfo: [NSLocalizedDescriptionKey: "VAD failed"])
        }
    }

    private func run(
        _ job: PipelineJob, engine: MockEngine, vadEnabled: Bool,
        vad: (any BatchVADing)? = nil,
    ) async -> (job: PipelineJob?, transcript: String?) {
        let queue = PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            diarizeEnabled: false,
            echoDedupEnabled: false,
            vadConfig: vadEnabled ? VADConfig(threshold: 0.5) : nil,
        )
        if let vad { queue.vad = vad }
        queue.enqueue(job)
        await queue.processNext()
        let finished = queue.job(withID: job.id)
        let transcript = finished?.transcriptPath.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return (finished, transcript)
    }

    func testSilentTrackIsNotHandedToTheEngine() async throws {
        let engine = MockEngine()
        engine.segmentsByPathSuffix = [
            "app_16k.wav": [TimestampedSegment(start: 0, end: 5, text: "app speech")],
            "mic_16k.wav": [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")],
        ]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Meeting", mixPath: nil,
            appPath: fixtureURL(), micPath: silenceTrack("mic.wav"), micDelay: 0,
        )

        let result = await run(job, engine: engine, vadEnabled: true)
        let transcript = try XCTUnwrap(result.transcript)

        XCTAssertEqual(engine.transcribeCallCount, 1, "only the speech-bearing track may reach the ASR")
        XCTAssertEqual(result.job?.state, .done, result.job?.error ?? "")
        XCTAssertTrue(transcript.contains("app speech"))
        XCTAssertFalse(transcript.contains("Vielen Dank."), "the silent track must not hallucinate")
    }

    func testBothTracksSilentEndsInAnEmptyTranscript() async throws {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Meeting", mixPath: nil,
            appPath: silenceTrack("app.wav"), micPath: silenceTrack("mic.wav"), micDelay: 0,
        )

        let result = await run(job, engine: engine, vadEnabled: true)

        XCTAssertEqual(engine.transcribeCallCount, 0, "neither track of a silent recording may reach the ASR")
        XCTAssertEqual(result.job?.state, .error)
        XCTAssertEqual(result.job?.error, "Empty transcript")
        XCTAssertNil(result.job?.transcriptPath)
    }

    func testVadFailureFailsOpenAndTheTrackIsTranscribed() async throws {
        let engine = MockEngine()
        engine.segmentsByPathSuffix = [
            "app_16k.wav": [TimestampedSegment(start: 0, end: 5, text: "app speech")],
            "mic_16k.wav": [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")],
        ]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Meeting", mixPath: nil,
            appPath: fixtureURL(), micPath: silenceTrack("mic.wav"), micDelay: 0,
        )

        let result = await run(job, engine: engine, vadEnabled: true, vad: ThrowingVAD())

        XCTAssertEqual(engine.transcribeCallCount, 2, "a failed VAD must not skip the engine")
        XCTAssertEqual(result.job?.state, .done, result.job?.error ?? "")
    }

    func testNeitherPathKeepsTheEngineRefusalVisible() async throws {
        let engine = MockEngine()
        engine.minimumAudioFrames = 100_000 // both 5 s tracks fall under the floor
        engine.shouldThrow = true
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Meeting", mixPath: nil,
            appPath: silenceTrack("app.wav"), micPath: silenceTrack("mic.wav"), micDelay: 0,
        )

        let result = await run(job, engine: engine, vadEnabled: true)

        XCTAssertEqual(engine.transcribeCallCount, 1, "the engine must see the near-empty track and refuse it")
        XCTAssertEqual(result.job?.error?.contains("Mock transcription error"), true, result.job?.error ?? "")
    }

    func testVadOffStillTranscribesSilentTracks() async throws {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Meeting", mixPath: nil,
            appPath: silenceTrack("app.wav"), micPath: silenceTrack("mic.wav"), micDelay: 0,
        )

        let result = await run(job, engine: engine, vadEnabled: false)

        XCTAssertEqual(engine.transcribeCallCount, 2, "VAD off must keep transcribing every track")
        XCTAssertEqual(result.job?.state, .done, result.job?.error ?? "")
    }
}
