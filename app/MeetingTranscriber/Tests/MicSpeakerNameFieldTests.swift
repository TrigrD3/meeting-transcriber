@testable import MeetingTranscriber
import ViewInspector
import XCTest

/// Issue #45: the grouped Form drew the Mic Speaker Name TextField's title
/// "Me" as a stray row label beside the saved name; the name now rides as a
/// prompt that only shows inside the empty field.
@MainActor
final class MicSpeakerNameFieldTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var testSuiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        testSuiteName = "MicSpeakerNameFieldTests-\(getpid())-\(UUID().uuidString)"
        guard let suite = DefaultsSuite.open(testSuiteName) else {
            XCTFail("Could not create test UserDefaults suite")
            return
        }
        defaults = suite
    }

    override func tearDown() async throws {
        if let testSuiteName { DefaultsSuite.remove(testSuiteName) }
        defaults = nil
        testSuiteName = nil
        try await super.tearDown()
    }

    func testMicNameFieldCarriesTheNameAsAPromptNotALabel() throws {
        let settings = AppSettings(defaults: defaults)
        settings.noMic = false
        let view = SpeakersSettingsView(
            settings: settings,
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
            enrollmentDiarizerFactory: nil,
            namingDialogActive: false,
            pipelineBusy: false,
        )
        let body = try view.inspect()
        let field = try body.find(ViewType.TextField.self) { try $0.accessibilityIdentifier() == A11yID.micNameField }
        XCTAssertEqual(try field.labelView().text().string(), "", "the title must not draw a stray row label")
        XCTAssertEqual(try field.prompt().string(), "Me")
        XCTAssertEqual(try field.accessibilityLabel().string(), "Mic Speaker Name")
    }
}
