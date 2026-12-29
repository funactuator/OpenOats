import Foundation
import OatsCore
import Testing

/// Which audio activity counts as a Call, and when it starts and ends.
@Suite struct CallDetectorTests {
    var detector = CallDetector()
    let t0 = Date(timeIntervalSince1970: 0)

    /// Feeds the same clients every 2 s from `from` to `to` seconds; returns the events with their times.
    /// `sound`: the second the recording last heard something, given the current one; nil when nothing records.
    mutating func run(_ clients: [AudioClient], camera: Bool = false, sound: (Int) -> Int? = { _ in nil },
                      declined: Set<CallApp> = [], from: Int, to: Int) -> [(Int, CallEvent)] {
        stride(from: from, through: to, by: 2).flatMap { s in
            detector.update(clients, cameraOn: camera, soundAt: sound(s).map { t0 + Double($0) }, declined: declined, at: t0 + Double(s)).map { (s, $0) }
        }
    }

    static func client(_ id: String, input: Bool = true, output: Bool = true) -> AudioClient {
        AudioClient(bundleID: id, input: input, output: output)
    }

    let zoom = CallApp.named("us.zoom.xos")!

    @Test mutating func twoWayAudioForFiveSecondsIsACall() {
        let events = run([Self.client("us.zoom.xos")], from: 0, to: 10)
        #expect(events.map(\.0) == [6])
        #expect(events.map(\.1) == [.started(zoom)])
    }

    @Test mutating func micAloneIsNotACall() {
        // A WhatsApp voice note: the mic, but nothing played.
        #expect(run([Self.client("net.whatsapp.WhatsApp", output: false)], from: 0, to: 60).isEmpty)
        #expect(!detector.isTracking)
    }

    @Test mutating func dictationNextToAMeetingAppIsNotACall() {
        // 1.x #726: Superwhisper holds the mic while WhatsApp plays a sound; neither app has two-way audio.
        let clients = [Self.client("com.superduper.superwhisper"), Self.client("net.whatsapp.WhatsApp", input: false)]
        #expect(run(clients, from: 0, to: 60).isEmpty)
    }

    @Test mutating func theAppDoingTheAudioIsNamedNotAnotherOneThatIsOpen() {
        // 1.x #643: Teams sits open while the Call is a Meet tab in Brave.
        let clients = [Self.client("com.microsoft.teams2", input: false, output: false), Self.client("com.brave.Browser.helper")]
        #expect(run(clients, from: 0, to: 10).map(\.1) == [.started(CallApp.named("com.brave.Browser")!)])
    }

    @Test func helpersAndCaseCountAsTheirApp() {
        #expect(CallApp.of("com.google.Chrome.helper")?.name == "Google Chrome")
        #expect(CallApp.of("com.apple.WebKit.GPU")?.name == "Safari")
        #expect(CallApp.of("US.ZOOM.XOS")?.name == "Zoom")
        #expect(CallApp.of("com.microsoft.teams2")?.name == "Microsoft Teams")
        #expect(CallApp.of("com.google.Chromecast") == nil)
        #expect(CallApp.of("com.openoats.app") == nil)
    }

    @Test mutating func shortTwoWayBlipsAreNotACall() {
        // A notification sound while dictating into Chrome: two-way for one sample, then mic only.
        _ = run([Self.client("com.google.Chrome.helper")], from: 0, to: 2)
        #expect(run([Self.client("com.google.Chrome.helper", output: false)], from: 4, to: 30).isEmpty)
    }

    @Test mutating func aCallEndsTwentySecondsAfterTheMicIsReleased() {
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        #expect(run([], from: 32, to: 48).isEmpty)
        #expect(run([], from: 50, to: 54).map(\.0) == [50])
        #expect(!detector.isTracking)
    }

    @Test mutating func aBriefMicDropKeepsOneCall() {
        // Switching headsets mid-call releases the mic for a few seconds.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        _ = run([], from: 32, to: 40)
        #expect(run([Self.client("us.zoom.xos")], from: 42, to: 120).isEmpty)
        #expect(detector.current == [zoom])
    }

    @Test mutating func mutedSpeakersDoNotEndACall() {
        // Once a Call is on, holding the mic is enough to keep it.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 10)
        #expect(run([Self.client("us.zoom.xos", output: false)], from: 12, to: 120).isEmpty)
    }

    @Test mutating func muteThatFreesTheMicDoesNotEndACallThatStillPlays() {
        // Review finding 4: mic free from 30 to 80 s while the other side talks.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        #expect(run([Self.client("us.zoom.xos", input: false)], sound: { $0 }, from: 32, to: 80).isEmpty)
        #expect(run([Self.client("us.zoom.xos")], from: 82, to: 90).isEmpty)
        #expect(run([], from: 92, to: 120).map(\.1) == [.ended(zoom, micFree: 20)])
    }

    @Test mutating func aVideoAfterACallDoesNotKeepItOnForEver() {
        _ = run([Self.client("com.google.Chrome.helper")], from: 0, to: 30)
        let events = run([Self.client("com.google.Chrome.helper", input: false)], sound: { $0 }, from: 32, to: 1200)
        #expect(events.map(\.0) == [630])
    }

