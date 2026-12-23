import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct UsageLimitsTests {
    private let now = Date(timeIntervalSince1970: 1_797_087_600)  // 2026-12-12 15:00 UTC

    private func limit(_ minutes: Int, _ used: Double, resetIn seconds: Double, observed: Double = 0)
        -> CodexLimit
    {
        CodexLimit(
            windowMinutes: minutes, usedPercent: used, resetsAt: now.addingTimeInterval(seconds),
            observedAt: now.addingTimeInterval(observed))
    }

    @Test func paceComparesUseWithTheElapsedShareOfTheWindow() {
        #expect(limit(300, 10, resetIn: 300 * 60).pace(at: now) == 10)
        #expect(limit(300, 50, resetIn: 150 * 60).pace(at: now) == 0)
        #expect(limit(300, 80, resetIn: 0).pace(at: now) == -20)
        #expect(limit(300, 80, resetIn: 0).elapsed(at: now) == 1)
    }

    @Test func aFullWeeklyWindowBlocksTheSessionWindowUntilItResets() {
        let session = limit(300, 12, resetIn: 3_600)
        let weekly = limit(10_080, 100, resetIn: 200_000)
        let effective = CodexLimit.effective([session, weekly])
        #expect(effective[0].usedPercent == 100)
        #expect(effective[0].resetsAt == weekly.resetsAt)
        #expect(CodexLimit.effective([session, limit(10_080, 99, resetIn: 200_000)])[0] == session)
    }

    @Test func runOutIsFittedOverTheWindowAndBarsNeverGoBack() throws {
        let current = limit(720, 30, resetIn: 10 * 3_600)
        func reading(_ used: Double, _ hoursAgo: Double) -> LimitReading {
            LimitReading(
                windowMinutes: 720, usedPercent: used, resetsAt: current.resetsAt,
                observedAt: now.addingTimeInterval(-hoursAgo * 3_600))
        }
        // 10 points an hour, with one out-of-order report that dips.
        let readings = [reading(10, 2), reading(20, 1), reading(15, 0.5), reading(30, 0)]
        let forecast = LimitForecast(limit: current, readings: readings, now: now)
        #expect(forecast.peakPercent == 30)
        let rate = try #require(forecast.rate)
        #expect(abs(rate - 10) < 1.5)
        let eta = try #require(forecast.runsOutAt)
        #expect(eta > now && eta < current.resetsAt)
        let slow = LimitForecast(limit: current, readings: [reading(29, 2), reading(30, 0)], now: now)
        #expect(slow.runsOutAt == nil)
        let other = LimitReading(
            windowMinutes: 10_080, usedPercent: 90, resetsAt: current.resetsAt, observedAt: now)
        #expect(LimitForecast(limit: current, readings: [other], now: now).peakPercent == 30)
    }

    @Test func claudeResetTimesResolveInTheirOwnZone() throws {
        let hit = try Date("2026-12-12T13:00:00Z", strategy: .iso8601)
        let short = try #require(
            ClaudeLimitHit.parse("You've hit your 5-hour limit · resets 12:30am (Europe/Rome)", at: hit))
        #expect(short.name == "5-hour")
        #expect(short.resetsAt == (try Date("2026-12-12T23:30:00Z", strategy: .iso8601)))
        let weekly = try #require(
            ClaudeLimitHit.parse("You've hit your weekly limit · resets Nov 18 at 2pm (Europe/Rome)", at: hit))
        #expect(weekly.resetsAt == (try Date("2027-11-18T13:00:00Z", strategy: .iso8601)))
        let model = try #require(
            ClaudeLimitHit.parse(
                "You've hit your Fable limit · resets Dec 14 at 7am (America/New_York). Switch to another model.",
                at: hit))
        #expect(model.name == "Fable")
        #expect(model.resetsAt == (try Date("2026-12-14T12:00:00Z", strategy: .iso8601)))
        #expect(ClaudeLimitHit.parse("You're out of usage credits.", at: hit) == nil)
        #expect(ClaudeLimitHit.parse("You've hit your 5-hour limit · resets 9am (Not/AZone)", at: hit) == nil)
    }

    @Test func aRepeatedHourAtFallBackResolvesToTheLaterInstant() throws {
        // Rome falls back from 03:00 CEST to 02:00 CET on 2026-10-25, so 2:30am happens twice.
        let hit = try Date("2026-10-24T23:30:00Z", strategy: .iso8601)
        let parsed = try #require(
            ClaudeLimitHit.parse("You've hit your 5-hour limit · resets 2:30am (Europe/Rome)", at: hit))
        #expect(parsed.resetsAt == (try Date("2026-10-25T01:30:00Z", strategy: .iso8601)))
    }

    @Test func onlyTheNewestHitPerLimitShowsUntilItResets() {
        let older = ClaudeLimitHit(
            name: "weekly", hitAt: now.addingTimeInterval(-90), resetsAt: now.addingTimeInterval(60))
        let newer = ClaudeLimitHit(
            name: "weekly", hitAt: now.addingTimeInterval(-30), resetsAt: now.addingTimeInterval(9))
        let past = ClaudeLimitHit(name: "5-hour", hitAt: now.addingTimeInterval(-90), resetsAt: now)
        #expect(ClaudeLimitHit.current([older, newer, past], at: now) == [newer])
        #expect(ClaudeLimitHit.current([older, newer], at: now.addingTimeInterval(10)).isEmpty)
    }
}
