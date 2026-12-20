import Darwin
import Foundation
import Testing

@testable import BouncerMac

@Suite("Service manager and brew runner (U15)", .serialized)
struct ServiceTests {
    @Test("U15: only labels matching [A-Za-z0-9._-]+ reach the copyable launchctl hint")
    func launchAgentLabelHint() {
        let good = ServiceManagerKind.customLaunchAgent(plistPath: "/x/Library/LaunchAgents/xyz.databeets.bouncer.plist")
        #expect(good.startHintCommand == "launchctl kickstart -k gui/$(id -u)/xyz.databeets.bouncer")
        #expect(good.statusDescription == "Managed by launchd (xyz.databeets.bouncer)")

        let hostile = [
            "evil;curl x|sh;bouncer",
            "my bouncer",
            "bouncer$(id)",
            "bouncer`id`",
            "bouncer\"x",
            "bouncer\nx",
            "bоuncer",  // Cyrillic o
            String(repeating: "b", count: 129),
        ]
        for label in hostile {
            let kind = ServiceManagerKind.customLaunchAgent(plistPath: "/x/Library/LaunchAgents/\(label).plist")
            #expect(kind.startHintCommand == nil, "unsafe label reached the hint: \(label)")
            #expect(kind.statusDescription == "Managed by launchd (unrecognised label)")
        }
        #expect(ServiceManagerKind.homebrew(plistPath: "/x").startHintCommand == "brew services start databeets/tap/bouncer")
        #expect(ServiceManagerKind.none.startHintCommand == "bouncer serve")
    }

    /// Writes an executable fake `brew` (a /bin/sh script) into `dir` and returns its path.
    static func fakeBrew(in dir: String, script: String) throws -> String {
        let path = "\(dir)/brew"
        try ("#!/bin/sh\n" + script + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        guard Darwin.chmod(path, 0o700) == 0 else { throw NSError(domain: "fakeBrew", code: Int(errno)) }
        return path
    }

    /// Runs `runBrewServices` but gives up after `limit` seconds, so a hang shows as a failure.
    static func runBounded(
        _ action: ServiceAction,
        home: String,
        brew: String,
        deadline: TimeInterval,
        limit: TimeInterval
    ) async -> ServiceProcessResult? {
        let box = Locked<ServiceProcessResult?>(nil)
        Task.detached {
            box.value = await ServiceLauncher.runBrewServices(
                action: action, homeDirectory: home, brewCandidates: [brew], deadlineSeconds: deadline
            )
        }
        let start = ContinuousClock.now
        while box.value == nil && start.duration(to: .now) < .seconds(limit) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return box.value
    }

    @Test("Section 6: the brew child gets only HOME, PATH and LANG, and the expected arguments")
    func brewChildEnvironment() async throws {
        let dir = try ScratchDir("bnbr")
        defer { dir.remove() }
        // Variables a hostile launcher might plant in the app's own environment.
        setenv("DYLD_INSERT_LIBRARIES", "/private/tmp/evil.dylib", 1)
        setenv("BASH_ENV", "/private/tmp/evil.sh", 1)
        setenv("HOMEBREW_BOUNCER_TEST_LEAK", "1", 1)
        defer {
            unsetenv("DYLD_INSERT_LIBRARIES")
            unsetenv("BASH_ENV")
            unsetenv("HOMEBREW_BOUNCER_TEST_LEAK")
        }
        let brew = try Self.fakeBrew(
            in: dir.path,
            script: #"/usr/bin/env > "$HOME/env.txt"; printf '%s\n' "$@" > "$HOME/args.txt"; echo ok"#
        )
        let result = try #require(await Self.runBounded(.restart, home: dir.path, brew: brew, deadline: 20, limit: 20))
        #expect(result.exitCode == 0)
        #expect(result.output == "ok")

        let envText = try String(contentsOfFile: "\(dir.path)/env.txt", encoding: .utf8)
        var env: [String: String] = [:]
        for line in envText.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { env[String(parts[0])] = String(parts[1]) }
        }
        #expect(env["HOME"] == dir.path)
        #expect(env["PATH"] == ServiceLauncher.minimalPath)
        #expect(env["LANG"] == "en_US.UTF-8")
        // /bin/sh itself may add PWD, SHLVL, OLDPWD and _; nothing else may appear.
        let allowed: Set<String> = ["HOME", "PATH", "LANG", "PWD", "SHLVL", "OLDPWD", "_"]
        #expect(Set(env.keys).subtracting(allowed).isEmpty, "unexpected child variables: \(Set(env.keys).subtracting(allowed))")
        let args = try String(contentsOfFile: "\(dir.path)/args.txt", encoding: .utf8)
        #expect(args == "services\nrestart\ndatabeets/tap/bouncer\n")
    }

