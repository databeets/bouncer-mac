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
        case .customLaunchAgent(let path):
            let label = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return "Managed by launchd (\(label))"
        case .none:
            return "Not managed by Homebrew"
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

    public static func runBrewServices(
        action: ServiceAction,
        homeDirectory: String = NSHomeDirectory()
    ) async -> ServiceProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let brewCandidates = [
                    "/opt/homebrew/bin/brew",
                    "/usr/local/bin/brew",
                ]
                guard let brewPath = brewCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                    continuation.resume(
                        returning: ServiceProcessResult(
                            exitCode: -1,
                            output: "Homebrew not found at /opt/homebrew/bin/brew or /usr/local/bin/brew"
                        )
                    )
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: brewPath)
                process.arguments = ["services", action.rawValue, "databeets/tap/bouncer"]
                process.environment = minimalEnvironment(home: homeDirectory)

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(
                        returning: ServiceProcessResult(
                            exitCode: process.terminationStatus,
                            output: sanitizeDisplayText(text, maxLength: 200)
                        )
                    )
                } catch {
                    continuation.resume(
                        returning: ServiceProcessResult(
                            exitCode: -1,
                            output: sanitizeDisplayText(error.localizedDescription, maxLength: 200)
                        )
                    )
                }
            }
        }
    }
}
