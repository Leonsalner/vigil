import Foundation
import Testing
@testable import Vigil
import VigilCLICore

/// `vigil hold`: parsing, the protocol, and the app setting the panel's own right-now hold.
@Suite("CLI hold")
struct CLIHoldParsingTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Bratislava")!
        return calendar
    }()

    /// Mon 2 Nov 2026, 17:17:42 in Bratislava.
    static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 17, minute: 17, second: 42))!

    static func at(day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    @Test("Durations: seconds, minutes, hours and mixes; a bare number is minutes")
    func durations() {
        let valid: [String: Int] = [
            "90s": 90, "30m": 1800, "2h": 7200, "1h30m": 5400, "1h 30m": 5400, "45 min": 2700, "10sec": 10,
            "1m30s": 90, "2H": 7200, "15": 900, "1440": 86_400, "24h": 86_400, "1s": 1, "2hrs": 7200,
        ]
        for (text, seconds) in valid { #expect(HoldInput.seconds(text) == seconds, "\(text)") }
        for text in ["", "0", "0m", "25h", "1441", "86401s", "1.5h", "h", "30x", "30m15", "-5m", "m30", "1h30", "abc",
                     "99999999999999999999", "99999999999999h"] {
            #expect(HoldInput.seconds(text) == nil, "\(text)")
        }
    }

    @Test("Clock times: 24-hour and am/pm; a time already past today, or now exactly, means tomorrow")
    func clockTimes() {
        let now = Self.now
        func clock(_ text: String, now: Date = now) -> Date? { HoldInput.clock(text, now: now, calendar: Self.calendar) }
        #expect(clock("18:30") == Self.at(day: 2, 18, 30))
        #expect(clock("6:30pm") == Self.at(day: 2, 18, 30))
        #expect(clock("6:30 PM") == Self.at(day: 2, 18, 30))
        #expect(clock("23") == Self.at(day: 2, 23, 0))
        #expect(clock("9:05") == Self.at(day: 3, 9, 5), "past today: tomorrow")
        #expect(clock("17:17") == Self.at(day: 3, 17, 17), "42 s ago: tomorrow")
        #expect(clock("17:18") == Self.at(day: 2, 17, 18))
        #expect(clock("12am") == Self.at(day: 3, 0, 0))
        #expect(clock("12pm") == Self.at(day: 3, 12, 0))
        #expect(clock("0:00") == Self.at(day: 3, 0, 0))
        #expect(clock("18:30", now: Self.at(day: 2, 18, 30)) == Self.at(day: 3, 18, 30), "exactly now: tomorrow")
        for text in ["", "24:00", "18:60", "18:5", "18:30:00", "1830", "13pm", "0am", "abc", "6:30xm", ":30", "18:", "-1:00"] {
            #expect(clock(text) == nil, "\(text)")
        }
    }

    @Test("Separate numbers never merge into a different hold duration or clock time")
    func separatedNumbers() {
        for text in ["1 5", "1\t5m", "1h 3 0m", "1\n5", "1h r", "2 s e c"] {
            #expect(HoldInput.seconds(text) == nil, "\(text)")
        }
        for text in ["1 8", "1 8:30", "18:3 0", "6:30p m"] {
            #expect(HoldInput.clock(text, now: Self.now, calendar: Self.calendar) == nil, "\(text)")
        }
        let sent = Sent()
        let cli = runner { request in
            sent.requests.append(request)
            return CLIResponse()
        }
        #expect(cli.run(["hold", "1", "5"]).code == CLIExit.usage)
        #expect(cli.run(["hold", "until", "1", "8"]).code == CLIExit.usage)
        #expect(cli.run(["hold", "for", "for", "30m"]).code == CLIExit.usage)
        #expect(sent.requests.isEmpty)
    }

    @Test("Request and report round-trip through the CLI's JSON")
    func protocolRoundTrip() throws {
        let until = Self.at(day: 2, 18, 30)
        let requests = [
            CLIRequest(.hold, hold: .start), CLIRequest(.hold, hold: .start, seconds: 90),
            CLIRequest(.hold, hold: .start, until: until), CLIRequest(.hold, hold: .cancel), CLIRequest(.hold, hold: .status),
        ]
        for request in requests {
            let data = try CLIJSON.encoder().encode(request)
            #expect(try CLIJSON.decoder.decode(CLIRequest.self, from: data) == request)
        }
        let response = CLIResponse(hold: HoldReport(kind: "until", until: until, secondsLeft: 4338, awake: true, reason: "Awake · 1h 12m left"))
        let data = try CLIJSON.encoder().encode(response)
        #expect(try CLIJSON.decoder.decode(CLIResponse.self, from: data) == response)
        #expect(String(decoding: data, as: UTF8.self).contains(#""hold":{"#))
    }

    func runner(_ send: @escaping (CLIRequest) throws -> CLIResponse) -> CLIRunner {
        var runner = CLIRunner(send: send, fallbackFolders: { [:] }, executablePath: "/x/vigil", now: { Self.now })
        runner.calendar = Self.calendar
        return runner
    }

    final class Sent: @unchecked Sendable { var requests: [CLIRequest] = [] }

    @Test("The runner sends durations as seconds and resolved clock times; bad input exits 1 without sending")
    func runnerRequests() {
        let sent = Sent()
        let cli = runner { request in
            sent.requests.append(request)
            return CLIResponse(hold: HoldReport(kind: "untilDismissed", awake: true, reason: "Keeping Mac awake · until you stop"))
        }
        for arguments in [["hold"], ["hold", "30m"], ["hold", "1h", "30m"], ["hold", "for", "90s"], ["hold", "until", "18:30"],
                          ["hold", "--until", "6:30", "pm"], ["hold", "cancel"], ["hold", "status"]] {
            #expect(cli.run(arguments).code == CLIExit.ok, "\(arguments)")
        }
        let until = Self.at(day: 2, 18, 30)
        #expect(sent.requests == [
            CLIRequest(.hold, hold: .start), CLIRequest(.hold, hold: .start, seconds: 1800), CLIRequest(.hold, hold: .start, seconds: 5400),
            CLIRequest(.hold, hold: .start, seconds: 90), CLIRequest(.hold, hold: .start, until: until),
            CLIRequest(.hold, hold: .start, until: until), CLIRequest(.hold, hold: .cancel), CLIRequest(.hold, hold: .status),
        ])
        sent.requests = []
        let duration = cli.run(["hold", "5 parsecs"])
        #expect(duration.code == CLIExit.usage)
        #expect(duration.stderr.hasPrefix("vigil: Can’t read the duration “5 parsecs”; use 90s, 30m, 2h or 1h30m, up to 24 h\n"))
        let time = cli.run(["hold", "until", "25:00"])
        #expect(time.code == CLIExit.usage && time.stderr.hasPrefix("vigil: Can’t read the time “25:00”; use 24-hour 18:30, or 6:30pm\n"))
        #expect(cli.run(["hold", "25h"]).code == CLIExit.usage)
        #expect(cli.run(["hold", "until"]).code == CLIExit.usage)
        #expect(cli.run(["hold", "cancel", "now"]).code == CLIExit.usage)
        #expect(sent.requests.isEmpty)
        let help = cli.run(["hold", "--help"])
        #expect(help.code == CLIExit.ok && help.stdout.contains("vigil hold until <time>"))
    }

    @Test("Confirmation lines; not running: cancel exits 0, the rest exit 2; an app error exits 1")
    func runnerText() {
        let until = Self.at(day: 2, 18, 30)
        let timed = HoldReport(kind: "until", until: until, secondsLeft: 4338, awake: true, reason: "Awake · 1h 12m left")
        #expect(runner { _ in CLIResponse(hold: timed) }.run(["hold", "until", "18:30"]).stdout == "Keeping awake until 18:30 (1 h 12 min).\n")
        #expect(runner { _ in CLIResponse(hold: timed) }.run(["hold", "status"]).stdout == "Keeping awake until 18:30 (1 h 12 min left).\n")
        let short = HoldReport(kind: "until", until: Self.now.addingTimeInterval(90), secondsLeft: 90, awake: true, reason: "")
        #expect(runner { _ in CLIResponse(hold: short) }.run(["hold", "90s"]).stdout == "Keeping awake until 17:19 (1 min 30 s).\n")
        let tomorrow = HoldReport(kind: "until", until: Self.at(day: 3, 9, 5), secondsLeft: 57_438, awake: true, reason: "")
        #expect(runner { _ in CLIResponse(hold: tomorrow) }.run(["hold", "until", "9:05"]).stdout
                == "Keeping awake until tomorrow 09:05 (15 h 57 min).\n")
        let dismissed = HoldReport(kind: "untilDismissed", awake: true, reason: "Keeping Mac awake · until you stop")
        #expect(runner { _ in CLIResponse(hold: dismissed) }.run(["hold"]).stdout == "Keeping awake until you cancel (vigil hold cancel).\n")
        let paused = HoldReport(kind: "untilDismissed", awake: false, reason: "Mac can sleep · battery 10%, hold paused")
        #expect(runner { _ in CLIResponse(hold: paused) }.run(["hold"]).stdout
                == "Keeping awake until you cancel (vigil hold cancel).\nNot holding right now: Mac can sleep · battery 10%, hold paused\n")
        let automatic = HoldReport(kind: "automatic", awake: false, reason: "Sleep allowed")
        #expect(runner { _ in CLIResponse(hold: automatic) }.run(["hold", "status"]).stdout == "No hold; Vigil is on Automatic · Sleep allowed\n")
        var cancelled = automatic
        cancelled.cancelled = true
        #expect(runner { _ in CLIResponse(hold: cancelled) }.run(["hold", "cancel"]).stdout == "Hold cancelled; back to Automatic.\n")
        cancelled.cancelled = false
        #expect(runner { _ in CLIResponse(hold: cancelled) }.run(["hold", "cancel"]).stdout == "No hold to cancel; Vigil is on Automatic.\n")

        let notRunning = runner { _ in throw CLIClientError.notRunning }
        let cancel = notRunning.run(["hold", "cancel"])
        #expect(cancel.code == CLIExit.ok && cancel.stdout == "Vigil isn’t running, so there’s no hold.\n")
        for arguments in [["hold"], ["hold", "30m"], ["hold", "status"]] {
            let result = notRunning.run(arguments)
            #expect(result.code == CLIExit.notRunning && result.stderr == "vigil: Vigil isn’t running\n")
        }
        let error = runner { _ in CLIResponse(error: "The hold must end within the next 24 h") }.run(["hold", "30m"])
        #expect(error.code == CLIExit.usage && error.stderr == "vigil: The hold must end within the next 24 h\n")
    }
}

