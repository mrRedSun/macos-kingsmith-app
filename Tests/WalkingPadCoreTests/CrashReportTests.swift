import Foundation
import Testing
@testable import WalkingPadCore

struct CrashReportTests {
    static let bundleID = "app.walkingpad.native"

    /// The shape macOS writes: a JSON header line, then the JSON body (trimmed to the fields read).
    static func ips(bundleID: String = bundleID, bugType: String = "309") -> String {
        let header = """
        {"app_name":"WalkingPad","timestamp":"2026-12-04 00:11:37.00 +0200","app_version":"0.2.1",\
        "build_version":"4","bug_type":"\(bugType)","os_version":"macOS 27.2.1 (26B131)",\
        "bundleID":"\(bundleID)","name":"WalkingPad","incident_id":"00000000-0000-0000-0000-000000000000"}
        """
        let body = """
        {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},\
        "asi":{"libswiftCore.dylib":["Fatal error: Index out of range"]},\
        "faultingThread":1,\
        "threads":[{"frames":[]},{"queue":"com.apple.root.user-interactive-qos.overcommit","frames":[\
        {"imageIndex":1,"symbol":"_dispatch_assert_queue_fail"},\
        {"imageIndex":0,"symbol":"closure #4 in AppModel.init()"},\
        {"imageIndex":0,"symbol":"AppModel.init()"},\
        {"imageIndex":2,"imageOffset":255}]}],\
        "usedImages":[{"name":"WalkingPad","path":"/Users/someone/Applications/WalkingPad.app/Contents/MacOS/WalkingPad"},\
        {"name":"libdispatch.dylib","path":"/usr/lib/system/libdispatch.dylib"},{"path":"/private/unnamed"}]}
        """
        return header + "\n" + body
    }

    static func report(_ text: String = ips()) -> CrashReport? {
        CrashReport(ips: text, file: URL(filePath: "/tmp/WalkingPad.ips"), date: Date(timeIntervalSince1970: 0),
                    bundleID: bundleID)
    }

    @Test func readsTheCrashedThread() throws {
        let report = try #require(Self.report())
        #expect(report.appVersion == "0.2.1 (4)")
        #expect(report.osVersion == "macOS 27.2.1 (26B131)")
        #expect(report.exception == "EXC_BREAKPOINT (SIGTRAP)")
        #expect(report.messages == ["Fatal error: Index out of range"])
        #expect(report.thread == "com.apple.root.user-interactive-qos.overcommit")
        #expect(report.frames == ["libdispatch.dylib  _dispatch_assert_queue_fail",
                                  "WalkingPad  closure #4 in AppModel.init()",
                                  "WalkingPad  AppModel.init()",
                                  "???  0xff"])
        #expect(report.appFrame == "closure #4 in AppModel.init()")
        #expect(report.issueTitle == "Crash: EXC_BREAKPOINT (SIGTRAP) in closure #4 in AppModel.init()")
    }

    @Test func ignoresOtherAppsAndNonCrashReports() {
        #expect(Self.report(Self.ips(bundleID: "com.example.other")) == nil)
        #expect(Self.report(Self.ips(bugType: "288")) == nil)
        #expect(Self.report("not a report") == nil)
    }

    @Test func issueLeavesOutPathsAndIdentifiers() throws {
        let body = try #require(Self.report()).issueBody()
        #expect(body.contains("WalkingPad 0.2.1 (4) quit unexpectedly on macOS 27.2.1 (26B131)."))
        #expect(body.contains("**Message:** Fatal error: Index out of range"))
        #expect(!body.contains("/Users/") && !body.contains("incident"))
    }

    @Test func issueStackIsCut() throws {
        var report = try #require(Self.report())
        report.frames = (1...30).map { "WalkingPad  f\($0)" }
        let body = report.issueBody(maxFrames: 25)
        #expect(body.contains("WalkingPad  f25") && !body.contains("WalkingPad  f26"))
        #expect(body.contains("… 5 more frames"))
    }

    @Test func issueURLKeepsPlusSignsAndAmpersands() throws {
        var report = try #require(Self.report())
        report.messages = ["a + b & c = d"]
        let url = try #require(report.issueURL(repository: URL(string: "https://github.com/owner/repo")!))
        #expect(url.absoluteString.hasPrefix("https://github.com/owner/repo/issues/new?title=Crash"))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.map(\.name) == ["title", "body"])
        #expect(items[1].value?.contains("**Message:** a + b & c = d") == true)
    }

    @Test func findsNewReportsNewestFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("walkingpad-crashes-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ name: String, _ text: String, at date: Date) throws {
            let url = directory.appendingPathComponent(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let seen = Date(timeIntervalSince1970: 1_000_000)
        try write("WalkingPad-old.ips", Self.ips(), at: seen)
        try write("WalkingPad-a.ips", Self.ips(), at: seen.addingTimeInterval(60))
        try write("WalkingPad-b.ips", Self.ips(), at: seen.addingTimeInterval(120))
        try write("Other-c.ips", Self.ips(bundleID: "com.example.other"), at: seen.addingTimeInterval(180))
        try write("WalkingPad-d.txt", Self.ips(), at: seen.addingTimeInterval(240))
        let found = CrashReport.reports(in: directory, bundleID: Self.bundleID, after: seen)
        #expect(found.map(\.file.lastPathComponent) == ["WalkingPad-b.ips", "WalkingPad-a.ips"])
    }
}
