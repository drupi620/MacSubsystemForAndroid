// Mac Android Subsystem - in-process bridge between AndroidWindowController and Subsystem.
//
// Because Android app windows now run directly inside the main Subsystem process
// (one native NSWindow per Android app), this starts Subsystem.shared directly
// and locates bundled resources via Bundle.main without cross-process IPC.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Foundation

enum SubsystemLink {
    enum Failure: LocalizedError {
        case notInstalled
        case failed(String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "Android isn't set up yet. Open \(AppConfig.displayName) Settings to finish setting it up."
            case .failed(let message):
                return message
            case .timeout:
                return "Android took too long to start. Open \(AppConfig.displayName) Settings to see what happened."
            }
        }
    }

    /// The scrcpy server bundled inside the main Subsystem app bundle.
    static var scrcpyServerURL: URL? {
        Bundle.main.url(forResource: "scrcpy-server", withExtension: "jar")
    }

    /// Wait until the in-process Subsystem is running, starting Android automatically if off.
    static func waitUntilRunning(package: String, timeout: TimeInterval = 240,
                                 progress: @escaping @MainActor (String) -> Void) async throws -> SubsystemStatus {
        let alreadyRunning: SubsystemStatus? = await MainActor.run {
            let sub = Subsystem.shared
            if sub.state == .running {
                PerformanceManager.shared.evaluate()
                return SubsystemStatus(
                    state: .running,
                    message: nil,
                    adbPort: AppConfig.adbPort,
                    pid: ProcessInfo.processInfo.processIdentifier,
                    updated: Date(),
                    level: sub.performanceLevel ?? PerformanceManager.shared.level
                )
            }
            if sub.state == .off || sub.state == .failed("") {
                sub.start()
            } else if case .failed = sub.state {
                sub.start()
            }
            return nil
        }
        if let alreadyRunning { return alreadyRunning }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(300))
            enum Poll {
                case running(SubsystemStatus)
                case waiting(String)
                case notInstalled
                case failed(String)
            }
            let poll: Poll = await MainActor.run {
                let sub = Subsystem.shared
                switch sub.state {
                case .running:
                    PerformanceManager.shared.evaluate()
                    return .running(SubsystemStatus(
                        state: .running,
                        message: nil,
                        adbPort: AppConfig.adbPort,
                        pid: ProcessInfo.processInfo.processIdentifier,
                        updated: Date(),
                        level: sub.performanceLevel ?? PerformanceManager.shared.level
                    ))
                case .notInstalled:
                    return .notInstalled
                case .failed(let message):
                    return .failed(message)
                case .starting(let message):
                    return .waiting(message)
                case .stopping:
                    return .waiting("Stopping Android…")
                case .off:
                    sub.start()
                    return .waiting("Starting Android…")
                }
            }
            switch poll {
            case .running(let status):
                return status
            case .waiting(let message):
                await progress(message)
            case .notInstalled:
                throw Failure.notInstalled
            case .failed(let message):
                throw Failure.failed(message)
            }
        }
        throw Failure.timeout
    }
}
