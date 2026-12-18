import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// Issue #43: with VAD on, a file VAD finds no speech in must not reach the
/// ASR — the engine invents lines ("Vielen Dank.") out of silence alone. The
/// job must end in the existing "Empty transcript" outcome, while VAD-off
/// files keep transcribing exactly as before.
@MainActor
final class VadSilencePipelineTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "vadsilence")
    }

    private func silenceTrack() throws -> URL {
        let url = tmpDir.appendingPathComponent("silence.wav")
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.0, count: 5 * AudioConstants.targetSampleRate),
            sampleRate: AudioConstants.targetSampleRate,
            url: url,
        )
        return url
    }

    private func run(_ job: PipelineJob, engine: MockEngine, vadEnabled: Bool) async -> PipelineJob? {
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
        queue.enqueue(job)
        await queue.processNext()
        return queue.job(withID: job.id)
    }

    func testVadSilenceSkipsTheEngineAndEndsInAnEmptyTranscript() async throws {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Microphone", mixPath: silenceTrack(),
            appPath: nil, micPath: nil, micDelay: 0,
        )

        let finished = await run(job, engine: engine, vadEnabled: true)

        XCTAssertEqual(engine.transcribeCallCount, 0, "the ASR must not see the silent mix")
        XCTAssertEqual(finished?.state, .error)
        XCTAssertEqual(finished?.error, "Empty transcript")
        XCTAssertNil(finished?.transcriptPath)
    }

    func testVadOffStillTranscribesASilentFile() async throws {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Vielen Dank.")]
        let job = try PipelineJob(
            meetingTitle: "m", appName: "Microphone", mixPath: silenceTrack(),
            appPath: nil, micPath: nil, micDelay: 0,
        )

        let finished = await run(job, engine: engine, vadEnabled: false)

        XCTAssertEqual(engine.transcribeCallCount, 1, "VAD off must keep transcribing the full mix")
        XCTAssertEqual(finished?.state, .done, finished?.error ?? "")
    }

    func testVadOnWithSpeechStillTranscribes() async {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "gesprochen")]
        let job = PipelineJob(
            meetingTitle: "m", appName: "File", mixPath: fixtureURL(),
            appPath: nil, micPath: nil, micDelay: 0,
        )

        let finished = await run(job, engine: engine, vadEnabled: true)

        XCTAssertEqual(engine.transcribeCallCount, 1, "the trim of a speech file must still reach the ASR")
        XCTAssertEqual(finished?.state, .done, finished?.error ?? "")
    }
}
