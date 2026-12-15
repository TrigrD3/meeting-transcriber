@testable import MeetingTranscriber
import XCTest

/// Unit tests for the engine-switch paths of `PipelineController`: an engine
/// switch in Settings must reach the next recording, import and upload
/// (issue #38) without a restart and without a second watch start, whether it
/// arrives through `ensureQueue()`, through the deferred-rebuild observer or
/// while a job holds the queue — and the rebuilds must not disturb a live
/// recording's staging folder.
@MainActor
final class PipelineControllerEngineSwitchTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    /// Settings over a per-test `UserDefaults` suite, never `.standard`.
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "EngineSwitchTests")
        let suite = "EngineSwitchTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    /// A controller over this test's own settings and folders. `queue:` is the
    /// queue the controller starts with, injected through the environment so
    /// the controller never has a queue the test did not choose.
    private func makeController(
        queue: PipelineQueue? = nil,
        recoverStagedRecordings: (@MainActor (PipelineQueue) -> Void)? = nil,
    ) -> PipelineController {
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir, initialQueue: queue)
        environment.recoverStagedRecordings = recoverStagedRecordings
        return PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: environment,
        )
    }

    /// A provider that follows `settings.transcriptionEngine`, as the app's own
    /// does: the mock instances are what the switch is between.
    private func makeSettingsBackedController(
        whisper: MockEngine, parakeet: MockEngine, cohere: MockEngine = MockEngine(),
    ) -> PipelineController {
        let pc = makeController()
        pc.activate { [settings] in
            switch settings.transcriptionEngine {
            case .whisperKit: whisper
            case .parakeet: parakeet
            case .cohere: cohere
            }
        }
        return pc
    }

    /// For the deferred rebuild, which hangs off a single `Task { @MainActor }`
    /// hop: yield until the condition holds or the deadline passes.
    private func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
        }
    }

    /// An engine switch in Settings must reach the next import: an idle queue
    /// this controller built is rebuilt when the provider now names another
    /// engine, instead of waiting for the next watch start or restart (issue #38).
    func testEnsureQueueRebuildsABuiltQueueWhenTheProviderNamesAnotherEngine() {
        let pc = makeController()
        let first = MockEngine()
        let second = MockEngine()
        var active = first
        pc.activate { active }
        pc.ensureQueue()
        XCTAssertIdentical(pc.queue.engine as AnyObject, first, "premise: the import ran on the first engine")

        active = second
        pc.ensureQueue()

        XCTAssertIdentical(
            pc.queue.engine as AnyObject, second,
            "the queue kept the engine the setting had replaced",
        )
    }

    /// A queue the controller was given keeps its engine even when the provider
    /// names another: the injection is the test's, not the setting's to replace.
    func testEnsureQueueLeavesAGivenQueueAloneEvenWhenTheProviderNamesAnotherEngine() {
        let injected = PipelineQueue(
            engine: MockEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir,
            logDir: tmpDir,
        )
        let pc = makeController(queue: injected)
        pc.activate { MockEngine() }

        pc.ensureQueue()

        XCTAssertIdentical(
            pc.queue, injected,
            "ensureQueue replaced a queue the test injected",
        )
    }

    /// The engine-switch rebuild can arrive mid-recording (an import, an upload
    /// or Generate Notes during a live meeting), where the staging recovery
    /// would tell a live track that has been silent for half a minute for a
    /// crashed one. Only the engine-less build recovers, as the folder-change
    /// rebuild already did.
    func testAnEngineSwitchRebuildDoesNotRerunTheStagingRecovery() {
        var recoveries = 0
        let pc = makeController { _ in recoveries += 1 }
        var active = MockEngine()
        let switched = MockEngine()
        pc.activate { active }
        pc.ensureQueue()
        XCTAssertEqual(recoveries, 1, "premise: the first build recovered the staging folder")

        active = switched
        pc.ensureQueue()

        XCTAssertEqual(recoveries, 1, "the engine-switch rebuild ran the staging recovery again")
        XCTAssertIdentical(pc.queue.engine as AnyObject, switched, "premise: the queue was rebuilt")
    }

    /// A switch made while a meeting is being recorded reaches no `ensureQueue()`
    /// call of its own — the watch loop enqueues onto the queue it holds. The
    /// deferred-rebuild observer must replace the queue on the switch itself
    /// and announce it, so the loop (and the next auto-recorded meeting) follows.
    func testAnEngineSwitchRebuildsTheQueueWithoutAnEnqueue() async {
        let whisper = MockEngine()
        let parakeet = MockEngine()
        let pc = makeSettingsBackedController(whisper: whisper, parakeet: parakeet)
        pc.ensureQueue()
        XCTAssertIdentical(pc.queue.engine as AnyObject, whisper, "premise: the queue runs the first engine")
        weak let oldQueue = pc.queue
        var replacedWith: PipelineQueue?
        pc.onQueueReplaced = { replacedWith = $0 }

        settings.transcriptionEngine = .parakeet
        await settle { pc.queue !== oldQueue }

        XCTAssertIdentical(pc.queue.engine as AnyObject, parakeet, "the switch never rebuilt the queue")
        XCTAssertIdentical(replacedWith, pc.queue, "the holder of the old queue was not told")
        await settle { oldQueue == nil }
        XCTAssertNil(oldQueue, "the old queue went away")
    }

    /// An import during another job's run (or while a job is parked for naming)
    /// finds the queue unreplaceable; the switch must not be lost there. The
    /// observer re-checks when the queue goes idle and rebuilds then.
    func testAnEngineSwitchDuringABusyJobAppliesOnceTheQueueIsIdle() async {
        let whisper = MockEngine()
        let parakeet = MockEngine()
        let pc = makeSettingsBackedController(whisper: whisper, parakeet: parakeet)
        pc.ensureQueue()
        let busyQueue = pc.queue
        let jobID = busyQueue.insertJobForTesting(
            mixPath: tmpDir.appendingPathComponent("busy.wav"), state: .generatingProtocol,
        )

        settings.transcriptionEngine = .parakeet
        pc.ensureQueue()
        // Give the deferred rebuild its turn: it must skip while the job runs.
        for _ in 0 ..< 10 { await Task.yield() }
        XCTAssertIdentical(pc.queue, busyQueue, "the queue was replaced under an unfinished job")

        busyQueue.updateJobState(id: jobID, to: .done)
        await settle { pc.queue !== busyQueue }

        XCTAssertIdentical(pc.queue.engine as AnyObject, parakeet, "the deferred rebuild never happened")
    }

    /// Switching to and from Cohere Transcribe must rebuild the queue through
    /// the same observer path as WhisperKit and Parakeet.
    func testAnEngineSwitchToAndFromCohereRebuildsTheQueueWithoutAnEnqueue() async {
        let whisper = MockEngine()
        let parakeet = MockEngine()
        let cohere = MockEngine()
        let pc = makeSettingsBackedController(whisper: whisper, parakeet: parakeet, cohere: cohere)
        pc.ensureQueue()
        XCTAssertIdentical(pc.queue.engine as AnyObject, whisper, "premise: the queue runs WhisperKit")

        let beforeCohere = pc.queue
        settings.transcriptionEngine = .cohere
        await settle { pc.queue !== beforeCohere }
        XCTAssertIdentical(pc.queue.engine as AnyObject, cohere, "switching to Cohere never rebuilt the queue")

        let beforeParakeet = pc.queue
        settings.transcriptionEngine = .parakeet
        await settle { pc.queue !== beforeParakeet }
        XCTAssertIdentical(pc.queue.engine as AnyObject, parakeet, "switching from Cohere never rebuilt the queue")
    }
}
