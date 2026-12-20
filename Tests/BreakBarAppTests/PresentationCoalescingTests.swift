import BreakBarCore
import BreakBarPersistence
import Foundation
import XCTest
@testable import BreakBarApp

final class PresentationCoalescingTests: XCTestCase {
    @MainActor
    func testAsyncBreakStartMediaPauseDoesNotBlockTransitionAndIgnoresStaleCompletion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("timer.sqlite")
        let date = AppLaunchConfiguration.uiTestReferenceDate
        let repository = try SessionRepository(url: database)
        var engine = BreakBarEngine()
        _ = engine.handle(.resumeReminders, at: date)
        let due = date.addingTimeInterval(engine.policy.focusDuration)
        _ = engine.handle(.tick, at: due)
        try repository.prepareAutomaticTimer(state: engine.state, at: due)

        let configuration = AppLaunchConfiguration(
            mode: .uiTest(.settingsPrivacy),
            databaseURL: database
        )

        var syncActionRan = false
        var mediaContinuation: CheckedContinuation<String?, Never>?
        let model = AppModel(
            configuration: configuration,
            breakStartActions: {
                syncActionRan = true
                return nil
            },
            pauseMediaAction: {
                await withCheckedContinuation { continuation in
                    mediaContinuation = continuation
                }
            }
        )

        model.startBreak()
        XCTAssertTrue(syncActionRan)
        XCTAssertEqual(model.state.phase, .onBreak)
        XCTAssertNil(model.lastMessage)

        await Task.yield()
        let firstContinuation = try XCTUnwrap(mediaContinuation)
        firstContinuation.resume(returning: "Break started, but Spotify was not paused: denied.")
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(
            model.lastMessage,
            "Break started, but Spotify was not paused: denied."
        )

        // Start a second focus -> break cycle where the user pauses reminders
        // before the slow media pause finishes; the stale failure must be ignored.
        model.pauseReminders()
        model.resumeReminders()
        mediaContinuation = nil
        model.startBreak()
        XCTAssertEqual(model.state.phase, .onBreak)
        XCTAssertNil(model.lastMessage)

        await Task.yield()
        let secondContinuation = try XCTUnwrap(mediaContinuation)
        model.pauseReminders()
        XCTAssertEqual(model.state.phase, .clockedOut)
        XCTAssertNil(model.lastMessage)

        secondContinuation.resume(returning: "Break started, but Apple Music did not respond in time.")
        await Task.yield()
        await Task.yield()

