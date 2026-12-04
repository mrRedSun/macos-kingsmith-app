import Foundation

public struct WalkingSession: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var endedAt: Date
    public var distanceMeters: Int = 0
    public var seconds: Int = 0
    public var steps: Int = 0
    public var hasSteps: Bool = false
    public var estimatedTime: Bool = false
    public var revision: Int = 0
    /// Totals are the pad's own walk counters (KingSmith pads), not summed deltas.
    public var padTracked: Bool = false
    /// The pad's walk ID, known once the pad has returned its stored record.
    public var padWalkID: UInt32?
    /// The pad's counters when this session began. Set on the later days of a pad walk
    /// that ran past midnight; this session's totals are the pad's counters minus these.
    public var padBase: PadCounters?
    public init(id: UUID = UUID(), startedAt: Date) {
        self.id = id; self.startedAt = startedAt; self.endedAt = startedAt
    }

    /// The pad's own counters at the end of this session.
    public var padTotals: PadCounters {
        let base = padBase ?? .zero
        return .init(seconds: base.seconds + seconds, meters: base.meters + distanceMeters, steps: base.steps + steps)
    }
    /// Sets this session's totals from the pad's counters.
    public mutating func setPadTotals(_ totals: PadCounters) {
        let base = padBase ?? .zero
        seconds = totals.seconds - base.seconds
        distanceMeters = totals.meters - base.meters
        steps = totals.steps - base.steps
    }
}

/// A KingSmith pad's per-walk counters.
public struct PadCounters: Codable, Equatable, Sendable {
    public var seconds: Int
    public var meters: Int
    public var steps: Int
    public static let zero = Self(seconds: 0, meters: 0, steps: 0)
    public init(seconds: Int, meters: Int, steps: Int) {
        self.seconds = seconds; self.meters = meters; self.steps = steps
    }
    /// True when no counter is below `other`'s: the pad hasn't reset in between.
    public func covers(_ other: Self) -> Bool {
        seconds >= other.seconds && meters >= other.meters && steps >= other.steps
    }
    public func merged(_ other: Self) -> Self {
        .init(seconds: max(seconds, other.seconds), meters: max(meters, other.meters), steps: max(steps, other.steps))
    }
}

/// Counts only observed counter deltas, with independent baselines for fragments.
/// The first reading and each counter reset are baselines, never imported totals.
public struct SessionAccumulator: Sendable {
    public private(set) var session: WalkingSession?
    private var distance: Int?
    private var time: Int?
    private var steps: Int?
    private var speedKmh: Double = 0
    private var lastSampleDate: Date?
    private var fractionalSeconds: Double = 0

    public init() {}

    public mutating func ingest(_ update: FTMS.Telemetry, at date: Date = Date(),
                                calendar: Calendar = .current) -> WalkingSession? {
        let previousDate = lastSampleDate
        let previousSpeed = speedKmh
        defer { lastSampleDate = date }
        let distanceDelta = delta(update.distanceMeters, previous: &distance)
        let timeDelta = delta(update.elapsedSeconds, previous: &time)
        let stepDelta = delta(update.steps, previous: &steps)
        if let speed = update.speedKmh { speedKmh = speed }
        let activity = speedKmh > 0 || distanceDelta > 0 || stepDelta > 0
        var countedTime = activity ? timeDelta : 0
        var estimated = false
        // Only estimate if this connection has NEVER supplied elapsed time.
        // Otherwise a fragment without time would double-count the next clock delta.
        if time == nil, previousSpeed > 0, speedKmh > 0, let previousDate {
            let interval = date.timeIntervalSince(previousDate)
            if interval >= 0 && interval <= 15 {
                fractionalSeconds += interval
                countedTime = Int(fractionalSeconds)
                fractionalSeconds -= Double(countedTime)
                estimated = countedTime > 0
            }
        }
        let hasDelta = distanceDelta > 0 || stepDelta > 0 || countedTime > 0
        guard session != nil || hasDelta else { return nil }
        let newDay = session.map { !calendar.isDate($0.startedAt, inSameDayAs: date) } ?? true
        let isNew = newDay && hasDelta
        if isNew {
            // Counter deltas belong to the day of their receiving sample. No
            // invented interpolation across midnight, sleep, or disconnected gaps.
            let start = previousDate.flatMap { calendar.isDate($0, inSameDayAs: date) ? $0 : nil } ?? date
            session = WalkingSession(startedAt: start)
        }
        guard var current = session else { return nil }
        let stepsBecameAvailable = update.steps != nil && !current.hasSteps
        guard isNew || hasDelta || stepsBecameAvailable else { return nil }
        current.distanceMeters += distanceDelta
        current.steps += stepDelta
        current.hasSteps = current.hasSteps || steps != nil
        current.seconds += countedTime
        current.estimatedTime = current.estimatedTime || estimated
        current.endedAt = date
        current.revision += 1
        session = current
        return current
    }

