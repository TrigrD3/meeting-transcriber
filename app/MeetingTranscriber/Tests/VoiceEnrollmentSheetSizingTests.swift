import AppKit
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// The sheet opens at the 420 pt floor for the file picker and kept it for
/// the naming stage, whose taller content then overflowed the sheet at both
/// edges (issue #52). The floor must track the stage: the naming stage gets
/// chrome + the speaker list, capped at the room below the sheet's own top
/// edge on its window's screen so Skip/Confirm stay on a short screen;
/// every other stage keeps the original floor (#52).
@MainActor
final class VoiceEnrollmentSheetSizingTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "VoiceEnrollmentSheetSizingTests")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    private func makeView(
        initialStage: VoiceEnrollmentView.Stage = .pickFile,
    ) -> VoiceEnrollmentView {
        VoiceEnrollmentView(
            matcher: SpeakerMatcher(dbPath: tmpDir.appendingPathComponent("speakers.json")),
            diarizerFactory: { MockDiarization() },
            onClose: {},
            initialStage: initialStage,
        )
    }

    /// A naming payload whose list draws `rowCount` rows while its segments
    /// carry `speakerCount` distinct speakers; the two differ in
    /// `testFloorCountsListRowsNotSegmentSpeakers`.
    private func namingPayload(
        rowCount: Int,
        speakerCount: Int? = nil,
    ) -> VoiceEnrollmentView.NamingPayload {
        let speakerTotal = speakerCount ?? rowCount
        let url = URL(fileURLWithPath: "/tmp/two_speakers_say_de.wav")
        let speakerLabels = (0 ..< speakerTotal).map { "SPEAKER_0\($0)" }
        let rowLabels = (0 ..< rowCount).map { "SPEAKER_0\($0)" }
        let diar = DiarizationResult(
            segments: speakerLabels.enumerated().map { index, label in
                .init(start: Double(index) * 5, end: Double(index) * 5 + 5, speaker: label)
            },
            speakingTimes: Dictionary(uniqueKeysWithValues: speakerLabels.map { ($0, 5.0) }),
            autoNames: [:],
            embeddings: Dictionary(uniqueKeysWithValues: speakerLabels.map { ($0, [1.0, 0, 0]) }),
        )
        let data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: url.lastPathComponent,
            mapping: Dictionary(uniqueKeysWithValues: rowLabels.map { ($0, $0) }),
            speakingTimes: diar.speakingTimes,
            embeddings: diar.embeddings ?? [:],
            audioPath: url,
            segments: diar.segments.map { seg in
                PipelineQueue.SpeakerNamingData.Segment(
                    start: seg.start, end: seg.end, speaker: seg.speaker,
                )
            },
            participants: [],
            isDualSource: false,
        )
        return VoiceEnrollmentView.NamingPayload(
            url: url, diarization: diar, namingData: data,
            knownNames: [], speakerCount: speakerTotal,
        )
    }

    // MARK: - The floor formula

    func testSheetMinHeightStaysAtTheFloorOutsideTheNamingStage() {
        for view in [
            makeView(),
            makeView(initialStage: .done(savedNames: [], notice: nil)),
            makeView(initialStage: .error("x")),
        ] {
            XCTAssertEqual(view.sheetMinHeight, 420)
        }
    }

    func testSheetMinHeightForNamingStageGrowsPastTheFloor() {
        let minHeight = VoiceEnrollmentView.namingSheetMinHeight(
            rowCount: 2, availableHeight: .greatestFiniteMagnitude,
        )
        // Two rows: 2 x 120 pt of list on top of the measured chrome.
        XCTAssertEqual(minHeight, VoiceEnrollmentView.namingStageChromeHeight + 240)
        XCTAssertGreaterThan(minHeight, 420, "The naming stage must not keep the file-picker floor")
    }

    /// The list draws one row per mapping key; sizing the floor from the
    /// segments' speaker count sizes it for the wrong number of rows.
    func testFloorCountsListRowsNotSegmentSpeakers() {
        let view = makeView(initialStage: .naming(namingPayload(rowCount: 3, speakerCount: 1)))
        XCTAssertEqual(
            view.sheetMinHeight,
            VoiceEnrollmentView.namingSheetMinHeight(
                rowCount: 3, availableHeight: .greatestFiniteMagnitude,
            ),
        )
        XCTAssertEqual(
            VoiceEnrollmentView.namingSheetMinHeight(
                rowCount: 3, availableHeight: .greatestFiniteMagnitude,
            ),
            VoiceEnrollmentView.namingStageChromeHeight + 360,
        )
    }

    /// On a short screen the sheet cannot grow past what is visible; the
    /// list then shrinks to fit, so Skip/Confirm stay on screen.
    func testFloorIsCappedAtTheScreenVisibleHeight() {
        XCTAssertEqual(
            VoiceEnrollmentView.namingSheetMinHeight(rowCount: 8, availableHeight: 768),
            768,
        )
        XCTAssertEqual(
            VoiceEnrollmentView.namingSheetMinHeight(rowCount: 2, availableHeight: 900),
            VoiceEnrollmentView.namingStageChromeHeight + 240,
        )
    }

    /// The hand-measured constants drift with font metrics and any row added
    /// to `SpeakerNamingView`; this pins the floor against the layout that
    /// exists today, for a single speaker, the issue's two, and the capped
    /// list (#52).
    func testFloorCoversTheNamingContentForTheRealLayout() {
        for rowCount in [1, 2, 5] {
            let content = makeView(initialStage: .naming(namingPayload(rowCount: rowCount)))
                .sheetContent
            let contentHeight = NSHostingView(rootView: content).fittingSize.height
            let floor = VoiceEnrollmentView.namingSheetMinHeight(
                rowCount: rowCount, availableHeight: .greatestFiniteMagnitude,
            )
            XCTAssertGreaterThanOrEqual(
                floor, contentHeight,
                "The naming floor must cover the content's own height (\(rowCount) rows)",
            )
        }
    }

    // MARK: - The wiring

    /// The sheet's frame modifier must read the stage-aware floor, not the
    /// constant. Without the fix both stages report 420.
    func testSheetFrameMinHeightTracksTheNamingStage() throws {
        let picker = try makeView().inspect().vStack().flexFrame()
        XCTAssertEqual(picker.minHeight, 420)
        XCTAssertEqual(picker.minWidth, 600, "The width floor is unchanged")

        let view = makeView(initialStage: .naming(namingPayload(rowCount: 2)))
        let naming = try view.inspect().vStack().flexFrame()
        XCTAssertEqual(naming.minHeight, view.sheetMinHeight)
        XCTAssertEqual(
            naming.minHeight,
            min(
                VoiceEnrollmentView.namingStageChromeHeight + 240,
                VoiceEnrollmentView.sheetAvailableHeight(for: nil),
            ),
        )
    }

    // MARK: - The screen cap

    /// Without a window the sheet reports no screen yet, and the floor stays
    /// content-sized instead of collapsing to a wrong cap (#52).
    func testSheetAvailableHeightIsUncappedWithoutAWindow() {
        XCTAssertEqual(
            VoiceEnrollmentView.sheetAvailableHeight(for: nil),
            .greatestFiniteMagnitude,
        )
    }

    /// The cap is the room from the sheet's top edge down to the bottom of
    /// its screen: AppKit's y axis points up, so the other direction — the
    /// gap above the sheet — shrinks the floor precisely where the window
    /// sits near the top of the screen, which is its usual place.
    func testSheetAvailableHeightIsTheRoomFromTheSheetTopToTheScreenBottom() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false,
        )
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil) }
        let screen = try XCTUnwrap(window.screen)

        // 200 pt below the top of the screen: the room below the sheet's top
        // is the visible height minus 200, not the 200 pt gap above it.
        window.setFrameTopLeftPoint(
            NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.maxY - 200),
        )
        XCTAssertEqual(
            VoiceEnrollmentView.sheetAvailableHeight(for: window),
            screen.visibleFrame.height - 200,
        )

        // The case the inverted formula failed: near the top of the screen
        // the gap above is nothing while the room below is the whole screen.
        window.setFrameTopLeftPoint(
            NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.maxY),
        )
        let available = VoiceEnrollmentView.sheetAvailableHeight(for: window)
        XCTAssertEqual(available, screen.visibleFrame.height)
        XCTAssertGreaterThanOrEqual(
            available,
            VoiceEnrollmentView.namingSheetMinHeight(
                rowCount: 2, availableHeight: .greatestFiniteMagnitude,
            ),
            "a window near the top of the screen must not cap the naming floor below its content",
        )
    }

    // MARK: - The shrinking list

    /// The Name Speakers window sizes itself to its content, so a list
    /// minimum below the full list height would let that window shrink below
    /// a full list. Only the enrollment sheet, whose floor the screen caps,
    /// opts in; there the capped host squeezes the list instead of pushing
    /// Skip/Confirm off screen (#52). With a fixed-height list the list keeps
    /// its full height and the content is clipped inside the host, so the
    /// list-height assertion goes red; the stray-frames check below passes
    /// either way, because SwiftUI's text and buttons are not `NSView`
    /// subviews and never reach the tree as overflow.
    func testTheListShrinksWhenTheHostCapsTheSheet() throws {
        let naming = SpeakerNamingView(
            data: namingPayload(rowCount: 2).namingData,
            gracePeriod: 0,
            listShrinksToFitHost: true,
        ) { _ in }
        let hosting = NSHostingView(rootView: naming)
        // Below the content's natural height (chrome + a 240 pt list), so
        // the list is the only flexible part and must absorb the shortfall.
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 340)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false,
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil) }

        var scrollView: NSScrollView?
        pump {
            scrollView = hosting.descendants(of: NSScrollView.self).first
            return scrollView != nil
        }
        pump(timeout: 0.5) { false }

        let listHeight = try XCTUnwrap(scrollView, "the naming view hosts no list").frame.height
        XCTAssertLessThan(
            listHeight, SpeakerNamingView.listHeight(forRowCount: 2),
            "a capped host must squeeze the list toward one scrolling row",
        )
        // The buttons SwiftUI hosts are key-view proxies, not NSButtons, so
        // the on-screen claim covers the whole tree: nothing may hang outside
        // the capped window. It also passes with a fixed-height list, whose
        // overflow stays inside the host's bounds; the list-height assertion
        // above is what the fixed list fails.
        let visible = hosting.bounds.insetBy(dx: 0, dy: -0.5)
        func strayFrames(in view: NSView) -> [NSRect] {
            view.subviews.flatMap { sub in [sub.frame] + strayFrames(in: sub) }
                .filter { !visible.contains($0) }
        }
        XCTAssertTrue(
            strayFrames(in: hosting).isEmpty,
            "Skip/Confirm and the title must stay on screen in a capped sheet, "
                + "stray: \(strayFrames(in: hosting)) in \(hosting.bounds)",
        )
    }

    /// The two frame shapes the host flag selects: the default keeps the
    /// list's full height as its minimum, the opt-in lets it shrink to one
    /// row while the maximum still caps a large roster.
    func testTheListShrinksOnlyWhenItsHostOptsIn() throws {
        let twoRows = namingPayload(rowCount: 2).namingData
        let fixed = SpeakerNamingView(data: twoRows, gracePeriod: 0) { _ in }
        let fixedFrame = try fixed.inspect().find(ViewType.ScrollView.self).flexFrame()
        XCTAssertEqual(fixedFrame.minHeight, SpeakerNamingView.listHeight(forRowCount: 2))
        XCTAssertEqual(fixedFrame.maxHeight, SpeakerNamingView.listHeight(forRowCount: 2))

        let shrinking = SpeakerNamingView(
            data: twoRows, gracePeriod: 0, listShrinksToFitHost: true,
        ) { _ in }
        let shrinkingFrame = try shrinking.inspect().find(ViewType.ScrollView.self).flexFrame()
        XCTAssertEqual(shrinkingFrame.minHeight, SpeakerNamingView.speakerRowHeight)
        XCTAssertEqual(shrinkingFrame.maxHeight, SpeakerNamingView.listHeight(forRowCount: 2))
    }

    /// The wiring: the enrollment sheet is the only host that turns the
    /// shrinking list on.
    func testTheEnrollmentSheetOptsItsListIntoShrinking() throws {
        let view = makeView(initialStage: .naming(namingPayload(rowCount: 2)))
        let embedded = try view.inspect().find(SpeakerNamingView.self)
        XCTAssertTrue(try embedded.actualView().listShrinksToFitHost)
    }
}
