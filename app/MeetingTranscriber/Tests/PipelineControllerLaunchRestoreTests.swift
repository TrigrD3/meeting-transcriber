@testable import MeetingTranscriber
import XCTest

/// Issue #51: after a relaunch the saved jobs are in the menu — including a
/// job parked for speaker names — without a watch start or an import, and
/// their runs wait for the first user action.
@MainActor
final class PipelineControllerLaunchRestoreTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineControllerLaunchRestoreTests")
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    private func makeSettings() throws -> AppSettings {
        let suite = "PipelineControllerLaunchRestoreTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        return try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
    }

    private func saveSnapshot(_ jobs: [PipelineJob]) throws {
        let data = try JSONEncoder().encode(jobs)
        try data.write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
    }

    private func makeSavedJob(state: JobState, mixPath: URL? = nil, error: String? = nil) -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: "Saved", appName: "File", mixPath: mixPath,
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = state
        job.error = error
        return job
    }

    /// A controller over the snapshot in `tmpDir`, activated with `engine`.
    private func makeLaunchedController(_ engine: MockEngine) throws -> PipelineController {
        let controller = try PipelineController(
            settings: makeSettings(),
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        controller.activate { engine }
        return controller
    }

    /// The reported bug: the menu showed "Idle" and nothing else. The saved
    /// jobs — a run interrupted by the quit and a failed import — are in the
    /// queue after the launch restore, and no engine call has run them.
    func testLaunchShowsSavedJobsWithoutResumingThem() throws {
        let interrupted = makeSavedJob(state: .waiting)
        let failed = makeSavedJob(state: .error, error: "Zero-byte wav")
        try saveSnapshot([interrupted, failed])
        let engine = MockEngine()
        let controller = try makeLaunchedController(engine)

        controller.restoreSavedJobsAtLaunch()

        XCTAssertNotNil(controller.queue.engine, "test premise: the launch restore builds the queue")
        XCTAssertEqual(Set(controller.queue.jobs.map(\.id)), [interrupted.id, failed.id])
        XCTAssertEqual(engine.transcribeCallCount, 0, "the saved jobs wait for a user action")
        XCTAssertFalse(controller.queue.isProcessing)
    }

    /// A job parked for speaker names is reachable after the relaunch: it is
    /// restored as pending, so the menu's "Name Speakers..." entry appears.
    func testLaunchRestoresAJobParkedForSpeakerNames() throws {
        var job = makeSavedJob(state: .speakerNamingPending)
        job.namingSlug = "saved_pending"
        let namingData = PipelineQueue.SpeakerNamingData(
            jobID: job.id, meetingTitle: "Saved", mapping: [:], speakingTimes: [:], embeddings: [:],
            audioPath: nil, segments: [], participants: [], isDualSource: false,
        )
        let settings = try makeSettings()
        try SpeakerNamingStore(outputDir: settings.effectiveOutputDir).save(namingData, slug: "saved_pending")
        try saveSnapshot([job])
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        let engine = MockEngine()
        controller.activate { engine }

        controller.restoreSavedJobsAtLaunch()

        XCTAssertEqual(controller.queue.pendingSpeakerNamingJobs.map(\.id), [job.id])
        XCTAssertEqual(engine.transcribeCallCount, 0)
    }

    /// A launch with nothing saved keeps today's behaviour: the queue stays
    /// unbuilt until a user action.
    func testLaunchWithoutSavedJobsLeavesTheQueueUnbuilt() throws {
        let controller = try makeLaunchedController(MockEngine())

        controller.restoreSavedJobsAtLaunch()

        XCTAssertNil(controller.queue.engine)
        XCTAssertTrue(controller.queue.jobs.isEmpty)
    }

    /// The deferred half of the intent: the first user action that reaches
    /// the queue runs the jobs the launch restore parked.
    func testSavedJobsResumeWhenAUserActionReachesTheQueue() async throws {
        let mix = tmpDir.appendingPathComponent("saved_meeting.wav")
        try FileManager.default.copyItem(at: fixtureURL(), to: mix)
        let job = makeSavedJob(state: .waiting, mixPath: mix)
        try saveSnapshot([job])
        let settings = try makeSettings()
        // Neither the diarizer nor an LLM: the run must end at the transcript.
        settings.diarize = false
        settings.protocolProvider = .none
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hallo")]
        controller.activate { engine }
        controller.restoreSavedJobsAtLaunch()
        XCTAssertEqual(engine.transcribeCallCount, 0, "test premise: the job waits at launch")

        // What an import or a notes retry does: the queue's own enqueue
        // trigger picks the parked job up.
        controller.queue.triggerProcessing()

        await waitFor { engine.transcribeCallCount > 0 }
        await waitFor { controller.queue.jobs.first { $0.id == job.id }?.state == .done }
        let state = controller.queue.jobs.first { $0.id == job.id }?.state
        XCTAssertEqual(state, .done)
    }

    /// A watch start does not otherwise reach the queue's processing: its own
    /// `rebuild()` is skipped while the launch restore's queue holds the
    /// saved jobs, and a watch that records nothing enqueues nothing. It
    /// resumes the parked jobs itself (issue #51).
    func testWatchStartResumesJobsTheLaunchRestoreParked() async throws {
        let mix = tmpDir.appendingPathComponent("watched_meeting.wav")
        try FileManager.default.copyItem(at: fixtureURL(), to: mix)
        let job = makeSavedJob(state: .waiting, mixPath: mix)
        try saveSnapshot([job])
        let engine = MockEngine()
        let controller = makeWatchingController(logDir: tmpDir, launchEngine: engine)
        addTeardownBlock { await controller.watchLoop?.stop() }

        controller.toggleWatching()

        await waitFor { engine.transcribeCallCount > 0 }
    }
}