        XCTAssertNil(model.lastMessage)
    }

    @MainActor
    func testWindowSyncKeyCoalescesUnchangedFocusAndSubSecondBreakTicks() {
        let policy = BreakPolicy.standard
        let start = AppLaunchConfiguration.uiTestReferenceDate
        var engine = BreakBarEngine(policy: policy)
        _ = engine.handle(.resumeReminders, at: start)

        let key1 = AppModel.windowSyncKey(state: engine.state, policy: policy, at: start)
        let key2 = AppModel.windowSyncKey(
            state: engine.state,
            policy: policy,
            at: start.addingTimeInterval(60)
        )
        XCTAssertEqual(key1, key2)
        XCTAssertNil(key1.overlay)
        XCTAssertFalse(key1.showsBreakReturnPanel)
        XCTAssertFalse(key1.showsPausedReturnPrompt)

        let due = start.addingTimeInterval(policy.focusDuration)
        _ = engine.handle(.tick, at: due)
        let requiredKey = AppModel.windowSyncKey(state: engine.state, policy: policy, at: due)
        XCTAssertEqual(requiredKey.overlay, .breakRequired(canDefer: true))
        XCTAssertNotEqual(key1, requiredKey)

        _ = engine.handle(.startBreak, at: due)
        let breakAtZero = AppModel.windowSyncKey(state: engine.state, policy: policy, at: due)
        let breakSameSecond = AppModel.windowSyncKey(
            state: engine.state,
            policy: policy,
            at: due.addingTimeInterval(0.05)
        )
        let breakNextSecond = AppModel.windowSyncKey(
            state: engine.state,
            policy: policy,
            at: due.addingTimeInterval(1.1)
        )
        let breakComplete = AppModel.windowSyncKey(
            state: engine.state,
            policy: policy,
            at: due.addingTimeInterval(policy.minimumBreakDuration)
        )

        XCTAssertTrue(breakAtZero.showsBreakReturnPanel)
        XCTAssertFalse(breakAtZero.canReturnFromBreak)
        XCTAssertEqual(breakAtZero, breakSameSecond)
        XCTAssertNotEqual(breakAtZero, breakNextSecond)
        XCTAssertTrue(breakComplete.canReturnFromBreak)
        XCTAssertNotEqual(breakNextSecond, breakComplete)
    }

    func testStatusItemRenderKeyCoalescesMatchingOutputAndUsesExpectedWidthBuckets() {
        let policy = BreakPolicy.standard
        let start = AppLaunchConfiguration.uiTestReferenceDate

        let paused = BreakBarPresentation(state: BreakBarState(remindersPaused: true), policy: policy, now: start)
        let pausedLater = BreakBarPresentation(
            state: BreakBarState(remindersPaused: true),
            policy: policy,
            now: start.addingTimeInterval(45)
        )
        let pausedKey = StatusItemRenderKey.make(for: paused)
        XCTAssertEqual(pausedKey, StatusItemRenderKey.make(for: pausedLater))
        XCTAssertEqual(pausedKey.width, StatusItemRenderKey.expandedWidth)
        XCTAssertEqual(pausedKey.symbolName, "figure.stand")
        XCTAssertEqual(pausedKey.text, "BreakBar")

        var engine = BreakBarEngine(policy: policy)
        _ = engine.handle(.resumeReminders, at: start)
        let focusStart = BreakBarPresentation(state: engine.state, policy: policy, now: start)
        let focusSameSecond = BreakBarPresentation(
            state: engine.state,
            policy: policy,
            now: start.addingTimeInterval(0.05)
        )
        let focusNextSecond = BreakBarPresentation(
            state: engine.state,
            policy: policy,
            now: start.addingTimeInterval(1.1)
        )
        let focusKey = StatusItemRenderKey.make(for: focusStart)
        XCTAssertEqual(focusKey, StatusItemRenderKey.make(for: focusSameSecond))
        XCTAssertNotEqual(focusKey, StatusItemRenderKey.make(for: focusNextSecond))
        XCTAssertEqual(focusKey.width, StatusItemRenderKey.compactWidth)
        XCTAssertEqual(focusKey.symbolName, "timer")

        let longTimerPresentation = BreakBarPresentation(
            state: BreakBarState(
                phase: .onBreak,
                minimumBreakEndsAt: start.addingTimeInterval(-605)
            ),
            policy: policy,
            now: start
        )
        XCTAssertEqual(longTimerPresentation.shortLabel, "+10:05")
        XCTAssertEqual(
            StatusItemRenderKey.make(for: longTimerPresentation).width,
            StatusItemRenderKey.longTimerWidth
        )

        let travelDeparture = start.addingTimeInterval(4 * 60)
        let travelState = BreakBarState(
            phase: .focusing,
            enforcement: .travelWarning,
            travelChain: [
                BreakCalendarConstraint(
                    id: "travel-1",
                    startAt: travelDeparture,
                    endAt: travelDeparture.addingTimeInterval(30 * 60),
                    kind: .travel
                ),
            ]
        )
        let travelPresentation = BreakBarPresentation(state: travelState, policy: policy, now: start)
        let travelKey = StatusItemRenderKey.make(for: travelPresentation)
        XCTAssertEqual(travelKey.width, StatusItemRenderKey.travelWarningWidth)
        XCTAssertEqual(travelKey.symbolName, "car.fill")
    }

    @MainActor
    func testBusyBarRenderKeyCoalescesSubSecondUpdatesAndDetectsMeaningfulChanges() {
        let policy = BreakPolicy.standard
        let start = AppLaunchConfiguration.uiTestReferenceDate
        var engine = BreakBarEngine(policy: policy)
        _ = engine.handle(.resumeReminders, at: start)

        let first = AppModel.BusyBarRenderKey(
            presentation: BreakBarPresentation(state: engine.state, policy: policy, now: start),
            revision: engine.state.revision
        )
        let sameSecond = AppModel.BusyBarRenderKey(
            presentation: BreakBarPresentation(
                state: engine.state,
                policy: policy,
                now: start.addingTimeInterval(0.05)
            ),
            revision: engine.state.revision
        )
        let nextSecond = AppModel.BusyBarRenderKey(
            presentation: BreakBarPresentation(
                state: engine.state,
                policy: policy,
                now: start.addingTimeInterval(1.1)
            ),
            revision: engine.state.revision
        )
        let differentRevision = AppModel.BusyBarRenderKey(
            presentation: BreakBarPresentation(state: engine.state, policy: policy, now: start),
            revision: engine.state.revision + 1
        )

        XCTAssertEqual(first, sameSecond)
        XCTAssertNotEqual(first, nextSecond)
        XCTAssertNotEqual(first, differentRevision)
    }
}
