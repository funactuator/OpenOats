import OatsCore
import Testing

/// "A Call is on and nothing records: start recording."
@Suite struct RecordingRuleTests {
    var rule = RecordingRule()
    let zoom = CallApp.named("us.zoom.xos")!
    let chrome = CallApp.named("com.google.Chrome")!

    @Test func aCallThatNothingRecordsIsRecorded() {
        #expect(rule.callToRecord([zoom], at: 0) == zoom)
        #expect(rule.callToRecord([], at: 0) == nil)
    }

    @Test mutating func theSecondCallIsRecordedOnceTheFirstEnds() {
        rule.ended(zoom, remaining: [chrome])
        #expect(rule.callToRecord([chrome], at: 100) == chrome)
    }

    @Test mutating func aCallTheUserStoppedStaysUnrecordedUntilItEnds() {
        rule.stoppedByUser(during: [zoom])
        #expect(rule.callToRecord([zoom], at: 1000) == nil)
        // Another app's new Call is not the one the user stopped.
        #expect(rule.callToRecord([zoom, chrome], at: 1000) == chrome)
        rule.ended(zoom, remaining: [])
        #expect(rule.callToRecord([zoom], at: 1001) == zoom)
    }

    @Test mutating func startingByHandAgainTakesTheRefusalBack() {
        rule.stoppedByUser(during: [zoom])
        rule.startedByUser(during: [zoom])
        #expect(rule.callToRecord([zoom], at: 1) == zoom)
    }

    @Test mutating func failedStartsAreRetriedFurtherAndFurtherApartWithOneNotice() {
        var now = 0.0, tries: [Double] = [], notices = 0
        while now <= 100 {
            if rule.callToRecord([zoom], at: now) != nil {
                tries.append(now)
                if rule.failed(at: now) { notices += 1 }
            }
            now += 1
        }
        #expect(tries == [0, 2, 6, 14, 29, 59, 89])
        #expect(notices == 1)
    }

    @Test mutating func aRecordingThatBreaksStartsAgain() {
        // Hours in: heard about, and started again after the shortest wait.
        let first = rule.broke(after: 3600, at: 3600)
        #expect(first)
        #expect(rule.callToRecord([zoom], at: 3602) == zoom)
        // Then again and again within seconds: quiet, and backing off.
        let second = rule.broke(after: 2, at: 3604)
        #expect(!second)
        #expect(rule.callToRecord([zoom], at: 3607) == nil)
        #expect(rule.callToRecord([zoom], at: 3608) == zoom)
    }

    @Test mutating func aNewCallAfterFailuresIsTriedAtOnceAndHeardAbout() {
        for t in 0..<5 { _ = rule.failed(at: Double(t)) }
        rule.ended(zoom, remaining: [])
        #expect(rule.callToRecord([chrome], at: 5) == chrome)
        let heard = rule.failed(at: 5)
        #expect(heard)
    }
}
