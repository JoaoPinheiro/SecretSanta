#!/usr/bin/env swift
import Foundation

// Integration tests use only Tests/Fixtures, copied into a disposable directory.
// Run from the project root: swift Tests/run.swift
struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw TestFailure(message) }
}

func execute(_ executable: URL, _ arguments: [String] = [], input: String = "") throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let stdin = Pipe()
    process.standardInput = stdin
    try process.run()
    stdin.fileHandleForWriting.write(Data(input.utf8))
    try stdin.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func runTests() throws {
    let fm = FileManager.default
    let tests = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent()
    let fixtures = tests.appendingPathComponent("Fixtures")
    for name in ["people.csv", "groups.csv", "history.csv", "saved-history.json", "matching.json", "fake-send.applescript", "check-mail-arguments.applescript", "config.json"] {
        try require(fm.isReadableFile(atPath: fixtures.appendingPathComponent(name).path),
                    "Missing required test fixture: Tests/Fixtures/\(name). Restore it before running tests.")
    }
    let temporary = fm.temporaryDirectory.appendingPathComponent("santa-tests-\(UUID().uuidString)")
    try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temporary) }
    let source = temporary.appendingPathComponent("santa.swift")
    let binary = temporary.appendingPathComponent("santa")
    try fm.copyItem(at: tests.deletingLastPathComponent().appendingPathComponent("santa.swift"), to: source)
    // The CLI executable can only reach this harmless helper, never the real Mail adapter.
    try fm.copyItem(at: fixtures.appendingPathComponent("fake-send.applescript"),
                    to: temporary.appendingPathComponent("send.applescript"))
    let compiled = try execute(URL(fileURLWithPath: "/usr/bin/xcrun"), [
        "swiftc", "-module-cache-path", temporary.appendingPathComponent("cache").path,
        source.path, "-o", binary.path,
    ])
    try require(compiled.status == 0, "Compilation failed:\n\(compiled.output)")

    let files = ["people.csv", "groups.csv", "history.csv", "config.json"]
    func reset() throws {
        for name in ["history.json", "history.json.bak"] {
            let path = temporary.appendingPathComponent(name)
            if fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
        }
        for name in files {
            let destination = temporary.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: fixtures.appendingPathComponent(name), to: destination)
        }
    }
    func replace(_ name: String, _ old: String, _ new: String) throws {
        let path = temporary.appendingPathComponent(name)
        let original = try String(contentsOf: path, encoding: .utf8)
        try require(original.contains(old), "Test fixture missing expected text: \(old)")
        try original.replacingOccurrences(of: old, with: new).write(to: path, atomically: true, encoding: .utf8)
    }
    func snapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in files where fm.fileExists(atPath: temporary.appendingPathComponent(name).path) {
            result[name] = try Data(contentsOf: temporary.appendingPathComponent(name))
        }
        return result
    }
    @discardableResult
    func check(error: String? = nil, input: String = "yes\n", arguments: [String] = []) throws -> String {
        let before = try snapshot()
        let persistedBefore = try persistedSnapshot()
        let result = try execute(binary, arguments, input: input)
        try require(result.status == (error == nil ? 0 : 1), "Unexpected exit status: \(result.output)")
        if let error { try require(result.output.contains(error), "Expected '\(error)', got: \(result.output)") }
        try require(before == snapshot(), "Input files changed.")
        if error != nil {
            try require(persistedBefore == persistedSnapshot(), "Failed import changed saved history or backup.")
        }
        return result.output
    }

    func persistedSnapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in ["history.json", "history.json.bak"] {
            let path = temporary.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: path.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                result[name] = try Data(contentsOf: path)
            }
        }
        return result
    }
    func readHistory() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: temporary.appendingPathComponent("history.json"))
        guard let records = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            throw TestFailure("Expected JSON object keyed by year.")
        }
        return records
    }
    func writeHistory(_ records: [String: [String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: temporary.appendingPathComponent("history.json"))
    }
    func importSavedFixture() throws {
        try fm.copyItem(at: fixtures.appendingPathComponent("saved-history.json"),
                        to: temporary.appendingPathComponent("history.json"))
    }

    @discardableResult
    func checkWithoutSending(error: String? = nil, input: String = "", arguments: [String] = []) throws -> String {
        try check(error: error, input: input, arguments: arguments + ["--no-email"])
    }

    let cases: [(String, () throws -> Void)] = [
        ("quoted fields, escaped quotes, BOM, and CRLF", {
            try replace("people.csv", "alex,Alex,", "alex,\"Alex, \"\"Al\"\"\nSmith\",")
            let path = temporary.appendingPathComponent("people.csv")
            let text = try String(contentsOf: path, encoding: .utf8)
            try ("\u{FEFF}" + text.replacingOccurrences(of: "\n", with: "\r\n")).write(to: path, atomically: true, encoding: .utf8)
            let output = try checkWithoutSending(arguments: ["--show-matches"])
            try require(output.contains("Alex, \"Al\"\nSmith"), output)
        }),
        ("invalid current-year import is rejected before saving", {
            try replace("history.csv", "year,giver_id,recipient_id", "year,giver_id,recipient_id\n2026,alex,alex\n2026,blair,casey\n2026,casey,blair")
            try checkWithoutSending(error: "self-assignment or reciprocal pair", arguments: ["--show-matches"])
        }),
        ("history ignores current group exclusions", {
            try importSavedFixture()
            try replace("history.json", "2023", "2026")
            try replace("groups.csv", "household-1,blair", "household-1,blair\nhousehold-1,drew")
            try checkWithoutSending()
        }),
        ("identical reimport changes neither history nor backup", {
            try importSavedFixture()
            try checkWithoutSending()
            let before = try persistedSnapshot()
            let output = try checkWithoutSending()
            try require(output.contains("History unchanged."), output)
            try require(before == persistedSnapshot(), "Identical reimport rewrote persisted files.")
        }),
        ("new year imported with exact previous-file backup", {
            try checkWithoutSending()
            let before = try Data(contentsOf: temporary.appendingPathComponent("history.json"))
            try replace("history.csv", "2024", "2022")
            try checkWithoutSending()
            let records = try readHistory()
            try require(records["2022"] != nil && records["2024"] != nil,
                        "New or previously saved year is missing.")
            try require(Data(contentsOf: temporary.appendingPathComponent("history.json.bak")) == before,
                        "Backup does not contain the exact previous history.")
        }),
        ("conflicting known assignment leaves files intact", {
            try checkWithoutSending()
            try replace("history.csv", "2025,alex,casey", "2025,alex,blair")
            try replace("history.csv", "2025,frankie,blair", "2025,frankie,casey")
            try checkWithoutSending(error: "Conflicting assignment for 'alex' in 2025")
        }),
        ("blank recipient rejected without changing saved history", {
            try checkWithoutSending()
            try replace("history.csv", "2025,alex,casey", "2025,alex,")
            try checkWithoutSending(error: "Recipient is required; historical years must be complete")
        }),
        ("existing years and delivery metadata survive import", {
            try importSavedFixture()
            let old = try readHistory()
            let oldData = try Data(contentsOf: temporary.appendingPathComponent("history.json"))
            try checkWithoutSending()
            let records = try readHistory()
            try require(NSDictionary(dictionary: records["2023"]!) == NSDictionary(dictionary: old["2023"]!),
                        "Historical year or delivery metadata changed.")
            try require(Data(contentsOf: temporary.appendingPathComponent("history.json.bak")) == oldData,
                        "Previous saved fixture was not backed up.")
        }),
        ("sent year accepts identical rows but rejects additions", {
            try importSavedFixture()
            try replace("history.csv", "year,giver_id,recipient_id\n",
                        "year,giver_id,recipient_id\n2023,alex,blair\n2023,blair,casey\n2023,casey,alex\n")
            try checkWithoutSending()
            try replace("history.csv", "2023,casey,alex\n", "2023,casey,alex\n2023,drew,ellis\n2023,ellis,frankie\n2023,frankie,drew\n")
            try checkWithoutSending(error: "Cannot modify 2023 after email sending has started")
        }),
        ("contact edits and deactivation preserve history", {
            try checkWithoutSending()
            let before = try persistedSnapshot()
            try replace("people.csv", "alex,Alex,alex@example.com,,true", "alex,Alexander,new@example.com,,false")
            try checkWithoutSending()
            try require(before == persistedSnapshot(), "Contact edits changed historical identity.")
        }),
        ("backup failure prevents history replacement", {
            try checkWithoutSending()
            try replace("history.csv", "2024", "2022")
            try fm.createDirectory(at: temporary.appendingPathComponent("history.json.bak"), withIntermediateDirectories: false)
            try checkWithoutSending(error: "Could not save history")
        }),
        ("CSV cannot extend an existing target-year draw", {
            try importSavedFixture()
            try replace("history.json", "2023", "2026")
            var records = try readHistory()
            records["2026"]?["submittedEmails"] = [] as [String]
            try writeHistory(records)
            try replace("history.csv", "year,giver_id,recipient_id\n",
                        "year,giver_id,recipient_id\n2026,drew,ellis\n2026,ellis,frankie\n2026,frankie,drew\n")
            try checkWithoutSending(error: "importing changes to it is not allowed")
        }),

        ("duplicate person", {
            try replace("people.csv", "blair,Blair", "alex,Blair")
            try check(error: "people.csv:3: Duplicate person ID")
        }),
        ("invalid active flag", {
            try replace("people.csv", ",true", ",yes")
            try check(error: "people.csv:2: active must be true or false")
        }),
        ("unknown group member", {
            try replace("groups.csv", "household-1,alex", "household-1,nobody")
            try check(error: "groups.csv:2: Unknown person ID")
        }),
        ("unknown historical recipient", {
            try replace("history.csv", "2024,alex,drew", "2024,alex,nobody")
            try check(error: "history.csv:2: Unknown recipient ID")
        }),
        ("missing historical participation", {
            try replace("history.csv", "2024,drew,blair\n", "")
            try check(error: "needs a participation row for 2024")
        }),
        ("duplicate historical recipient", {
            try replace("history.csv", "2024,blair,ellis", "2024,blair,drew")
            try check(error: "appears more than once in 2024")
        }),
        ("required input absent", {
            try fm.removeItem(at: temporary.appendingPathComponent("people.csv"))
            try check(error: "people.csv: Cannot read UTF-8 CSV")
        }),
        ("wrong field count", {
            try replace("people.csv", "alex,Alex,alex@example.com,,true", "alex,Alex")
            try check(error: "people.csv:2: Expected 5 fields")
        }),
        ("unterminated quote", {
            try replace("people.csv", "alex,Alex", "alex,\"Alex")
            try check(error: "Unterminated quoted field")
        }),
        ("incorrect header", {
            try replace("groups.csv", "group,person_id", "group,person")
            try check(error: "groups.csv:1: Expected header")
        }),
        ("malformed saved JSON is never replaced", {
            try "{ broken JSON".write(to: temporary.appendingPathComponent("history.json"), atomically: true, encoding: .utf8)
            try check(error: "Cannot load saved history")
        }),
        ("unknown saved person is rejected", {
            try importSavedFixture()
            try replace("history.json", "\"casey\"", "\"nobody\"")
            try check(error: "Unknown person IDs: nobody")
        }),
        ("saved participation and metadata are validated", {
            try importSavedFixture()
            var records = try readHistory()
            records["2023"]?["submittedEmails"] = ["gale"]
            try writeHistory(records)
            try check(error: "submittedEmails must contain unique participant IDs")
        }),
        ("incomplete saved history is rejected even before sending", {
            try importSavedFixture()
            var records = try readHistory()
            var assignments = records["2023"]?["assignments"] as! [String: String]
            assignments.removeValue(forKey: "casey")
            records["2023"]?["assignments"] = assignments
            records["2023"]?["submittedEmails"] = [] as [String]
            try writeHistory(records)
            try check(error: "Incomplete history: every participant must give and receive exactly once")
        }),
        ("unsupported arguments are rejected", {
            try check(error: "Usage: swift santa.swift [--show-matches] [--no-email] [--regenerate-matches]", arguments: ["--other"])
        }),
        ("default run imports, saves and sends after confirmation", {
            let output = try check()
            let records = try readHistory()
            try require(records["2024"] != nil && records["2025"] != nil, "Imports missing.")
            try require((records["2026"]?["submittedEmails"] as? [String])?.count == 6, "Default did not send.")
            try require(output.contains("Generated 6 matches") && output.contains("Submitted email to Alex."), output)
            try require(!output.contains(" -> ") && !output.contains("Subject:") && output.contains("[y/N]"), output)
            let before = try persistedSnapshot()
            let rerun = try check()
            try require(rerun.contains("Using 6 saved matches") && rerun.contains("Nothing to send"), rerun)
            try require(before == persistedSnapshot(), "Completed rerun changed state.")
        }),
        ("targeted and full resends preserve saved state", {
            try check()
            let before = try persistedSnapshot()
            let single = try check(arguments: ["--resend", "alex"])
            try require(single.contains("1 assignment emails are ready") && single.contains("Submitted email to Alex."), single)
            try require(before == persistedSnapshot(), "Resend changed history or backup.")
            let all = try check(arguments: ["--resend"])
            try require(all.contains("Recorded 6 submissions"), all)
            try require(before == persistedSnapshot(), "Full resend changed history.")
            let normal = try check()
            try require(normal.contains("Nothing to send"), normal)
            let cancelled = try check(input: "no\n", arguments: ["--resend", "alex"])
            try require(cancelled.contains("Sending cancelled") && !cancelled.contains("Submitted email"), cancelled)
        }),
        ("resend parses adjacent flags independently", {
            try check()
            for arguments in [["--resend", "--show-matches"], ["--show-matches", "--resend"]] {
                let output = try check(arguments: arguments)
                try require(output.contains("Recorded 6 submissions"), output)
                try require(output.components(separatedBy: " -> ").count == 7, output)
            }
            for arguments in [["--resend", "alex", "--show-matches"], ["--show-matches", "--resend", "alex"]] {
                let output = try check(arguments: arguments)
                try require(output.contains("Recorded 1 submissions") && output.contains("Submitted email to Alex."), output)
                try require(output.components(separatedBy: " -> ").count == 7, output)
            }
        }),
        ("targeted resend excludes other pending participants", {
            try check(arguments: ["--no-email"])
            let single = try check(arguments: ["--resend", "alex"])
            try require(single.contains("Recorded 1 submissions"), single)
            try require((try readHistory()["2026"]?["submittedEmails"] as? [String]) == ["alex"], "Sent to other participants.")
            let normal = try check()
            try require(normal.contains("Recorded 5 submissions"), normal)
        }),
        ("invalid resend requests fail without changing history", {
            try check(error: "No saved draw", arguments: ["--resend"])
            try check()
            let before = try persistedSnapshot()
            try check(error: "No participant with ID", arguments: ["--resend", "nobody"])
            for arguments in [["--resend", "--unknown"], ["--resend", "-x"],
                              ["--resend", ""], ["--resend", "alex", "blair"],
                              ["--resend", "alex", "--resend", "blair"],
                              ["--resend", "--resend", "alex"],
                              ["--resend-all"], ["--resend-to", "alex"]] {
                try check(error: "Usage:", arguments: arguments)
            }
            for flag in ["--no-email", "--regenerate-matches"] {
                try check(error: "cannot be combined", arguments: ["--resend", flag])
            }
            try require(before == persistedSnapshot(), "Invalid resend changed state.")
        }),
        ("decline, blank, EOF and unexpected input save but never send", {
            for input in ["no\n", "\n", "", "maybe\n"] {
                let output = try check(input: input)
                try require(output.contains("Sending cancelled"), output)
                try require((try readHistory()["2026"]?["submittedEmails"] as? [String]) == [], "Decline sent emails.")
            }
        }),
        ("no-email saves and shows matches; later run sends saved draw", {
            let output = try check(arguments: ["--show-matches", "--no-email"])
            try require(output.components(separatedBy: " -> ").count == 7, output)
            let before = try readHistory()
            try require((before["2026"]?["submittedEmails"] as? [String]) == [], "No-sending submitted emails.")
            let again = try check(arguments: ["--no-email", "--show-matches"])
            let lines: (String) -> [String] = { $0.components(separatedBy: "\n").filter { $0.contains(" -> ") } }
            try require(lines(output) == lines(again), "Show changed saved matches.")
            try check()
            let after = try readHistory()
            try require(NSDictionary(dictionary: before["2026"]?["assignments"] as! [String: String]) == NSDictionary(dictionary: after["2026"]?["assignments"] as! [String: String]), "Sending regenerated draw.")
        }),
        ("all flags regenerate saved draw and clear submissions", {
            try check()
            try replace("people.csv", "frankie,Frankie,frankie@example.com,,true", "frankie,Frankie,frankie@example.com,,false")
            let output = try check(arguments: ["--show-matches", "--regenerate-matches", "--no-email"])
            let record = try readHistory()["2026"]!
            try require(output.contains("Regenerated 5 matches"), output)
            try require((record["participants"] as? [String])?.count == 5, "Regeneration ignored active pool.")
            try require((record["submittedEmails"] as? [String]) == [], "Submission records not cleared.")
            let sent = try check()
            try require(sent.contains("Recorded 5 submissions"), sent)
        }),
        ("regenerate without no-email resends", {
            try check()
            let output = try check(arguments: ["--regenerate-matches"])
            try require(output.contains("Recorded 6 submissions"), output)
        }),
        ("failed regeneration preserves existing draw and backup", {
            try check()
            let before = try persistedSnapshot()
            for id in ["alex", "blair", "casey", "drew", "ellis", "frankie"] {
                let path = temporary.appendingPathComponent("groups.csv")
                let text = try String(contentsOf: path, encoding: .utf8)
                try (text + "all," + id + "\n").write(to: path, atomically: true, encoding: .utf8)
            }
            try check(error: "No valid draw exists", arguments: ["--regenerate-matches"])
            try require(before == persistedSnapshot(), "Failed regeneration changed state.")
        }),
        ("year and email templates come from configuration", {
            try replace("config.json", "2026", "2027")
            let output = try check(arguments: ["--no-email"])
            try require(output.contains("Generated 6 matches for 2027"), output)
            try require(try readHistory()["2027"] != nil, "Configured year ignored.")
        }),
        ("missing or invalid configuration fails before writing", {
            try replace("config.json", "2026", "26")
            try check(error: "four-digit calendar year")
            try fm.removeItem(at: temporary.appendingPathComponent("config.json"))
            try check(error: "Cannot load configuration")
        }),
    ]
    var failures = 0
    for (name, test) in cases {
        do {
            try reset()
            try test()
            print("PASS: \(name)")
        } catch {
            failures += 1
            print("FAIL: \(name): \(error)")
        }
    }
    print("\(cases.count - failures)/\(cases.count) tests passed.")
    try require(failures == 0, "\(failures) tests failed.")

    // Compile the actual production functions with a separate Swift test entrypoint.
    let matchingSource = temporary.appendingPathComponent("matching-tests.swift")
    let production = try String(contentsOf: source, encoding: .utf8)
    let workflowTests = try String(contentsOf: tests.appendingPathComponent("WorkflowTests.swift"), encoding: .utf8)
    let matchingTests = try String(contentsOf: tests.appendingPathComponent("MatchingTests.swift"), encoding: .utf8)
    try (production + "\n" + matchingTests + "\n" + workflowTests).write(to: matchingSource, atomically: true, encoding: .utf8)
    let matchingBinary = temporary.appendingPathComponent("matching-tests")
    let matchingCompile = try execute(URL(fileURLWithPath: "/usr/bin/xcrun"), [
        "swiftc", "-D", "TESTING", "-module-cache-path", temporary.appendingPathComponent("cache").path,
        matchingSource.path, "-o", matchingBinary.path,
    ])
    try require(matchingCompile.status == 0, matchingCompile.output)
    let matchingResult = try execute(matchingBinary, [fixtures.path])
    print(matchingResult.output, terminator: "")
    try require(matchingResult.status == 0, "Matching tests failed.")

    let mailSource = temporary.appendingPathComponent("mail-tests.swift")
    let mailTests = try String(contentsOf: tests.appendingPathComponent("MailTests.swift"), encoding: .utf8)
    try (production + "\n" + mailTests).write(to: mailSource, atomically: true, encoding: .utf8)
    let mailBinary = temporary.appendingPathComponent("mail-tests")
    let mailCompile = try execute(URL(fileURLWithPath: "/usr/bin/xcrun"), [
        "swiftc", "-D", "TESTING", "-module-cache-path", temporary.appendingPathComponent("cache").path,
        mailSource.path, "-o", mailBinary.path,
    ])
    try require(mailCompile.status == 0, mailCompile.output)
    let mailResult = try execute(mailBinary, [fixtures.path])
    print(mailResult.output, terminator: "")
    try require(mailResult.status == 0, "Mail tests failed.")
}

do { try runTests() }
catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
