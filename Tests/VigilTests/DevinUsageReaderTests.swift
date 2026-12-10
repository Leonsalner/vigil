import Darwin
import Foundation
import Testing
@testable import Vigil

private let fetched: UInt64 = 1_800_000_000
private let now = Date(timeIntervalSince1970: TimeInterval(fetched + 60))
private let identityStrings = ["Example User", "user@example.com", "digest-example-0001", "team-example-0001", "user-example-0001", "examplehash"]

private enum Proto {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        while value >= 0x80 { out.append(UInt8(value & 0x7f) | 0x80); value >>= 7 }
        return out + [UInt8(value)]
    }
    static func key(_ field: UInt64, _ wire: UInt64) -> [UInt8] { varint(field << 3 | wire) }
    static func uint(_ field: UInt64, _ value: UInt64) -> [UInt8] { key(field, 0) + varint(value) }
    static func bytes(_ field: UInt64, _ body: [UInt8]) -> [UInt8] { key(field, 2) + varint(UInt64(body.count)) + body }
    static func text(_ field: UInt64, _ text: String) -> [UInt8] { bytes(field, Array(text.utf8)) }
}

private func planStatus(remaining: UInt64? = 87, reset: UInt64? = fetched + 3 * 86_400, extra: [UInt8] = []) -> [UInt8] {
    var bytes = Proto.text(3, "team-example-0001")
    if let remaining { bytes += Proto.uint(15, remaining) }
    bytes += Proto.uint(16, 98)
    if let reset { bytes += Proto.uint(18, reset) }
    return bytes + extra
}

private func payload(_ plan: [UInt8] = planStatus(), extra: [UInt8] = []) -> [UInt8] {
    var bytes = Proto.text(1, "Example User") + Proto.text(2, "user@example.com")
    bytes += Proto.text(4, "user-example-0001") + Proto.bytes(13, plan)
    bytes += Proto.key(20, 1) + [1, 2, 3, 4, 5, 6, 7, 8]
    bytes += Proto.key(21, 5) + [1, 2, 3, 4]
    return bytes + extra
}

private func quoted(_ bytes: [UInt8]) -> String { "\"" + Data(bytes).base64EncodedString() + "\"" }

private func envelope(version: String = "1", fetchedAt: String = "\(fetched)", payload body: String = quoted(payload())) -> Data {
    Data(#"{"version":\#(version),"identity_digest":"digest-example-0001","fetched_at_secs":\#(fetchedAt),"payload":\#(body)}"#.utf8)
}

private func envelope(fetchedAt: UInt64, remaining: UInt64? = 87, reset: UInt64? = nil) -> Data {
    envelope(fetchedAt: "\(fetchedAt)", payload: quoted(payload(planStatus(remaining: remaining, reset: reset ?? fetchedAt + 3 * 86_400))))
}

private func rawPayload(_ bytes: [UInt8]) -> Data { envelope(payload: quoted(bytes)) }

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    private var delays: [Duration] = []

    func read(_ directory: Int32, _ name: String) throws -> Data {
        lock.withLock { names.append(name) }
        return try DevinUsageReader.readBounded(directory, name)
    }
    func slept(_ delay: Duration) { lock.withLock { delays.append(delay) } }
    var reads: [String] { lock.withLock { names } }
    var sleeps: [Duration] { lock.withLock { delays } }
    func count(_ name: String) -> Int { reads.filter { $0 == name }.count }
}

private struct DevinFixture {
    let home: URL
    var folder: URL { DevinUsageReader.folder(userHome: home) }

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vigil-devin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
    func makeFolder() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    @discardableResult
    func write(_ hash: String = "examplehash", _ data: Data, modified: Date = now) throws -> URL {
        try write(name: "user_status.\(hash).bin", data, modified: modified)
    }
    @discardableResult
    func write(name: String, _ data: Data, modified: Date = now) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }
    func reader(_ recorder: Recorder = Recorder(), sleep: DevinUsageReader.Sleeper? = nil) -> DevinUsageReader {
        DevinUsageReader(userHome: home, readFile: { try recorder.read($0, $1) }, sleep: sleep ?? { recorder.slept($0) })
    }
}

private func outcome(of data: Data, at date: Date = now) async throws -> DevinUsageOutcome {
    let fixture = try DevinFixture()
    defer { fixture.remove() }
    try fixture.makeFolder()
    try fixture.write("examplehash", data)
    return await fixture.reader().read(now: date)
}