    public mutating func reset() { self = Self() }
    public mutating func resetStepBaseline() { steps = nil }

    private func delta(_ current: Int?, previous: inout Int?) -> Int {
        guard let current else { return 0 }
        defer { previous = current }
        guard let previous else { return 0 }
        return max(0, current - previous)
    }
}

/// KingSmith pads keep per-walk counters until the pad returns to standby, and store a
/// record of each walk. Sessions mirror those counters, so reconnecting continues a walk
/// instead of losing what happened while disconnected. A pad left in manual mode keeps one
/// walk open for days, so each day of a walk is its own session holding only that day's part.
public enum PadWalks {
    /// - Parameter latest: the newest pad-tracked session.
    /// Returns `latest` unchanged (same revision) when the counters match it.
    ///
    /// Counters that haven't dropped below `latest`'s continue its walk, even across a
    /// reconnect: the pad resets them only in standby. (A walk taken while the app was off
    /// that outgrew the previous one in every counter is undercounted; with the app running
    /// it sees the reset.)
    public static func ingest(_ update: FTMS.Telemetry, at date: Date, latest: WalkingSession?,
                              calendar: Calendar = .current) -> WalkingSession? {
        guard let seconds = update.elapsedSeconds, let meters = update.distanceMeters else { return nil }
        let counters = PadCounters(seconds: seconds, meters: meters, steps: update.steps ?? 0)
        guard counters != .zero else { return nil }
        if var current = latest, current.padTracked, counters.covers(current.padTotals) {
            if counters == current.padTotals { return current }
            if calendar.isDate(current.startedAt, inSameDayAs: date) {
                current.setPadTotals(counters)
                current.hasSteps = current.hasSteps || update.steps != nil
                current.endedAt = date; current.revision += 1
                return current
            }
            // The walk ran into a new day: today gets only what was walked today.
            var next = WalkingSession(startedAt: date)
            next.padBase = current.padTotals; next.padWalkID = current.padWalkID
            next.setPadTotals(counters)
            next.startedAt = max(calendar.startOfDay(for: date), date.addingTimeInterval(-Double(next.seconds)))
            next.endedAt = date
            next.hasSteps = current.hasSteps || update.steps != nil; next.padTracked = true; next.revision = 1
            return next
        }
        // The pad counts a few seconds of belt time with nobody on it; that isn't a walk.
        guard counters.steps > 0 || counters.meters > 0 else { return nil }
        var session = WalkingSession(startedAt: date.addingTimeInterval(-Double(seconds)))
        session.endedAt = date
        session.setPadTotals(counters)
        session.hasSteps = update.steps != nil; session.padTracked = true; session.revision = 1
        return session
    }

    /// Repairs a session that an earlier version created by counting a carried-over pad
    /// walk again on a later day. `sessions` are pad-tracked, newest first; only the newest
    /// can be affected. Returns the repaired newest session, or nil when it's fine.
    public static func splitCarriedOverWalk(_ sessions: [WalkingSession], calendar: Calendar = .current) -> WalkingSession? {
        guard sessions.count >= 2 else { return nil }
        var newest = sessions[0]
        let previous = sessions[1]
        guard newest.padBase == nil, newest.padWalkID == nil,
              !calendar.isDate(newest.startedAt, inSameDayAs: previous.startedAt),
              newest.startedAt > previous.endedAt,
              newest.padTotals.covers(previous.padTotals), newest.padTotals != previous.padTotals else { return nil }
        let totals = newest.padTotals
        newest.padBase = previous.padTotals; newest.padWalkID = previous.padWalkID
        newest.setPadTotals(totals)
        newest.startedAt = max(calendar.startOfDay(for: newest.endedAt), newest.endedAt.addingTimeInterval(-Double(newest.seconds)))
        newest.revision += 1
        return newest
    }

    public struct Merge: Equatable, Sendable {
        public var session: WalkingSession
        /// A live session that turned out to be the same walk as `session`.
        public var removed: UUID?
        /// Pad clock offset (seconds to add to a walk ID to get Unix time), when learned.
        public var clockOffset: Double?
    }