    @Test mutating func anAppThatKeepsAnEmptyStreamOpenEndsAfterTwoQuietMinutes() {
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        let events = run([Self.client("us.zoom.xos", input: false)], sound: { _ in 34 }, from: 32, to: 600)
        #expect(events.map(\.0) == [154])
    }

    @Test mutating func aCallThatIsNotRecordedEndsAsBefore() {
        // Stopped by hand, or the app is ignored: nothing to protect.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        #expect(run([Self.client("us.zoom.xos", input: false)], from: 32, to: 100).map(\.0) == [50])
    }

    @Test mutating func aCallStoppedByHandStaysOnThroughMute() {
        // Check finding 4: the mic is free from 32 to 90 s, but the app still plays; nothing records.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        #expect(run([Self.client("us.zoom.xos", input: false)], declined: [zoom], from: 32, to: 90).isEmpty)
        #expect(run([Self.client("us.zoom.xos")], declined: [zoom], from: 92, to: 100).isEmpty)
        #expect(detector.current == [zoom])
    }

    @Test mutating func aCallStoppedByHandIsOverSoonSoTheNextOneIsNew() {
        // Check finding 3: stopped at 60 s, over at 62 s, the next Call from 76 s.
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 60)
        #expect(run([], declined: [zoom], from: 62, to: 74).map(\.1) == [.ended(zoom, micFree: 6)])
        #expect(run([Self.client("us.zoom.xos")], from: 76, to: 90).map(\.1) == [.started(zoom)])
    }

    @Test mutating func aShortGapDoesNotUndoAStopByHand() {
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        #expect(run([], declined: [zoom], from: 32, to: 34).isEmpty)
        #expect(run([Self.client("us.zoom.xos")], declined: [zoom], from: 36, to: 60).isEmpty)
    }

    @Test mutating func stoppingOneCallLeavesTheOthersWaitAlone() {
        let facetime = CallApp.named("com.apple.FaceTime")!
        _ = run([Self.client("us.zoom.xos"), Self.client("com.apple.FaceTime")], from: 0, to: 30)
        #expect(run([], declined: [zoom], from: 32, to: 60).map(\.1) == [.ended(zoom, micFree: 6), .ended(facetime, micFree: 20)])
    }

    @Test mutating func anotherAppsSoundDoesNotKeepACallOn() {
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        let music = Self.client("com.spotify.client", input: false)
        #expect(run([music], sound: { $0 }, from: 32, to: 100).map(\.0) == [50])
    }

    @Test mutating func soundAloneDoesNotKeepAStoppedCallForEver() {
        _ = run([Self.client("us.zoom.xos")], from: 0, to: 30)
        let video = Self.client("us.zoom.xos", input: false)
        #expect(run([video], declined: [zoom], from: 32, to: 1800).map(\.1) == [.ended(zoom, micFree: 600)])
        #expect(run([Self.client("us.zoom.xos")], from: 1802, to: 1810).map(\.1) == [.started(zoom)])
    }

    @Test mutating func aChromePageWithNoConnectionIsDictationNotACall() {
        let chrome = CallApp.named("com.google.Chrome")!
        let clients = [Self.client("com.google.Chrome.helper")]
        for s in 0...30 { #expect(detector.update(clients, connected: [], at: t0 + Double(s)).isEmpty) }
        // Joining a meeting: the connection shows up and the Call starts.
        let events = (31...40).flatMap { detector.update(clients, connected: [chrome], at: t0 + Double($0)) }
        #expect(events == [.started(chrome)])
    }

    @Test mutating func otherAppsNeedNoConnection() {
        let events = (0...10).flatMap { detector.update([Self.client("us.zoom.xos")], connected: [], at: t0 + Double($0)) }
        #expect(events == [.started(zoom)])
    }

    @Test mutating func twoAppsAreTwoCalls() {
        let events = run([Self.client("us.zoom.xos"), Self.client("com.apple.avconferenced")], from: 0, to: 6)
        #expect(events.map(\.1) == [.started(CallApp.named("com.apple.FaceTime")!), .started(zoom)])
    }

    @Test mutating func aCameraBacksUpACallAppOnTheMic() {
        // Speaker output routed through another process (or a muted call): the camera stands in for it.
        let events = run([Self.client("com.google.Chrome.helper", output: false)], camera: true, from: 0, to: 10)
        #expect(events.map(\.1) == [.started(CallApp.named("com.google.Chrome")!)])
    }

    @Test mutating func aCameraAloneIsNotACall() {
        // 1.x #643/#657: Photo Booth or a camera check prompted, naming whatever meeting app was open.
        #expect(run([Self.client("com.microsoft.teams2", input: false, output: false)], camera: true, from: 0, to: 60).isEmpty)
    }

    @Test mutating func aCameraDoesNotMakeDictationACall() {
        let clients = [Self.client("com.superduper.superwhisper"), Self.client("net.whatsapp.WhatsApp", input: false)]
        #expect(run(clients, camera: true, from: 0, to: 60).isEmpty)
    }
}
