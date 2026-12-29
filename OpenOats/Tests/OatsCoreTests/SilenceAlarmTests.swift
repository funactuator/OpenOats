import OatsCore
import Testing

@Suite struct SilenceAlarmTests {
    var alarm = SilenceAlarm()

    @Test mutating func aTrackOfZerosIsToldAboutOnce() {
        #expect(alarm.check([.mic: 29, .system: 29]).isEmpty)
        #expect(alarm.check([.mic: 30, .system: 30]) == [.mic])
        #expect(alarm.check([.mic: 45, .system: 45]) == [.system])
        #expect(alarm.check([.mic: 500, .system: 500]).isEmpty)
    }

    @Test mutating func shortSilenceIsNormal() {
        for _ in 0..<100 { #expect(alarm.check([.mic: 12, .system: 20]).isEmpty) }
    }
}