private func reading(_ outcome: DevinUsageOutcome) -> DevinUsageReading? {
    if case .reading(let reading) = outcome { reading } else { nil }
}

private func containsString(_ value: Any) -> Bool {
    if value is String || value is Substring || value is Character { return true }
    return Mirror(reflecting: value).children.contains { containsString($0.value) }
}

@Suite("Devin cache reader")
struct DevinUsageReaderTests {
    @Test("A missing folder reads as not set up; an empty folder as no reading")
    func missingAndEmpty() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        let reader = fixture.reader()
        #expect(await reader.read(now: now) == .notSetUp)
        try FileManager.default.createDirectory(at: fixture.folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(await reader.read(now: now) == .notSetUp)
        try fixture.makeFolder()
        #expect(await reader.read(now: now) == .noReading)
    }

    @Test("Only regular non-symlink user_status.*.bin files are candidates")
    func candidateRules() async throws {
        let fm = FileManager.default
        let outside = try DevinFixture()
        defer { outside.remove() }
        try outside.makeFolder()
        let target = try outside.write("outside", envelope(fetchedAt: fetched + 100, remaining: 10))

        // A symlinked devin folder, then a symlinked cli folder, read as not set up.
        let linked = try DevinFixture()
        defer { linked.remove() }
        try fm.createDirectory(at: linked.home.appendingPathComponent(".cache"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linked.home.appendingPathComponent(".cache/devin"), withDestinationURL: outside.home.appendingPathComponent(".cache/devin"))
        #expect(await linked.reader().read(now: now) == .notSetUp)
        try fm.removeItem(at: linked.home.appendingPathComponent(".cache/devin"))
        try fm.createDirectory(at: linked.home.appendingPathComponent(".cache/devin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linked.folder, withDestinationURL: outside.folder)
        #expect(await linked.reader().read(now: now) == .notSetUp)

        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        let longest = String(repeating: "aZ09_-", count: 21) + "ab"
        try fixture.write(longest, envelope(fetchedAt: fetched, remaining: 50), modified: now.addingTimeInterval(-600))
        let ignored = envelope(fetchedAt: fetched + 100, remaining: 10)
        try fm.createSymbolicLink(at: fixture.folder.appendingPathComponent("user_status.link.bin"), withDestinationURL: target)
        try fm.createDirectory(at: fixture.folder.appendingPathComponent("user_status.dir.bin"), withIntermediateDirectories: true)
        for name in ["user_status..bin", "user_status.a b.bin", "user_status.a.b.bin", "user_status.x.json", "status.x.bin",
                     "user_status.x.bin.tmp", "user_status.\(String(repeating: "a", count: 129)).bin"] {
            try fixture.write(name: name, ignored)
        }
        var big = ignored
        big.append(Data(repeating: 0x20, count: DevinUsageReader.maxBytes + 1 - big.count))
        try fixture.write("big", big)
        let recorder = Recorder()
        let result = await fixture.reader(recorder).read(now: now)
        #expect(reading(result)?.weekly?.usedPercent == 50)
        #expect(recorder.reads == ["user_status.\(longest).bin"])

        // Only the 512 newest by modification date are considered.
        let many = try DevinFixture()
        defer { many.remove() }
        try many.makeFolder()
        let base = now.addingTimeInterval(-10_000)
        try many.write("oldest", envelope(fetchedAt: fetched + 1_000, remaining: 10), modified: base)
        for index in 1...512 {
            try many.write("file\(index)", envelope(fetchedAt: fetched + UInt64(index), remaining: 50), modified: base.addingTimeInterval(Double(index)))
        }
        let manyRecorder = Recorder()
        let manyResult = await many.reader(manyRecorder).read(now: now.addingTimeInterval(2_000))
        #expect(reading(manyResult)?.fetchedAt == Date(timeIntervalSince1970: TimeInterval(fetched + 512)))
        #expect(manyRecorder.count("user_status.oldest.bin") == 0)
        #expect(manyRecorder.reads.count == 512)
    }

    @Test("The newest fetched_at_secs wins regardless of file name or modification order")
    func newestFetchedWins() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        try fixture.write("zzz", envelope(fetchedAt: fetched + 10, remaining: 80), modified: now)
        try fixture.write("mmm", envelope(fetchedAt: fetched + 20, remaining: 70), modified: now.addingTimeInterval(-100))
        try fixture.write("aaa", envelope(fetchedAt: fetched + 30, remaining: 40), modified: now.addingTimeInterval(-200))
        let result = await fixture.reader().read(now: now)
        #expect(reading(result)?.fetchedAt == Date(timeIntervalSince1970: TimeInterval(fetched + 30)))
        #expect(reading(result)?.weekly?.usedPercent == 60)

        // Equal fetched_at_secs break by file name, never by listing order.
        try fixture.write("aab", envelope(fetchedAt: fetched + 30, remaining: 30), modified: now.addingTimeInterval(-300))
        #expect(reading(await fixture.reader().read(now: now))?.weekly?.usedPercent == 70)
    }

    @Test("Weekly used is 100 minus field 15; the reset is field 18")
    func weeklyFields() async throws {
        let reset = fetched + 3 * 86_400
        let result = try await outcome(of: envelope(fetchedAt: fetched, remaining: 87, reset: reset))
        let fetchedAt = Date(timeIntervalSince1970: TimeInterval(fetched))
        #expect(result == .reading(DevinUsageReading(
            fetchedAt: fetchedAt,
            weekly: UsageWindow(durationMinutes: 10_080, usedPercent: 13, resetsAt: Date(timeIntervalSince1970: TimeInterval(reset)), observedAt: fetchedAt),
            weeklyReported: true
        )))
        #expect(reading(try await outcome(of: envelope(fetchedAt: fetched, remaining: 0)))?.weekly?.usedPercent == 100)
        #expect(reading(try await outcome(of: envelope(fetchedAt: fetched, remaining: 100)))?.weekly?.usedPercent == 0)

