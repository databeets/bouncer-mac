import Darwin
import Foundation

public enum ServiceAction: String, Sendable {
    case start
    case restart
}

public enum ServiceManagerKind: Equatable, Sendable {
    case homebrew(plistPath: String)
    case customLaunchAgent(plistPath: String)
    case none

    public var supportsHomebrewActions: Bool {
        if case .homebrew = self {
            return true
        }
        return false
    }

    public var statusDescription: String {
        switch self {
        case .homebrew:
            return "Managed by Homebrew"
        case .customLaunchAgent:
            guard let label = launchAgentLabel else {
                return "Managed by launchd (unrecognised label)"
            }
            return "Managed by launchd (\(label))"
        case .none:
            return "Not managed by Homebrew"
        }
    }

    /// The launch-agent label taken from the plist file name, only if it matches `[A-Za-z0-9._-]+`
    /// (at most 128 characters); anything else is refused so it never reaches a copyable command (U15).
    public var launchAgentLabel: String? {
        guard case .customLaunchAgent(let path) = self else { return nil }
        let label = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return ServiceManagerKind.isSafeLaunchAgentLabel(label) ? label : nil
    }

    public static func isSafeLaunchAgentLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.utf8.count <= 128 else { return false }
        return label.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x5F || v == 0x2D  // . _ -
        }
    }

    /// The copyable command that starts bouncer under this service manager, or `nil` when the
    /// launch-agent label is not safe to put into a shell command.
    public var startHintCommand: String? {
        switch self {
        case .homebrew:
            return "brew services start databeets/tap/bouncer"
        case .customLaunchAgent:
            guard let label = launchAgentLabel else { return nil }
            return "launchctl kickstart -k gui/$(id -u)/\(label)"
        case .none:
            return "bouncer serve"
        }
    }
}

public struct ServiceProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public enum ServiceLauncher {
    public static let minimalPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

    /// Minimal fixed environment for child processes (T12).
    /// Never inherits `DYLD_*`, `BASH_ENV`, `HOMEBREW_*`, or attacker-controlled environment variables.
    public static func minimalEnvironment(home: String = NSHomeDirectory()) -> [String: String] {
        [
            "HOME": home,
            "PATH": minimalPath,
            "LANG": "en_US.UTF-8",
        ]
    }

    /// Detects how the bouncer service is managed on this machine (F8 / T21).
    ///
    /// Checks `~/Library/LaunchAgents/` for:
    /// - Custom LaunchAgent (`xyz.databeets.bouncer.plist`) — takes precedence to prevent spawning a competing daemon
    /// - Homebrew LaunchAgent (`sh.brew.bouncer.plist` or `homebrew.mxcl.bouncer.plist`)
    public static func detectServiceManager(
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> ServiceManagerKind {
        let launchAgentsDir = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)

        let customPlist = launchAgentsDir
            .appendingPathComponent("xyz.databeets.bouncer.plist", isDirectory: false)
            .path
        if fileManager.fileExists(atPath: customPlist) {
            return .customLaunchAgent(plistPath: customPlist)
        }

        let brewCandidates = [
            "sh.brew.bouncer.plist",
            "homebrew.mxcl.bouncer.plist",
        ]
        for filename in brewCandidates {
            let path = launchAgentsDir.appendingPathComponent(filename, isDirectory: false).path
            if fileManager.fileExists(atPath: path) {
                return .homebrew(plistPath: path)
            }
        }

        // Check for any other non-Homebrew bouncer LaunchAgent plist so we never spawn a competing daemon.
        if let entries = try? fileManager.contentsOfDirectory(atPath: launchAgentsDir.path) {
            for entry in entries.sorted() where entry.hasSuffix(".plist") {
                let lower = entry.lowercased()
                if lower.contains("bouncer") && !lower.hasPrefix("sh.brew.") && !lower.hasPrefix("homebrew.mxcl.") {
                    let path = launchAgentsDir.appendingPathComponent(entry, isDirectory: false).path
                    return .customLaunchAgent(plistPath: path)
                }
            }
        }

        return .none
    }

    public static let defaultBrewCandidates = [
        "/opt/homebrew/bin/brew",
        "/usr/local/bin/brew",
    ]

    /// Runs `brew services <action> databeets/tap/bouncer` with the fixed minimal environment (T12).
    /// The output is read while the child runs (so a chatty child cannot fill the pipe and stall), and
    /// the child is stopped after `deadlineSeconds` (U15). `brewCandidates` exists for tests, which pass
    /// a fake executable; the app always uses the two Homebrew paths.
    public static func runBrewServices(
        action: ServiceAction,
        homeDirectory: String = NSHomeDirectory(),
        brewCandidates: [String] = defaultBrewCandidates,
        deadlineSeconds: TimeInterval = 60
    ) async -> ServiceProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let brewPath = brewCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                    continuation.resume(
                        returning: ServiceProcessResult(
                            exitCode: -1,
                            output: "Homebrew not found at \(brewCandidates.joined(separator: " or "))"
                        )
                    )
                    return
                }
                let result = runProcessSync(
                    executablePath: brewPath,
                    arguments: ["services", action.rawValue, "databeets/tap/bouncer"],
                    environment: minimalEnvironment(home: homeDirectory),
                    deadlineSeconds: deadlineSeconds,
                    timeoutMessage: "brew services \(action.rawValue) did not finish within \(Int(deadlineSeconds)) s and was stopped"
                )
                continuation.resume(returning: result)
            }
        }
    }

    /// Exit code reported when the child was stopped at the deadline.
    public static let timedOutExitCode: Int32 = -2

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private let limit: Int

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) {
            lock.withLock {
                let room = limit - data.count
                if room > 0 {
                    data.append(chunk.prefix(room))
                }
            }
        }

        var text: String {
            lock.withLock { String(decoding: data, as: UTF8.self) }
        }
    }

    static func runProcessSync(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        deadlineSeconds: TimeInterval,
        timeoutMessage: String
    ) -> ServiceProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            return ServiceProcessResult(
                exitCode: -1,
                output: cleanOutput(error.localizedDescription)
            )
        }

        // Drain the pipe while the child runs (U15): waiting for exit first deadlocks once the child
        // has written more than the pipe buffer holds.
        let output = OutputCollector(limit: 64 * 1024)
        let readerDone = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                output.append(chunk)
            }
            readerDone.signal()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + max(0.1, deadlineSeconds)) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        // A grandchild may still hold the pipe open; do not wait for it beyond a short grace period.
        _ = readerDone.wait(timeout: .now() + 2)

        let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if timedOut {
            let detail = text.isEmpty ? timeoutMessage : "\(timeoutMessage)\n\(text)"
            return ServiceProcessResult(exitCode: timedOutExitCode, output: cleanOutput(detail))
        }
        return ServiceProcessResult(exitCode: process.terminationStatus, output: cleanOutput(text))
    }

    /// Cleans child output for display, keeping line breaks.
    static func cleanOutput(_ text: String) -> String {
        sanitizeDisplayText(text, maxLength: 200, preserveLineBreaks: true)
    }
}
