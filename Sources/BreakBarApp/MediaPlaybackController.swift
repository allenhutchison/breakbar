import AppKit
import Foundation
import os

enum MediaPlaybackController {
    struct Player: Equatable, Sendable {
        let name: String
        let bundleIdentifier: String
    }

    private struct ContinuationState: Sendable {
        var continuation: CheckedContinuation<String?, Never>?
        var finished = false
        var pendingResult: String?
    }

    static let defaultTimeout: TimeInterval = 5

    static let supportedPlayers = [
        Player(name: "Apple Music", bundleIdentifier: "com.apple.Music"),
        Player(name: "Spotify", bundleIdentifier: "com.spotify.client"),
    ]

    @MainActor
    static func pauseRunningPlayers(
        timeout: TimeInterval = defaultTimeout
    ) async -> String? {
        let runningBundleIdentifiers = Set(
            NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        )
        let runningPlayers = supportedPlayers.filter {
            runningBundleIdentifiers.contains($0.bundleIdentifier)
        }
        return await pausePlayers(runningPlayers, timeout: timeout)
    }

    static func pausePlayers(
        _ players: [Player],
        timeout: TimeInterval = defaultTimeout,
        workerQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
        execute: @escaping @Sendable (Player) -> String? = pause
    ) async -> String? {
        guard !players.isEmpty else { return nil }

        let indexedFailures = await withTaskGroup(
            of: (Int, String?).self,
            returning: [(Int, String)].self
        ) { group in
            for (index, player) in players.enumerated() {
                group.addTask {
                    let failure = await pausePlayer(
                        player,
                        timeout: timeout,
                        workerQueue: workerQueue,
                        execute: execute
                    )
                    return (index, failure)
                }
            }

            var results: [(Int, String)] = []
            for await (index, failure) in group {
                if let failure {
                    results.append((index, failure))
                }
            }
            return results
        }

        guard !Task.isCancelled else { return nil }
        let failures = indexedFailures
            .sorted { $0.0 < $1.0 }
            .map(\.1)
        guard !failures.isEmpty else { return nil }
        return "Break started, but \(failures.joined(separator: "; "))."
    }

    private static func pausePlayer(
        _ player: Player,
        timeout: TimeInterval,
        workerQueue: DispatchQueue,
        execute: @escaping @Sendable (Player) -> String?
    ) async -> String? {
        let lock = OSAllocatedUnfairLock(initialState: ContinuationState())
        let finish: @Sendable (String?) -> Void = { result in
            let continuation = lock.withLock { state -> CheckedContinuation<String?, Never>? in
                guard !state.finished else { return nil }
                state.finished = true
                let pending = state.continuation
                state.continuation = nil
                if pending == nil {
                    state.pendingResult = result
                }
                return pending
            }
            continuation?.resume(returning: result)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (finished: Bool, result: String?) = lock.withLock { state in
                    if state.finished {
                        return (true, state.pendingResult)
                    }
                    state.continuation = continuation
                    return (false, nil)
                }
                if immediate.finished {
                    continuation.resume(returning: immediate.result)
                    return
                }

                workerQueue.async {
                    guard !lock.withLock({ $0.finished }) else { return }
                    finish(execute(player))
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + max(0, timeout)
                ) {
                    finish("\(player.name) did not respond in time")
                }
            }
        } onCancel: {
            finish(nil)
        }
    }

    private static func pause(_ player: Player) -> String? {
        let source = "tell application id \"\(player.bundleIdentifier)\" to pause"
        guard let script = NSAppleScript(source: source) else {
            return "\(player.name) could not be controlled"
        }

        var error: NSDictionary?
        script.executeAndReturnError(&error)
        guard let error else { return nil }
        let detail = error[NSAppleScript.errorMessage] as? String
            ?? "macOS denied media control"
        return "\(player.name) was not paused: \(detail)"
    }
}