        let noReset = reading(try await outcome(of: rawPayload(payload(planStatus(remaining: 96, reset: nil)))))
        #expect(noReset?.weekly?.usedPercent == 4)
        #expect(noReset?.weekly?.resetsAt == nil)
        #expect(noReset?.weeklyReported == true)
    }

    @Test("Standard base64 with and without padding decodes; non-standard characters and 4k+1 lengths fail closed")
    func base64Rules() async throws {
        for extra in 0..<3 {
            let bytes = payload(extra: Array(repeating: Proto.uint(1, 0), count: extra).flatMap { $0 })
            let padded = Data(bytes).base64EncodedString()
            let stripped = String(padded.reversed().drop { $0 == "=" }.reversed())
            #expect(DevinUsageReader.decodeBase64(padded) == Data(bytes))
            #expect(DevinUsageReader.decodeBase64(stripped) == Data(bytes))
            #expect(DevinUsageReader.parse(envelope(payload: "\"\(padded)\"")) != .unrecognized)
            #expect(DevinUsageReader.parse(envelope(payload: "\"\(stripped)\"")) != .unrecognized)
        }
        #expect(DevinUsageReader.decodeBase64("") == Data())
        #expect(DevinUsageReader.decodeBase64("+/8=") == Data([0xfb, 0xff]))
        for bad in ["-_8=", "AAAAA", "AA=", "AA===", "A===", "AA=A", "=AAA", "AA\nAA", "AA AA", "AAA\t", "AÅAA", "AAAA%"] {
            #expect(DevinUsageReader.decodeBase64(bad) == nil, Comment(rawValue: bad))
        }
        #expect(DevinUsageReader.decodeBase64("AAA") == Data([0, 0]))
        let valid = Data(payload()).base64EncodedString()
        let fourKPlusOne = String(valid.reversed().drop { $0 == "=" }.reversed()).padding(toLength: 4 * ((valid.count + 3) / 4) + 1, withPad: "A", startingAt: 0)
        #expect(fourKPlusOne.count % 4 == 1)
        #expect(DevinUsageReader.parse(envelope(payload: "\"\(fourKPlusOne)\"")) == .unrecognized)
        #expect(DevinUsageReader.parse(envelope(payload: "\"-\(valid.dropFirst())\"")) == .unrecognized)
        #expect(DevinUsageReader.parse(envelope(payload: "\"\(valid.prefix(8))\\n\(valid.dropFirst(8))\"")) == .unrecognized)
        #expect(try await outcome(of: envelope(payload: "\"\(valid.prefix(8)) \(valid.dropFirst(8))\"")) == .failed(.unrecognized))
    }

    @Test("An absent weekly remaining with a reset is used up (zero is omitted on the wire)")
    func weeklyRemainingOmittedAtZero() async throws {
        let reset = fetched + 3 * 86_400
        let data = rawPayload(payload(planStatus(remaining: nil, reset: reset)))
        #expect(DevinUsageReader.parse(data) == .weekly(fetchedAtSecs: fetched, remaining: 0, resetsAtSecs: reset))
        let result = reading(try await outcome(of: data))
        #expect(result?.weekly?.usedPercent == 100)
        #expect(result?.weekly?.resetsAt == Date(timeIntervalSince1970: TimeInterval(reset)))
        #expect(result?.weeklyReported == true)
    }

    @Test("An absent weekly remaining with no reset is not reported, never zero")
    func weeklyNotReported() async throws {
        let data = rawPayload(payload(planStatus(remaining: nil, reset: nil)))
        #expect(DevinUsageReader.parse(data) == .weeklyNotReported(fetchedAtSecs: fetched))
        let result = reading(try await outcome(of: data))
        #expect(result?.fetchedAt == Date(timeIntervalSince1970: TimeInterval(fetched)))
        #expect(result?.weekly == nil)
        #expect(result?.weeklyReported == false)
    }

    @Test("Envelope changes read as unrecognized")
    func envelopeChanges() async throws {
        let body = quoted(payload())
        let cases: [(String, Data)] = [
            ("version 2", envelope(version: "2")),
            ("version string", envelope(version: #""1""#)),
            ("version fraction", envelope(version: "1.5")),
            ("version boolean", envelope(version: "true")),
            ("version empty", envelope(version: #""""#)),
            ("version missing", Data(#"{"fetched_at_secs":\#(fetched),"payload":\#(body)}"#.utf8)),
            ("fetched missing", Data(#"{"version":1,"payload":\#(body)}"#.utf8)),
            ("fetched zero", envelope(fetchedAt: "0")),
            ("fetched negative", envelope(fetchedAt: "-5")),
            ("fetched fraction", envelope(fetchedAt: "\(fetched).5")),
            ("fetched boolean", envelope(fetchedAt: "true")),
            ("fetched string", envelope(fetchedAt: "\"\(fetched)\"")),
            ("fetched null", envelope(fetchedAt: "null")),
            ("payload missing", Data(#"{"version":1,"fetched_at_secs":\#(fetched)}"#.utf8)),
            ("payload number", envelope(payload: "123")),
            ("payload object", envelope(payload: "{}")),
            ("payload invalid", envelope(payload: #""!!!!""#)),
            ("top-level array", Data("[\(String(decoding: envelope(), as: UTF8.self))]".utf8)),
            ("top-level string", Data(#""user_status""#.utf8)),
            ("not JSON", Data("version=1".utf8)),
        ]
        for (name, data) in cases {
            #expect(DevinUsageReader.parse(data) == .unrecognized, Comment(rawValue: name))
            #expect(try await outcome(of: data) == .failed(.unrecognized), Comment(rawValue: name))
        }

        let limit = UInt64(now.timeIntervalSince1970) + 300
        #expect(reading(try await outcome(of: envelope(fetchedAt: limit)))?.fetchedAt == Date(timeIntervalSince1970: TimeInterval(limit)))
        #expect(try await outcome(of: envelope(fetchedAt: limit + 1)) == .failed(.unrecognized))
    }

    @Test("Malformed protobuf reads as unrecognized")
    func malformedProtobuf() {
        let plan = Proto.bytes(13, planStatus())
        let cases: [(String, [UInt8])] = [
            ("field 0", [0x00, 0x01] + plan),
            ("field 0 inside 13", Proto.bytes(13, planStatus(extra: [0x00, 0x01]))),
            ("truncated varint value", plan + Proto.key(1, 0) + [0x80]),
            ("truncated varint key", plan + [0x80]),
            ("11-byte varint", plan + Proto.key(1, 0) + Array(repeating: 0x80, count: 10) + [0x01]),
            ("10th byte overflow", plan + Proto.key(1, 0) + Array(repeating: 0xff, count: 9) + [0x02]),
            ("11-byte key", plan + Array(repeating: 0x80, count: 10) + [0x01, 0x00]),
            ("length overrun", plan + Proto.key(2, 2) + Proto.varint(100) + [1, 2, 3]),
            ("length overrun inside 13", Proto.bytes(13, planStatus(extra: Proto.key(2, 2) + Proto.varint(5)))),
            ("13 overruns payload", Proto.key(13, 2) + Proto.varint(1_000) + planStatus()),
            ("fixed64 truncated", plan + Proto.key(20, 1) + [1, 2, 3]),
            ("fixed32 truncated", plan + Proto.key(21, 5) + [1, 2]),
            ("wire type 3", plan + Proto.key(5, 3)),
            ("wire type 4", plan + Proto.key(5, 4)),
            ("wire type 6", plan + Proto.key(5, 6) + [0]),
            ("wire type 7", plan + Proto.key(5, 7) + [0]),
            ("wire type 3 inside 13", Proto.bytes(13, planStatus(extra: Proto.key(5, 3)))),
            ("field 13 missing", Proto.text(1, "Example User") + Proto.bytes(12, planStatus())),
            ("empty payload", []),
            ("field 13 varint", Proto.uint(13, 5)),
            ("field 13 fixed64", Proto.key(13, 1) + Array(repeating: 0, count: 8)),
            ("field 13 fixed32", Proto.key(13, 5) + Array(repeating: 0, count: 4)),
            ("field 13 repeated", plan + plan),
            ("15 length-delimited", Proto.bytes(13, planStatus(remaining: nil) + Proto.bytes(15, [87]))),
            ("15 fixed32", Proto.bytes(13, planStatus(remaining: nil) + Proto.key(15, 5) + [87, 0, 0, 0])),
            ("18 fixed64", Proto.bytes(13, planStatus(reset: nil) + Proto.key(18, 1) + Array(repeating: 0, count: 8))),
            ("18 length-delimited", Proto.bytes(13, planStatus(reset: nil) + Proto.bytes(18, [1]))),
            ("duplicate 15", Proto.bytes(13, planStatus(extra: Proto.uint(15, 87)))),
            ("duplicate 18", Proto.bytes(13, planStatus(extra: Proto.uint(18, fetched + 3 * 86_400)))),
            ("15 over 100", Proto.bytes(13, planStatus(remaining: 101))),
            ("15 huge", Proto.bytes(13, planStatus(remaining: .max))),
        ]
        for (name, bytes) in cases {
            #expect(DevinUsageReader.parse(rawPayload(bytes)) == .unrecognized, Comment(rawValue: name))
        }

        // The longest valid varint is accepted and skipped.
        let maxVarint = plan + Proto.key(1, 0) + Array(repeating: 0xff, count: 9) + [0x01]
        #expect(DevinUsageReader.parse(rawPayload(maxVarint)) != .unrecognized)
    }

    @Test("An inconsistent reset reads as unrecognized")
    func inconsistentReset() {
        let window: UInt64 = 7 * 86_400 + 3_600
        for reset in [fetched, fetched - 1, 0, fetched + window + 1, .max] {
            #expect(DevinUsageReader.parse(envelope(fetchedAt: fetched, reset: reset)) == .unrecognized, Comment(rawValue: "\(reset)"))
        }
        for reset in [fetched + 1, fetched + window] {
            #expect(DevinUsageReader.parse(envelope(fetchedAt: fetched, reset: reset)) == .weekly(fetchedAtSecs: fetched, remaining: 87, resetsAtSecs: reset))
        }
        #expect(DevinUsageReader.parse(rawPayload(payload(planStatus(remaining: nil, reset: fetched)))) == .unrecognized)
    }

    @Test("Unrelated fields, including identity-like strings, are skipped and never surface")
    func identityNeverSurfaces() async throws {
        let extra = Proto.text(40, "Example User") + Proto.bytes(41, Proto.text(1, "user@example.com"))
        let result = try await outcome(of: rawPayload(payload(planStatus(extra: Proto.text(5, "user@example.com")), extra: extra)))
        let value = try #require(reading(result))
        #expect(value.weekly?.usedPercent == 13)
        let notReported = try #require(reading(try await outcome(of: rawPayload(payload(planStatus(remaining: nil, reset: nil))))))
        let failure = try await outcome(of: envelope(version: "2"))

        let values: [Any] = [value, notReported, DevinUsageError.unrecognized, DevinUsageError.weeklyNotReported, DevinUsageError.unreadable]
        for item in values { #expect(!containsString(item), Comment(rawValue: "\(type(of: item))")) }
        for item in [result, .reading(notReported), failure, .notSetUp, .noReading] as [DevinUsageOutcome] {
            for text in [String(describing: item), String(reflecting: item), "\(item)"] {
                for identity in identityStrings { #expect(!text.contains(identity)) }
            }
        }
    }

    @Test("An invalid newest file retries that file once, never falling back to an older valid file")
    func retryNewestOnly() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        try fixture.write("older", envelope(fetchedAt: fetched, remaining: 50), modified: now.addingTimeInterval(-600))
        let newest = try fixture.write("newest", Data(#"{"version":1,"fetched_at"#.utf8), modified: now)

        let recorder = Recorder()
        #expect(await fixture.reader(recorder).read(now: now) == .failed(.unrecognized))
        #expect(recorder.sleeps == [.milliseconds(25)])
        #expect(recorder.count("user_status.newest.bin") == 2)

        // A write that completes during the pause is read on the retry.
        let completed = envelope(fetchedAt: fetched + 5, remaining: 20)
        let retried = Recorder()
        let reader = fixture.reader(retried) { _ in
            try? completed.write(to: newest)
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newest.path)
        }
        #expect(reading(await reader.read(now: now))?.weekly?.usedPercent == 80)
        #expect(retried.count("user_status.newest.bin") == 2)

        // An invalid older file is ignored without any pause.
        try fixture.write("older", Data("{}".utf8), modified: now.addingTimeInterval(-600))
        let quiet = Recorder()
        #expect(reading(await fixture.reader(quiet).read(now: now))?.weekly?.usedPercent == 80)
        #expect(quiet.sleeps.isEmpty)

        // A newest file that cannot be opened reads as unreadable after its one retry.
        let blocked = Recorder()
        let unreadable = DevinUsageReader(userHome: fixture.home, readFile: { directory, name in
            _ = try blocked.read(directory, name)
            if name == "user_status.newest.bin" { throw CocoaError(.fileReadNoPermission) }
            return try DevinUsageReader.readBounded(directory, name)
        }, sleep: { blocked.slept($0) })
        #expect(await unreadable.read(now: now) == .failed(.unreadable))
        #expect(blocked.sleeps == [.milliseconds(25)])
    }

    @Test("Unchanged files are not parsed again, while future-timestamp checks still use current now")
    func memoisedParse() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        let url = try fixture.write("examplehash", envelope(fetchedAt: fetched, remaining: 87))
        let recorder = Recorder()
        let reader = fixture.reader(recorder)
        let early = Date(timeIntervalSince1970: TimeInterval(fetched) - 400)
        #expect(await reader.read(now: early) == .failed(.unrecognized))
        #expect(recorder.reads.count == 2)
        #expect(reading(await reader.read(now: now))?.weekly?.usedPercent == 13)
        #expect(reading(await reader.read(now: now))?.weekly?.usedPercent == 13)
        #expect(recorder.reads.count == 2)

        await reader.clearCache()
        #expect(reading(await reader.read(now: now))?.weekly?.usedPercent == 13)
        #expect(recorder.reads.count == 3)

        try envelope(fetchedAt: fetched + 1, remaining: 40).write(to: url)
        #expect(reading(await reader.read(now: now))?.weekly?.usedPercent == 60)
        #expect(recorder.reads.count == 4)
    }

    @Test("A read cancelled during the retry pause does not reopen the file")
    func cancelledRetry() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        try fixture.write("examplehash", Data("{}".utf8))
        let recorder = Recorder()
        let reader = fixture.reader(recorder) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { await reader.read(now: now) }
        _ = await task.value
        #expect(recorder.reads.count == 1)
    }

    @Test("A cache folder swapped for a symlink during the retry pause is not followed")
    func folderSwappedDuringRetry() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        try fixture.write("examplehash", Data("{}".utf8))
        let outside = fixture.home.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try envelope().write(to: outside.appendingPathComponent("user_status.examplehash.bin"))
        let folder = fixture.folder
        let reader = fixture.reader { _ in
            try? FileManager.default.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent("old"))
            try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        }
        #expect(await reader.read(now: now) == .failed(.unrecognized))
    }

    @Test("A cache file replaced with a FIFO after listing does not wait for a writer")
    func fifoReplacement() async throws {
        let fixture = try DevinFixture()
        defer { fixture.remove() }
        try fixture.makeFolder()
        let file = try fixture.write("examplehash", envelope())
        let fifo = fixture.folder.appendingPathComponent("replacement")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let reader = DevinUsageReader(userHome: fixture.home, readFile: { directory, name in
            guard rename(fifo.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return try DevinUsageReader.readBounded(directory, name)
        }, sleep: { _ in })
        let unblockedReader = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                #expect(await reader.read(now: now) == .failed(.unreadable))
                return false
            }
            group.addTask {
                // Release a blocked reader so the test can report the regression.
                while !Task.isCancelled {
                    let type = (try? FileManager.default.attributesOfItem(atPath: file.path)[.type]) as? FileAttributeType
                    if let type, type != .typeRegular {
                        let writer = open(file.path, O_WRONLY | O_NONBLOCK)
                        if writer >= 0 {
                            close(writer)
                            return true
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(2))
                }
                return false
            }
            let first = await group.next()
            group.cancelAll()
            let second = await group.next()
            return first == true || second == true
        }
        #expect(unblockedReader == false)
    }
}

@Suite("Devin live cache")
struct DevinLiveCacheTests {
    private struct LiveEnvelope: Decodable {
        let version: Int?
        let fetchedAtSecs: Int64
        let payload: String?
        enum CodingKeys: String, CodingKey { case version, fetchedAtSecs = "fetched_at_secs", payload }
    }

    @Test(
        "The real Devin cache reports quota fields with the expected wire types",
        .enabled(if: ProcessInfo.processInfo.environment["VIGIL_LIVE_DEVIN"] == "1")
    )
    func realCache() throws {
        let checkedAt = Date()
        let folder = DevinUsageReader.folder(userHome: FileManager.default.homeDirectoryForCurrentUser)
        let directory = DevinUsageReader.openFolder(folder)
        defer { if let directory { close(directory) } }
        let candidates = directory.flatMap(DevinUsageReader.candidates(in:)) ?? []
        print("LIVE_DEVIN candidates=\(candidates.count)")
        let envelopes = candidates.compactMap { candidate -> LiveEnvelope? in
            guard let directory, let data = try? DevinUsageReader.readBounded(directory, candidate.name) else { return nil }
            return try? JSONDecoder().decode(LiveEnvelope.self, from: data)
        }
        guard let winner = envelopes.max(by: { $0.fetchedAtSecs < $1.fetchedAtSecs }) else { return }
        print("LIVE_DEVIN winnerAgeSeconds=\(Int(checkedAt.timeIntervalSince1970) - Int(winner.fetchedAtSecs))")
        print("LIVE_DEVIN versionMatches=\(winner.version == 1 ? "yes" : "no")")

        guard let payload = winner.payload.flatMap(DevinUsageReader.decodeBase64) else {
            print("LIVE_DEVIN field13=unknown")
            return
        }
        let bytes = [UInt8](payload)
        var plan: DevinUsageReader.ProtoValue?
        _ = DevinUsageReader.walk(bytes, bytes.indices) { field, value in
            if field == 13, plan == nil { plan = value }
            return true
        }
        guard let plan else {
            print("LIVE_DEVIN field13=absent")
            return
        }
        print("LIVE_DEVIN field13=present wireType=\(plan.wireType)")
        guard case .bytes(let range) = plan else { return }
        var remaining: DevinUsageReader.ProtoValue?, reset: DevinUsageReader.ProtoValue?
        _ = DevinUsageReader.walk(bytes, range) { field, value in
            if field == 15, remaining == nil { remaining = value }
            if field == 18, reset == nil { reset = value }
            return true
        }
        print("LIVE_DEVIN field15WireType=\(remaining.map { "\($0.wireType)" } ?? "absent") field18WireType=\(reset.map { "\($0.wireType)" } ?? "absent")")
        if case .varint(let value) = remaining {
            print("LIVE_DEVIN field15=\(value) usedPercent=\(value <= 100 ? "\(100 - value)" : "out of range")")
        }
        if case .varint(let value) = reset, value <= UInt64(Int64.max) {
            print("LIVE_DEVIN field18=\(Date(timeIntervalSince1970: TimeInterval(value)).ISO8601Format())")
        }
    }
}