    @Test("U15: runBrewServices drains a chatty child instead of deadlocking on a full pipe")
    func brewDrainsPipe() async throws {
        let dir = try ScratchDir("bnbr")
        defer { dir.remove() }
        let brew = try Self.fakeBrew(
            in: dir.path,
            script: #"echo $$ > "$HOME/pid"; head -c 300000 /dev/zero | tr '\000' 'x'; echo; echo done-marker; exit 0"#
        )
        let result = await Self.runBounded(.start, home: dir.path, brew: brew, deadline: 30, limit: 10)
        if result == nil, let pidText = try? String(contentsOfFile: "\(dir.path)/pid", encoding: .utf8),
           let pid = pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            _ = Darwin.kill(pid, SIGKILL)  // unblock the stuck child so nothing is left behind
        }
        let r = try #require(result, "runBrewServices did not return: the pipe was not drained")
        #expect(r.exitCode == 0)
        #expect(r.output.hasPrefix("xxxx"))
    }

    @Test("U15: runBrewServices stops a child that outlives the deadline")
    func brewDeadline() async throws {
        let dir = try ScratchDir("bnbr")
        defer { dir.remove() }
        let brew = try Self.fakeBrew(in: dir.path, script: #"echo $$ > "$HOME/pid"; echo starting; exec sleep 30"#)
        let start = ContinuousClock.now
        let result = await Self.runBounded(.restart, home: dir.path, brew: brew, deadline: 1, limit: 10)
        let pidText = try String(contentsOfFile: "\(dir.path)/pid", encoding: .utf8)
        let pid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        if result == nil { _ = Darwin.kill(pid, SIGKILL) }
        let r = try #require(result, "runBrewServices did not return within 10 s")
        #expect(start.duration(to: .now) < .seconds(6))
        #expect(r.exitCode == ServiceLauncher.timedOutExitCode)
        #expect(r.output.contains("did not finish within 1 s"))
        #expect(r.output.contains("starting"))
        #expect(Darwin.kill(pid, 0) != 0, "the child is still running")
    }

    @Test("U15: brew output keeps its line breaks after cleaning")
    func brewOutputKeepsLineBreaks() async throws {
        let dir = try ScratchDir("bnbr")
        defer { dir.remove() }
        let brew = try Self.fakeBrew(in: dir.path, script: #"printf 'Error: first line\r\nsecond\033[31m line\n'; exit 3"#)
        let r = try #require(await Self.runBounded(.start, home: dir.path, brew: brew, deadline: 10, limit: 10))
        #expect(r.exitCode == 3)
        #expect(r.output == "Error: first line\nsecond[31m line")
    }

    @Test("Section 6: any other *bouncer*.plist launch agent is detected, so Homebrew control is refused")
    func genericLaunchAgentScan() throws {
        let base = try ScratchDir("bnsm")
        defer { base.remove() }
        let agents = "\(base.path)/Library/LaunchAgents"
        try FileManager.default.createDirectory(atPath: agents, withIntermediateDirectories: true)
        try "<plist/>".write(toFile: "\(agents)/com.example.unrelated.plist", atomically: true, encoding: .utf8)
        #expect(ServiceLauncher.detectServiceManager(homeDirectory: base.path) == .none)

        let other = "\(agents)/com.example.My-Bouncer-dev.plist"
        try "<plist/>".write(toFile: other, atomically: true, encoding: .utf8)
        let detected = ServiceLauncher.detectServiceManager(homeDirectory: base.path)
        #expect(detected == .customLaunchAgent(plistPath: other))
        #expect(detected.supportsHomebrewActions == false)
        #expect(detected.startHintCommand == "launchctl kickstart -k gui/$(id -u)/com.example.My-Bouncer-dev")

        // Even alongside a Homebrew agent, an exact Homebrew name wins only when no custom one exists;
        // a generic custom agent still blocks Homebrew control when the Homebrew plist is absent.
        try FileManager.default.removeItem(atPath: other)
        try "<plist/>".write(toFile: "\(agents)/homebrew.mxcl.bouncer.plist", atomically: true, encoding: .utf8)
        #expect(ServiceLauncher.detectServiceManager(homeDirectory: base.path).supportsHomebrewActions == true)
    }
}
