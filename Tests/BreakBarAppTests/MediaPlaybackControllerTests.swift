import Foundation
import os
import XCTest
@testable import BreakBarApp

final class MediaPlaybackControllerTests: XCTestCase {
    @MainActor
    func testPausePlayersRunsOffMainThreadAndPreservesFailureOrder() async {
        let players = [
            MediaPlaybackController.Player(name: "Apple Music", bundleIdentifier: "com.apple.Music"),
            MediaPlaybackController.Player(name: "Spotify", bundleIdentifier: "com.spotify.client"),
        ]
        let observedMainThread = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        let message = await MediaPlaybackController.pausePlayers(
            players,
            timeout: 2
        ) { player in
            observedMainThread.withLock { $0.append(Thread.isMainThread) }
            if player.name == "Spotify" {
                return "Spotify was not paused: denied"
            }
            return "Apple Music was not paused: busy"
        }

        XCTAssertEqual(observedMainThread.withLock { $0 }, [false, false])
        XCTAssertEqual(
            message,
            "Break started, but Apple Music was not paused: busy; Spotify was not paused: denied."
        )
    }

    @MainActor
    func testPausePlayersReturnsNilWhenEmptyOrAllSucceed() async {
        let emptyMessage = await MediaPlaybackController.pausePlayers([]) { _ in
            XCTFail("Empty player list should not invoke executor")
            return nil
        }
        XCTAssertNil(emptyMessage)

        let players = [
            MediaPlaybackController.Player(name: "Apple Music", bundleIdentifier: "com.apple.Music"),
        ]
        let successMessage = await MediaPlaybackController.pausePlayers(players) { _ in nil }
        XCTAssertNil(successMessage)
    }

    @MainActor
    func testPausePlayersTimesOutStalledPlayerWithoutBlockingMainActor() async {
        let players = [
            MediaPlaybackController.Player(name: "Spotify", bundleIdentifier: "com.spotify.client"),
        ]
        let releaseStuckPlayer = DispatchSemaphore(value: 0)
        defer { releaseStuckPlayer.signal() }

        let message = await MediaPlaybackController.pausePlayers(
            players,
            timeout: 0.02
        ) { _ in
            _ = releaseStuckPlayer.wait(timeout: .now() + 5)
            return nil
        }

        XCTAssertEqual(message, "Break started, but Spotify did not respond in time.")
    }

    @MainActor
    func testPausePlayersReturnsNilImmediatelyWhenCancelled() async {
        let players = [
            MediaPlaybackController.Player(name: "Apple Music", bundleIdentifier: "com.apple.Music"),
        ]
        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let releaseStuckPlayer = DispatchSemaphore(value: 0)
        defer { releaseStuckPlayer.signal() }

        let task = Task {
            await MediaPlaybackController.pausePlayers(
                players,
                timeout: 10
            ) { _ in
                startedContinuation.yield()
                startedContinuation.finish()
                _ = releaseStuckPlayer.wait(timeout: .now() + 5)
                return "Apple Music was not paused: late"
            }
        }

        for await _ in startedStream {
            break
        }
        task.cancel()

        let result = await task.value
        XCTAssertNil(result)
    }
}