/// PS1a: `--sleep` / `--no-sleep` parsing, text and protocol compatibility.
@Suite("CLI hold --sleep")
struct CLIHoldSleepFlagTests {
    typealias P = CLIHoldParsingTests

    func runner(_ send: @escaping (CLIRequest) throws -> CLIResponse) -> CLIRunner {
        var runner = CLIRunner(send: send, fallbackFolders: { [:] }, executablePath: "/x/vigil", now: { P.now })
        runner.calendar = P.calendar
        return runner
    }

    @Test("The flag goes anywhere after hold; usage errors send nothing")
    func parsing() {
        let sent = P.Sent()
        let cli = runner { request in
            sent.requests.append(request)
            return CLIResponse(hold: HoldReport(kind: "automatic", awake: false, reason: "Sleep allowed"))
        }
        for arguments in [["hold", "30m", "--sleep"], ["hold", "--no-sleep", "1h", "30m"], ["hold", "1h", "--sleep", "30m"],
                          ["hold", "until", "6pm", "--sleep"], ["hold", "--no-sleep", "until", "18:30"]] {
            #expect(cli.run(arguments).code == CLIExit.ok, "\(arguments)")
        }
        #expect(sent.requests == [
            CLIRequest(.hold, hold: .start, seconds: 1800, sleepAtEnd: true),
            CLIRequest(.hold, hold: .start, seconds: 5400, sleepAtEnd: false),
            CLIRequest(.hold, hold: .start, seconds: 5400, sleepAtEnd: true),
            CLIRequest(.hold, hold: .start, until: P.at(day: 2, 18, 0), sleepAtEnd: true),
            CLIRequest(.hold, hold: .start, until: P.at(day: 2, 18, 30), sleepAtEnd: false),
        ])
        sent.requests = []
        let needsTimed = "vigil: --sleep and --no-sleep need a timed hold: a duration or until <time>\n"
        for arguments in [["hold", "--sleep"], ["hold", "status", "--sleep"], ["hold", "--no-sleep", "cancel"]] {
            let result = cli.run(arguments)
            #expect(result.code == CLIExit.usage && result.stderr.hasPrefix(needsTimed), "\(arguments)")
        }
        let both = cli.run(["hold", "30m", "--sleep", "--no-sleep"])
        #expect(both.code == CLIExit.usage && both.stderr.hasPrefix("vigil: Use --sleep or --no-sleep, not both\n"))
        #expect(sent.requests.isEmpty)
        #expect(cli.run(["hold", "--help"]).stdout.contains("--sleep|--no-sleep"))
    }

    @Test("Conditional lines for sleep at the end and a pending sleep")
    func text() {
        let until = P.at(day: 2, 18, 30)
        let timed = HoldReport(kind: "until", until: until, secondsLeft: 4338, awake: true, reason: "", sleepAtEnd: true, sleepPending: false)
        let line = "Sleep is on for when this hold ends, if you’re away and agents are done.\n"
        #expect(runner { _ in CLIResponse(hold: timed) }.run(["hold", "until", "18:30", "--sleep"]).stdout
                == "Keeping awake until 18:30 (1 h 12 min).\n" + line)
        #expect(runner { _ in CLIResponse(hold: timed) }.run(["hold", "status"]).stdout == "Keeping awake until 18:30 (1 h 12 min left).\n" + line)
        var off = timed
        off.sleepAtEnd = false
        #expect(runner { _ in CLIResponse(hold: off) }.run(["hold", "status"]).stdout == "Keeping awake until 18:30 (1 h 12 min left).\n")
        let pending = HoldReport(kind: "automatic", awake: true, reason: "Keeping Mac awake · 1 agent working", sleepPending: true)
        #expect(runner { _ in CLIResponse(hold: pending) }.run(["hold", "status"]).stdout
                == "No hold; Vigil is on Automatic · Keeping Mac awake · 1 agent working\nSleep is pending for when agents finish, if you’re still away.\n")
    }

    /// The 1.0 report shape, as an older CLI decodes it.
    struct OldHoldReport: Decodable, Equatable {
        var kind: String
        var until: Date?
        var secondsLeft: Int?
        var awake: Bool
        var reason: String
        var cancelled: Bool?
    }

    @Test("New fields round-trip; old JSON decodes without them; an old decoder ignores them")
    func compatibility() throws {
        let request = CLIRequest(.hold, hold: .start, seconds: 90, sleepAtEnd: true)
        #expect(try CLIJSON.decoder.decode(CLIRequest.self, from: CLIJSON.encoder().encode(request)) == request)
        let report = HoldReport(kind: "until", until: P.at(day: 2, 18, 30), secondsLeft: 60, awake: true, reason: "r",
                                sleepAtEnd: true, sleepPending: false)
        let data = try CLIJSON.encoder().encode(CLIResponse(hold: report))
        #expect(try CLIJSON.decoder.decode(CLIResponse.self, from: data).hold == report)

        let oldRequest = try CLIJSON.decoder.decode(CLIRequest.self, from: Data(#"{"command":"hold","hold":"start","seconds":90}"#.utf8))
        #expect(oldRequest == CLIRequest(.hold, hold: .start, seconds: 90) && oldRequest.sleepAtEnd == nil)
        let oldReport = try CLIJSON.decoder.decode(HoldReport.self, from: Data(#"{"kind":"automatic","awake":false,"reason":"Sleep allowed"}"#.utf8))
        #expect(oldReport.sleepAtEnd == nil && oldReport.sleepPending == nil)

        struct OldResponse: Decodable { var hold: OldHoldReport? }
        let old = try CLIJSON.decoder.decode(OldResponse.self, from: data)
        #expect(old.hold == OldHoldReport(kind: "until", until: P.at(day: 2, 18, 30), secondsLeft: 60, awake: true, reason: "r"))
    }
}

/// The app side: the CLI sets, replaces and clears the panel's hold on a running store with fake power.
@MainActor
@Suite("CLI hold service")
struct CLIHoldServiceTests {
    struct Fixture {
        let store: ThreadStore
        let service: CLIService
        let start: Date
    }

    func fixture(battery: BatteryReading? = nil) -> Fixture {
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-cli-hold"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { battery }),
                                closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }),
                                releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert), lidClosed: { false })
        store.start()
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { Date() }, probe: { _ in throw CodexUsageError.timedOut })
        let start = Date()
        let service = CLIService(threads: store, codex: codex, claude: [], accountFolders: { [:] },
                                 t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"), now: { start })
        return Fixture(store: store, service: service, start: start)
    }

    @Test("Start, replace and cancel set the panel's own hold; the status and decision follow")
    func setReplaceClear() throws {
        let f = fixture()
        defer { f.store.stop() }
        let indefinite = try #require(f.service.handle(CLIRequest(.hold, hold: .start)).hold)
        #expect(f.store.hold == .untilDismissed)
        #expect(indefinite == HoldReport(kind: "untilDismissed", awake: true, reason: "Keeping Mac awake · until you stop"))
        #expect(f.store.keepAwakeDecision.hold)

        let timed = try #require(f.service.handle(CLIRequest(.hold, hold: .start, seconds: 1800)).hold)
        #expect(f.store.hold == .until(f.start.addingTimeInterval(1800)), "replaces the indefinite hold")
        #expect(timed.kind == "until" && timed.secondsLeft == 1800 && timed.awake)

        let end = f.start.addingTimeInterval(3 * 3600)
        _ = f.service.handle(CLIRequest(.hold, hold: .start, until: end))
        #expect(f.store.hold == .until(end))
        #expect(f.service.handle(CLIRequest(.hold, hold: .status)).hold?.secondsLeft == 3 * 3600)

        let cancelled = try #require(f.service.handle(CLIRequest(.hold, hold: .cancel)).hold)
        #expect(f.store.hold == .automatic && cancelled.cancelled == true && cancelled.kind == "automatic")
        #expect(f.store.keepAwakeDecision.reason != .manual)
        #expect(f.service.handle(CLIRequest(.hold, hold: .cancel)).hold?.cancelled == false)
        // "Until lid opens" set from the panel is also a hold to cancel.
        f.store.hold = .untilLidOpens
        #expect(f.service.handle(CLIRequest(.hold, hold: .status)).hold?.kind == "untilLidOpens")
        #expect(f.service.handle(CLIRequest(.hold, hold: .cancel)).hold?.cancelled == true && f.store.hold == .automatic)
    }

    @Test("Out-of-range holds are errors and leave the current hold alone")
    func rejects() {
        let f = fixture()
        defer { f.store.stop() }
        f.store.hold = .untilDismissed
        #expect(f.service.handle(CLIRequest(.hold, hold: .start, seconds: 0)).error == "A hold lasts 1 s to 24 h")
        #expect(f.service.handle(CLIRequest(.hold, hold: .start, seconds: HoldInput.maxSeconds + 1)).error == "A hold lasts 1 s to 24 h")
        #expect(f.service.handle(CLIRequest(.hold, hold: .start, until: f.start)).error == "The hold must end within the next 24 h")
        #expect(f.service.handle(CLIRequest(.hold, hold: .start, until: f.start.addingTimeInterval(25 * 3600))).error
                == "The hold must end within the next 24 h")
        #expect(f.service.handle(CLIRequest(.hold)).error == "hold needs start, cancel or status")
        #expect(f.store.hold == .untilDismissed)
    }

    @Test("sleepAtEnd: accepted on timed starts, rejected server-side elsewhere without touching the hold")
    func sleepAtEnd() throws {
        let f = fixture()
        defer { f.store.stop() }
        f.store.hold = .untilDismissed
        let message = "--sleep and --no-sleep need a timed hold: a duration or until <time>"
        for request in [CLIRequest(.hold, hold: .start, sleepAtEnd: true), CLIRequest(.hold, hold: .status, sleepAtEnd: true),
                        CLIRequest(.hold, hold: .cancel, sleepAtEnd: false)] {
            #expect(f.service.handle(request).error == message)
        }
        #expect(f.store.hold == .untilDismissed)
        let started = try #require(f.service.handle(CLIRequest(.hold, hold: .start, seconds: 1800, sleepAtEnd: true)).hold)
        #expect(started.sleepAtEnd == true && started.sleepPending == nil && f.store.holdEndSleepOverride == true)
        let until = try #require(f.service.handle(CLIRequest(.hold, hold: .start, until: f.start.addingTimeInterval(3600), sleepAtEnd: false)).hold)
        #expect(until.sleepAtEnd == false && f.store.holdEndSleepOverride == false)
        let setting = try #require(f.service.handle(CLIRequest(.hold, hold: .start, seconds: 60)).hold)
        #expect(setting.sleepAtEnd == false && f.store.holdEndSleepOverride == nil, "a new hold drops the override; the setting is off")
        f.store.holdEndSleepEnabled = true
        #expect(f.service.handle(CLIRequest(.hold, hold: .status)).hold?.sleepAtEnd == true)
        _ = f.service.handle(CLIRequest(.hold, hold: .start))
        #expect(f.service.handle(CLIRequest(.hold, hold: .status)).hold?.sleepAtEnd == nil)
    }

    @Test("Until a clock time is accepted on the evening before clocks go back, when the next such time is 24.5 h away")
    func untilAcrossFallBack() throws {
        let calendar = CLIHoldParsingTests.calendar
        // Sat 24 Oct 2026, 18:30 in Bratislava; clocks go back at 03:00 on Sunday.
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 18, minute: 30)))
        let until = try #require(HoldInput.clock("18:00", now: now, calendar: calendar))
        #expect(until.timeIntervalSince(now) == 24.5 * 3600)
        let assertion = PowerAssertionController(operations: .init(create: { _ in (0, 7) }, rename: { _, _ in 0 }, release: { _ in 0 }))
        let store = ThreadStore(database: T3Database(databasePath: "/dev/null/vigil-cli-hold"), powerAssertion: assertion,
                                batteryMonitor: BatteryMonitor(reader: { nil }),
                                closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) }),
                                releaseSleep: ReleaseSleepController(operations: FakeReleaseSleep.inert), lidClosed: { false })
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: { Date() }, probe: { _ in throw CodexUsageError.timedOut })
        let service = CLIService(threads: store, codex: codex, claude: [], accountFolders: { [:] },
                                 t3SettingsURL: URL(fileURLWithPath: "/nonexistent/settings.json"), now: { now }, calendar: calendar)
        let response = service.handle(CLIRequest(.hold, hold: .start, until: until))
        #expect(response.error == nil)
        #expect(store.hold == .until(until))
        #expect(service.handle(CLIRequest(.hold, hold: .start, until: now.addingTimeInterval(25 * 3600 + 1))).error
                == "The hold must end within the next 24 h")
    }

    @Test("The battery cutoff still applies: a CLI hold pauses on low battery only when the setting says so")
    func batteryCutoff() throws {
        let f = fixture(battery: BatteryReading(percent: 10, isOnBatteryPower: true))
        defer { f.store.stop() }
        #expect(try #require(f.service.handle(CLIRequest(.hold, hold: .start)).hold).awake, "manual holds bypass the cutoff by default")
        f.store.manualHoldsHonorCutoff = true
        let paused = try #require(f.service.handle(CLIRequest(.hold, hold: .status)).hold)
        #expect(!paused.awake && paused.reason == "Mac can sleep · battery 10%, hold paused")
    }

    @Test("End to end over the socket: hold, change, status, cancel")
    func endToEnd() async throws {
        let f = fixture()
        defer { f.store.stop(); f.service.stop() }
        let dir = URL(fileURLWithPath: "/tmp/vigil-swarm-cli/vgl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vigil.sock")
        f.service.start(socketURL: url)
        let start = f.start
        func run(_ arguments: [String]) async -> CLIResult {
            await Task.detached {
                let client = CLISocketClient(socketURL: url)
                return CLIRunner(send: { try client.send($0) }, fallbackFolders: { [:] }, executablePath: "/x/vigil", now: { start }).run(arguments)
            }.value
        }
        let held = await run(["hold", "30m"])
        #expect(held.code == CLIExit.ok && held.stdout.hasSuffix(" (30 min).\n"))
        #expect(f.store.hold == .until(start.addingTimeInterval(1800)))
        let changed = await run(["hold"])
        #expect(changed.stdout == "Keeping awake until you cancel (vigil hold cancel).\n" && f.store.hold == .untilDismissed)
        #expect((await run(["status"])).stdout.hasPrefix("Awake: yes · Keeping Mac awake · until you stop\n"))
        #expect((await run(["hold", "cancel"])).stdout == "Hold cancelled; back to Automatic.\n")
        #expect(f.store.hold == .automatic)
        #expect((await run(["hold", "cancel"])).stdout == "No hold to cancel; Vigil is on Automatic.\n")
    }
}
