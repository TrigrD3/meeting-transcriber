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

        // The import path: `enqueueFiles` goes through `ensureQueue()`, which
        // is a no-op on the restored queue, and the enqueue's own trigger
        // picks the parked job up.
        controller.enqueueFiles([mix])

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
        // `waitFor` returns at its timeout without failing, so the assertion
        // is the test: without the trigger in `startWatching()` it goes red.
        XCTAssertGreaterThan(engine.transcribeCallCount, 0)
    }

    /// The stale-name acceptance is part of the resumption, not of the
    /// launch: a naming job past its timeout is not auto-resolved while the
    /// app starts, and the first trigger that reaches the queue runs it.
    func testStaleNamingJobIsAcceptedByTheFirstUserActionNotTheLaunch() async throws {
        var job = makeSavedJob(state: .speakerNamingPending)
        job.namingSlug = "stale_pending"
        job.namingStartedAt = Date().addingTimeInterval(-2 * StaleNamingTimeout.oneDayInterval)
        let namingData = PipelineQueue.SpeakerNamingData(
            jobID: job.id, meetingTitle: "Saved", mapping: [:], speakingTimes: [:], embeddings: [:],
            audioPath: nil, segments: [], participants: [], isDualSource: false,
        )
        let settings = try makeSettings()
        // No protocol generator: the accepted auto-names end the job at done.
        settings.protocolProvider = .none
        try SpeakerNamingStore(outputDir: settings.effectiveOutputDir).save(namingData, slug: "stale_pending")
        try saveSnapshot([job])
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        controller.activate { MockEngine() }

        controller.restoreSavedJobsAtLaunch()

        XCTAssertEqual(
            controller.queue.jobs.first?.state, .speakerNamingPending,
            "the launch starts no notes call for the stale job",
        )

        controller.queue.triggerProcessing()

        await waitFor { controller.queue.jobs.first?.state == .done }
        XCTAssertEqual(controller.queue.jobs.first?.state, .done)
    }

    /// The staging recovery the launch restore skipped (crash re-mix, header
    /// repair, orphan scan) waits for the first watch start: after the
    /// restore, `ensureQueue()` no-ops on the built queue and the watch
    /// start's rebuild is skipped while the saved job waits, so nothing else
    /// would ever reach it.
    func testFirstWatchStartAfterLaunchRestoreRunsTheDeferredStagingRecovery() throws {
        let mix = tmpDir.appendingPathComponent("parked_meeting.wav")
        try FileManager.default.copyItem(at: fixtureURL(), to: mix)
        try saveSnapshot([makeSavedJob(state: .waiting, mixPath: mix)])
        let settings = try makeSettings()
        settings.diarize = false
        settings.protocolProvider = .none
        var recoveries = 0
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir)
        environment.recoverStagedRecordings = { _ in recoveries += 1 }
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: environment,
        )
        let engine = MockEngine()
        controller.activate { engine }

        controller.restoreSavedJobsAtLaunch()
        XCTAssertEqual(recoveries, 0, "the launch restore recovers no staging")

        controller.startWatching()

        XCTAssertEqual(recoveries, 1, "the first watch start runs the recovery the restore deferred")
    }

    /// The visibility-only restore must not rewrite the file: a job saved in
    /// its notes step is reset to `.waiting` in memory for the menu, but the
    /// disk keeps `.generatingProtocol`, so a quit straight after the launch
    /// does not turn the protocol-only resume into a full run. A second
    /// controller over the same folder still reads the interrupted state.
    func testVisibilityRestoreLeavesTheSavedStateOnDisk() async throws {
        var job = makeSavedJob(state: .generatingProtocol)
        job.namingSlug = "in_notes"
        // A finished transcript beside the job: with the state on disk read
        // as `.generatingProtocol`, the resume policy answers
        // `.resumeProtocolOnly`; a `.waiting` on disk would leave no marking.
        let transcript = tmpDir.appendingPathComponent("saved.md")
        try "draft".write(to: transcript, atomically: true, encoding: .utf8)
        job.transcriptPath = transcript
        try saveSnapshot([job])
        let first = try makeLaunchedController(MockEngine())

        first.restoreSavedJobsAtLaunch()

        XCTAssertEqual(first.queue.jobs.first?.state, .waiting, "the menu reset still happens")
        // The writes are asynchronous: without the flush a queued write could
        // pass the disk check below on its own.
        await first.awaitSnapshotFlushes()
        let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: tmpDir))
        XCTAssertEqual(onDisk.first?.state, .generatingProtocol, "the file keeps the state the quit wrote")

        let second = try makeLaunchedController(MockEngine())
        second.restoreSavedJobsAtLaunch()

        XCTAssertEqual(second.queue.protocolResumeDispositions[job.id], .resumeProtocolOnly)
    }

    /// A snapshot that holds only plain finished jobs builds the queue too:
    /// the restore drops them, so the launch shows an empty queue and the
    /// file is left for the next real save. "Unbuilt until a user action" is
    /// the no-snapshot case above, not this one.
    func testLaunchWithOnlyFinishedJobsBuildsAnEmptyQueue() throws {
        try saveSnapshot([makeSavedJob(state: .done)])
        let controller = try makeLaunchedController(MockEngine())

        controller.restoreSavedJobsAtLaunch()

        XCTAssertNotNil(controller.queue.engine)
        XCTAssertTrue(controller.queue.jobs.isEmpty)
    }

    /// The marking survives any save until the user resumes: what the menu's
    /// Dismiss does to another job — and what the completed-job removal timer
    /// ends in — saves the snapshot with no user action on the parked job, and
    /// the file must still say `.generatingProtocol` afterwards, so the next
    /// launch reads the protocol-only resume instead of a full run (the reset
    /// to `.waiting` is the menu's reading and must not reach the disk).
    func testParkedJobsSavedStateSurvivesAnySaveUntilTheUserResumesIt() async throws {
        var interrupted = makeSavedJob(state: .generatingProtocol)
        interrupted.namingSlug = "in_notes"
        let transcript = tmpDir.appendingPathComponent("parked.md")
        try "draft".write(to: transcript, atomically: true, encoding: .utf8)
        interrupted.transcriptPath = transcript
        let failed = makeSavedJob(state: .error, error: "Zero-byte wav")
        try saveSnapshot([interrupted, failed])
        let first = try makeLaunchedController(MockEngine())

        first.restoreSavedJobsAtLaunch()

        first.queue.removeJob(id: failed.id)
        await first.awaitSnapshotFlushes()
        let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: tmpDir))
        XCTAssertEqual(
            onDisk.first { $0.id == interrupted.id }?.state, .generatingProtocol,
            "the save writes the parked job's saved state, not the menu's reset",
        )

        let second = try makeLaunchedController(MockEngine())
        second.restoreSavedJobsAtLaunch()

        XCTAssertEqual(second.queue.protocolResumeDispositions[interrupted.id], .resumeProtocolOnly)
    }

    /// The restore's own transitions stay in memory: a naming job whose naming
    /// data is gone is marked `.done` through the normal transition, which
    /// saves — the held span keeps the file at the state the quit wrote. Pins
    /// `suppressesSnapshotWrites`: forcing it false rewrites the file and this
    /// goes red.
    func testVisibilityRestoreHoldsBackItsOwnTransitions() async throws {
        var job = makeSavedJob(state: .speakerNamingPending)
        job.namingSlug = "lost_data"
        try saveSnapshot([job])
        let controller = try makeLaunchedController(MockEngine())

        controller.restoreSavedJobsAtLaunch()

        XCTAssertEqual(controller.queue.jobs.first?.state, .done, "the transition still happens in memory")
        await controller.awaitSnapshotFlushes()
        let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: tmpDir))
        XCTAssertEqual(onDisk.first?.state, .speakerNamingPending)
    }

    /// The deferred staging recovery also runs for the paths that keep the
    /// restored queue through `ensureQueue()`: an import reaches
    /// `ensureQueue()` with the queue already wired, and before this ran there
    /// the recovery only ever ran at a watch start.
    func testFirstImportAfterLaunchRestoreRunsTheDeferredStagingRecovery() throws {
        let mix = tmpDir.appendingPathComponent("imported_meeting.wav")
        try FileManager.default.copyItem(at: fixtureURL(), to: mix)
        try saveSnapshot([makeSavedJob(state: .waiting, mixPath: mix)])
        let settings = try makeSettings()
        settings.diarize = false
        settings.protocolProvider = .none
        var recoveries = 0
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir)
        environment.recoverStagedRecordings = { _ in recoveries += 1 }
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: environment,
        )
        controller.activate { MockEngine() }

        controller.restoreSavedJobsAtLaunch()
        XCTAssertEqual(recoveries, 0, "the launch restore recovers no staging")

        controller.enqueueFiles([mix])
        XCTAssertEqual(recoveries, 1, "the first import runs the recovery the restore deferred")

        controller.enqueueFiles([mix])
        XCTAssertEqual(recoveries, 1, "and only once")
    }
}
