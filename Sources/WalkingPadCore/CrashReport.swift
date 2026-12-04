import Foundation

/// A crash of this app, read from the report macOS writes to `~/Library/Logs/DiagnosticReports`.
/// Keeps only what's needed to describe the crash in an issue: versions, the exception, and the
/// crashed thread's symbols. Paths, user names, and device identifiers are left out.
public struct CrashReport: Equatable, Sendable {
    public var file: URL
    /// When macOS wrote the report, a moment after the crash.
    public var date: Date
    public var appVersion: String
    public var osVersion: String
    /// For example `EXC_BREAKPOINT (SIGTRAP)`.
    public var exception: String
    /// Messages the runtime left, such as a Swift `Fatal error: …` line.
    public var messages: [String]
    /// The dispatch queue or name of the crashed thread, when it has one.
    public var thread: String?
    /// The crashed thread's stack, innermost first, as `image  symbol`.
    public var frames: [String]
    /// The innermost frame in the app's own code, which names the crash best.
    public var appFrame: String?

    /// Parses an `.ips` report: one JSON header line, then the JSON body. Returns nil for
    /// anything that isn't a crash of the app with `bundleID`.
    public init?(ips: String, file: URL, date: Date, bundleID: String) {
        let parts = ips.split(separator: "\n", maxSplits: 1)
        guard parts.count == 2,
              let header = try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any],
              header["bug_type"] as? String == "309", header["bundleID"] as? String == bundleID
        else { return nil }
        self.file = file
        self.date = date
        let build = (header["build_version"] as? String).map { " (\($0))" } ?? ""
        appVersion = (header["app_version"] as? String ?? "unknown") + build
        osVersion = header["os_version"] as? String ?? "unknown"
        let exception = body["exception"] as? [String: Any]
        self.exception = [exception?["type"] as? String, (exception?["signal"] as? String).map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
        messages = (body["asi"] as? [String: [String]] ?? [:]).sorted { $0.key < $1.key }.flatMap(\.value)

        let threads = body["threads"] as? [[String: Any]] ?? []
        let crashed = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
        thread = crashed?["queue"] as? String ?? crashed?["name"] as? String
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let appName = header["app_name"] as? String
        var frames: [String] = [], appFrame: String?
        for frame in crashed?["frames"] as? [[String: Any]] ?? [] {
            let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil }
            let symbol = frame["symbol"] as? String
                ?? (frame["imageOffset"] as? Int).map { "0x" + String($0, radix: 16) } ?? "?"
            if appFrame == nil, image != nil, image == appName { appFrame = symbol }
            frames.append("\(image ?? "???")  \(symbol)")
        }
        self.frames = frames
        self.appFrame = appFrame
    }

    /// Crash reports for `bundleID` in `directory` written after `date`, newest first.
    public static func reports(in directory: URL, bundleID: String, after date: Date) -> [CrashReport] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.compactMap { file -> CrashReport? in
            guard file.pathExtension == "ips",
                  let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  written > date, let text = try? String(contentsOf: file, encoding: .utf8)
            else { return nil }
            return CrashReport(ips: text, file: file, date: written, bundleID: bundleID)
        }
        .sorted { $0.date > $1.date }
    }

    public var issueTitle: String {
        "Crash: \(exception.isEmpty ? "unknown exception" : exception)" + (appFrame.map { " in \($0)" } ?? "")
    }

    /// The issue text; the stack is cut to `maxFrames` so the link stays a usable length.
    public func issueBody(maxFrames: Int = 25) -> String {
        var lines = ["WalkingPad \(appVersion) quit unexpectedly on \(osVersion).", "",
                     "**Exception:** \(exception.isEmpty ? "unknown" : exception)"]
        lines += messages.map { "**Message:** \($0)" }
        lines += ["", "**Crashed thread**" + (thread.map { " (`\($0)`)" } ?? "") + ":", "```"]
        lines += frames.prefix(maxFrames)
        if frames.count > maxFrames { lines.append("… \(frames.count - maxFrames) more frames") }
        lines += ["```", "", "**What were you doing when it quit?**", "", ""]
        return lines.joined(separator: "\n")
    }

    /// A link that opens a new GitHub issue in `repository` with the title and body filled in.
    public func issueURL(repository: URL) -> URL? {
        // `+` would read as a space in a query, so it's encoded along with the separators.
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&="))
        func encode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        var components = URLComponents(url: repository.appending(path: "issues/new"), resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = "title=\(encode(issueTitle))&body=\(encode(issueBody()))"
        return components?.url
    }
}
