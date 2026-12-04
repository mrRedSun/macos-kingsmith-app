import Foundation
import Testing
@testable import WalkingPadCore

struct PadWalkTests {
    private let t0 = Date(timeIntervalSince1970: 1_794_300_000)
    private func sample(_ seconds: Int, _ meters: Int, _ steps: Int, speed: Double = 3) -> FTMS.Telemetry {
        .init(speedKmh: speed, distanceMeters: meters, elapsedSeconds: seconds, steps: steps)
    }

    @Test func reconnectingMidWalkKeepsTheWholeWalk() throws {
        // Connected late: the pad has already counted 10 minutes.
        let first = try #require(PadWalks.ingest(sample(600, 500, 800), at: t0, latest: nil))
        #expect(first.seconds == 600 && first.distanceMeters == 500 && first.steps == 800)
        #expect(first.startedAt == t0.addingTimeInterval(-600) && first.padTracked)
        // Disconnected for 5 minutes, then reconnected while still walking.
        let later = t0.addingTimeInterval(300)
        let resumed = try #require(PadWalks.ingest(sample(900, 750, 1200), at: later, latest: first))
        #expect(resumed.id == first.id)
        #expect(resumed.seconds == 900 && resumed.distanceMeters == 750 && resumed.steps == 1200)
        #expect(resumed.endedAt == later && resumed.revision == first.revision + 1)
    }
    @Test func idlePadShowingTheSameWalkChangesNothing() throws {
        let walk = try #require(PadWalks.ingest(sample(600, 500, 800), at: t0, latest: nil))
        let hoursLater = t0.addingTimeInterval(4 * 3600)
        let same = try #require(PadWalks.ingest(sample(600, 500, 800, speed: 0), at: hoursLater, latest: walk))
        #expect(same == walk)
        #expect(PadWalks.ingest(sample(0, 0, 0, speed: 0), at: hoursLater, latest: walk) == nil)
    }
    @Test func beltTimeWithoutStepsOrDistanceIsNotAWalk() throws {
        // After a reset, an empty belt added 12 s and nothing else.
        let walk = try #require(PadWalks.ingest(sample(1120, 930, 1529), at: t0, latest: nil))
        #expect(PadWalks.ingest(sample(12, 0, 0), at: t0.addingTimeInterval(1800), latest: walk) == nil)
        let walking = try #require(PadWalks.ingest(sample(20, 10, 12), at: t0.addingTimeInterval(1810), latest: walk))
        #expect(walking.id != walk.id && walking.steps == 12)
    }
    @Test func resetCountersStartANewSession() throws {
        let walk = try #require(PadWalks.ingest(sample(600, 500, 800), at: t0, latest: nil))
        let reset = try #require(PadWalks.ingest(sample(5, 0, 6), at: t0.addingTimeInterval(60), latest: walk))
        #expect(reset.id != walk.id && reset.padBase == nil && reset.seconds == 5)
    }
    @Test func aWalkLeftOpenOvernightCountsOnlyTodaysPartToday() throws {
        // The KS-BDC2 case: yesterday ended at 736 s; the pad stayed in manual mode,
        // and today it shows 1367 s before the app connects.
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = try #require(PadWalks.ingest(sample(736, 610, 1025), at: t0, latest: nil, calendar: calendar))
        let today = t0.addingTimeInterval(86_400)
        let carried = try #require(PadWalks.ingest(sample(1367, 1140, 1894), at: today, latest: yesterday, calendar: calendar))
        #expect(carried.id != yesterday.id)
        #expect(carried.seconds == 631 && carried.distanceMeters == 530 && carried.steps == 869)
        #expect(carried.padBase == yesterday.padTotals && carried.padTotals == .init(seconds: 1367, meters: 1140, steps: 1894))
        #expect(carried.startedAt == today.addingTimeInterval(-631))
        // Walking on continues today's part only.
        let later = try #require(PadWalks.ingest(sample(1400, 1170, 1940), at: today.addingTimeInterval(33), latest: carried, calendar: calendar))
        #expect(later.id == carried.id && later.seconds == 664 && later.steps == 915)
    }
    @Test func aWalkAcrossMidnightSplitsAtMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let midnight = calendar.startOfDay(for: t0).addingTimeInterval(86_400)
        let before = try #require(PadWalks.ingest(sample(600, 500, 800), at: midnight.addingTimeInterval(-60), latest: nil, calendar: calendar))
        let after = try #require(PadWalks.ingest(sample(720, 600, 960), at: midnight.addingTimeInterval(60), latest: before, calendar: calendar))
        #expect(after.id != before.id && after.seconds == 120 && after.steps == 160)
        #expect(after.startedAt == midnight) // Not before the day it belongs to.
        // An idle pad still showing yesterday's counters adds nothing today.
        let idle = try #require(PadWalks.ingest(sample(600, 500, 800, speed: 0), at: midnight.addingTimeInterval(3600), latest: before, calendar: calendar))
        #expect(idle == before)
    }
    @Test func repairsADayThatCountedYesterdaysWalkAgain() throws {
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = try #require(PadWalks.ingest(sample(736, 610, 1025), at: t0, latest: nil, calendar: calendar))
        let today = t0.addingTimeInterval(86_400)
        // What earlier versions stored: the whole pad counter as a new walk.
        var doubled = WalkingSession(startedAt: today.addingTimeInterval(-1367))
        doubled.endedAt = today; doubled.padTracked = true; doubled.hasSteps = true; doubled.revision = 2
        doubled.setPadTotals(.init(seconds: 1367, meters: 1140, steps: 1894))
        let fixed = try #require(PadWalks.splitCarriedOverWalk([doubled, yesterday], calendar: calendar))
        #expect(fixed.id == doubled.id && fixed.revision == 3)
        #expect(fixed.seconds == 631 && fixed.steps == 869 && fixed.padBase == yesterday.padTotals)
        #expect(fixed.startedAt == today.addingTimeInterval(-631))
        // Separate walks (counters reset in between) and same-day sessions are left alone.
        var smaller = doubled; smaller.setPadTotals(.init(seconds: 300, meters: 200, steps: 400))
        #expect(PadWalks.splitCarriedOverWalk([smaller, yesterday], calendar: calendar) == nil)
        #expect(PadWalks.splitCarriedOverWalk([fixed, yesterday], calendar: calendar) == nil)
    }
    @Test func recordForACarriedOverWalkFillsTodaysPart() throws {
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = try #require(PadWalks.ingest(sample(736, 610, 1025), at: t0, latest: nil, calendar: calendar))
        let today = t0.addingTimeInterval(86_400)
        let carried = try #require(PadWalks.ingest(sample(1367, 1140, 1894), at: today, latest: yesterday, calendar: calendar))
        let record = LegacyProtocol.Record(walkID: 500, seconds: 1370, distanceMeters: 1140, steps: 1894)
        let merge = PadWalks.apply(record, at: today.addingTimeInterval(10), sessions: [carried, yesterday],
                                   live: carried.id, clockOffset: nil, calendar: calendar)
        #expect(merge.session.id == carried.id && merge.removed == nil)
        #expect(merge.session.seconds == 634 && merge.session.padWalkID == 500)
        #expect(merge.clockOffset == nil) // Today's part doesn't start when the walk did.
    }
    @Test func recordCompletesTheLiveWalkAndLearnsThePadClock() throws {
        let live = try #require(PadWalks.ingest(sample(2240, 1860, 3000), at: t0, latest: nil))
        let record = LegacyProtocol.Record(walkID: 1_778_879_845, seconds: 2249, distanceMeters: 1870, steps: 3007)
        let merge = PadWalks.apply(record, at: t0.addingTimeInterval(10), sessions: [live], live: live.id, clockOffset: nil)
        #expect(merge.session.id == live.id && merge.removed == nil)
        #expect(merge.session.seconds == 2249 && merge.session.steps == 3007 && merge.session.padWalkID == record.walkID)
        #expect(merge.clockOffset == live.startedAt.timeIntervalSince1970 - 1_778_879_845)
        // The pad answers every later query with the same record.
        let again = PadWalks.apply(record, at: t0.addingTimeInterval(20), sessions: [merge.session], live: live.id, clockOffset: nil)
        #expect(again.session == merge.session)
    }
    @Test func recordMergesASplitWalkAndDatesUnseenWalks() throws {
        var known = WalkingSession(startedAt: t0)
        known.padTracked = true; known.padWalkID = 42; known.seconds = 600; known.endedAt = t0.addingTimeInterval(600)
        var split = WalkingSession(startedAt: t0.addingTimeInterval(3600))
        split.padTracked = true; split.seconds = 900; split.endedAt = t0.addingTimeInterval(3700)
        let record = LegacyProtocol.Record(walkID: 42, seconds: 950, distanceMeters: 700, steps: 1100)
        let merged = PadWalks.apply(record, at: t0.addingTimeInterval(3800), sessions: [split, known], live: split.id, clockOffset: nil)
        #expect(merged.session.id == known.id && merged.removed == split.id)
        #expect(merged.session.seconds == 950 && merged.session.endedAt == split.endedAt)

        let unseen = LegacyProtocol.Record(walkID: 1000, seconds: 300, distanceMeters: 200, steps: 400)
        let now = t0.addingTimeInterval(90_000)
        let dated = PadWalks.apply(unseen, at: now, sessions: [], live: nil, clockOffset: t0.timeIntervalSince1970 - 1000)
        #expect(dated.session.startedAt == t0 && dated.session.seconds == 300 && dated.session.padWalkID == 1000)
        let undated = PadWalks.apply(unseen, at: now, sessions: [], live: nil, clockOffset: nil)
        #expect(undated.session.startedAt == now.addingTimeInterval(-300))
    }
}