    /// Applies the pad's latest-walk record. The pad returns the same record on every
    /// query until another walk ends, so applying it again changes nothing.
    /// - Parameters:
    ///   - sessions: pad-tracked sessions, newest first.
    ///   - live: the session tracked on this connection, if any.
    ///   - clockOffset: learned from earlier walks, used to date walks the app never saw.
    public static func apply(_ record: LegacyProtocol.Record, at date: Date, sessions: [WalkingSession],
                             live: UUID?, clockOffset: Double?, calendar: Calendar = .current) -> Merge {
        let recorded = PadCounters(seconds: record.seconds, meters: record.distanceMeters, steps: record.steps)
        let liveSession = sessions.first { $0.id == live && ($0.padWalkID == nil || $0.padWalkID == record.walkID) }
        func absorb(_ session: inout WalkingSession, _ other: WalkingSession?) {
            let before = session
            defer {
                // Re-reading an unchanged record must not rewrite the row.
                var unchanged = session; unchanged.revision = before.revision
                if other == nil, unchanged == before { session = before }
            }
            session.setPadTotals(session.padTotals.merged(recorded).merged(other?.padTotals ?? .zero))
            session.hasSteps = true
            session.endedAt = max(session.endedAt, other?.endedAt ?? session.endedAt)
            session.padWalkID = record.walkID; session.padTracked = true
            session.revision = max(session.revision, other?.revision ?? 0) + 1
        }
        if var known = sessions.first(where: { $0.padWalkID == record.walkID }) {
            // A live session started after a split reconnect is the same walk when its
            // counters fit inside the record.
            // (The newest session of a walk is found first, so a later day's part is never merged away.)
            let duplicate = liveSession.flatMap {
                $0.id == known.id || $0.startedAt < known.startedAt || !recorded.covers($0.padTotals)
                    || !calendar.isDate($0.startedAt, inSameDayAs: known.startedAt) ? nil : $0
            }
            absorb(&known, duplicate)
            return Merge(session: known, removed: duplicate?.id)
        }
        if var current = liveSession, current.padWalkID == nil, recorded.covers(current.padTotals) {
            absorb(&current, nil)
            // Only a walk's first day starts when the walk does.
            let offset = current.padBase == nil ? current.startedAt.timeIntervalSince1970 - Double(record.walkID) : nil
            return Merge(session: current, clockOffset: offset)
        }
        // A walk the app never saw. Date it from the pad clock when known.
        let start = clockOffset.map { Date(timeIntervalSince1970: Double(record.walkID) + $0) }
            .map { min($0, date.addingTimeInterval(-Double(record.seconds))) }
            ?? date.addingTimeInterval(-Double(record.seconds))
        var session = WalkingSession(startedAt: start)
        session.endedAt = start.addingTimeInterval(Double(record.seconds))
        absorb(&session, nil)
        return Merge(session: session)
    }
}

public enum Metric: String, CaseIterable, Identifiable, Sendable {
    case speed, steps, distance, duration
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

public enum DisplayFormat {
    /// `compact` drops the unit, for places where an icon names the metric.
    public static func speed(_ kmh: Double?, imperial: Bool, compact: Bool = false) -> String {
        guard let kmh else { return "—" }
        let value = String(format: "%.1f", kmh * (imperial ? 0.621371 : 1))
        return compact ? value : "\(value) \(imperial ? "mph" : "km/h")"
    }
    public static func distance(_ meters: Int?, imperial: Bool, compact: Bool = false) -> String {
        guard let meters else { return "—" }
        let value = String(format: "%.2f", Double(meters) / (imperial ? 1609.344 : 1000))
        return compact ? value : "\(value) \(imperial ? "mi" : "km")"
    }
    /// Walking time as words, for places that also show clock times: "24 min", "1 hr, 5 min".
    public static func minutes(_ seconds: Int, estimated: Bool = false) -> String {
        let text = seconds < 60 ? "\(seconds) s"
            : Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return (estimated ? "~" : "") + text
    }
    /// Compact form omits hours under one hour: 37:32.
    public static func duration(_ seconds: Int?, estimated: Bool = false, compact: Bool = false) -> String {
        guard let seconds else { return "—" }
        let text = compact && seconds < 3600
            ? String(format: "%d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        return (estimated ? "~" : "") + text
    }
}
