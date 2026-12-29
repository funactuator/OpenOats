import Foundation

/// An app whose Calls OpenOats asks to record. Matched by the bundle ID of the process doing the audio, not by
/// whether the app is merely running: helpers (`<id>.helper`, `com.apple.WebKit.GPU`) count as their app.
public struct CallApp: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    let bundleIDs: [String]

    init(_ name: String, _ bundleIDs: String...) {
        self.id = bundleIDs[0]
        self.name = name
        self.bundleIDs = bundleIDs
    }

    /// Native call apps and browsers (a Meet, Teams or Zoom tab). Dictation and AI voice apps are left out on purpose:
    /// an allowlist of who holds the mic replaces 1.x's ever-growing list of apps to ignore.
    public static let known: [CallApp] = [
        CallApp("Zoom", "us.zoom.xos"),
        CallApp("Microsoft Teams", "com.microsoft.teams2", "com.microsoft.teams"),
        CallApp("FaceTime", "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.TelephonyUtilities"),
        CallApp("Phone", "com.apple.mobilephone"),
        CallApp("Webex", "Cisco-Systems.Spark", "com.cisco.webexmeetingsapp", "com.webex.meetingmanager"),
        CallApp("Slack", "com.tinyspeck.slackmacgap", "com.slack.Slack"),
        CallApp("Discord", "com.hnc.Discord", "com.discordapp.Discord"),
        CallApp("Messenger", "com.facebook.archon"),
        CallApp("KakaoTalk", "com.kakao.KakaoTalkMac"),
        CallApp("WhatsApp", "net.whatsapp.WhatsApp", "desktop.WhatsApp"),
        CallApp("Signal", "org.whispersystems.signal-desktop"),
        CallApp("Telegram", "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram"),
        CallApp("Skype", "com.skype.skype"),
        CallApp("Tuple", "app.tuple.app"),
        CallApp("Around", "co.around.Around"),
        CallApp("OpenPhone", "ca.illusive.openphone"),
        CallApp("kMeet", "com.infomaniak.meet"),
        CallApp("Google Chrome", "com.google.Chrome"),
        CallApp("Arc", "company.thebrowser.Browser"),
        CallApp("Dia", "company.thebrowser.dia"),
        CallApp("Brave", "com.brave.Browser"),
        CallApp("Microsoft Edge", "com.microsoft.edgemac"),
        CallApp("Firefox", "org.mozilla.firefox", "org.mozilla.plugincontainer"),
        CallApp("Vivaldi", "com.vivaldi.Vivaldi"),
        CallApp("Opera", "com.operasoftware.Opera"),
        CallApp("Chromium", "org.chromium.Chromium"),
        CallApp("Comet", "ai.perplexity.comet"),
        CallApp("Zen", "app.zen-browser.zen"),
        CallApp("Orion", "com.kagi.kagimacOS"),
        CallApp("DuckDuckGo", "com.duckduckgo.macos.browser"),
        CallApp("Helium", "net.imput.helium"),
        CallApp("BrowserOS", "com.browseros.BrowserOS"),
        CallApp("SigmaOS", "com.sigmaos.sigmaos.macos"),
        CallApp("Waterfox", "net.waterfox.waterfox"),
        CallApp("LibreWolf", "org.mozilla.librewolf"),
        CallApp("Safari Technology Preview", "com.apple.SafariTechnologyPreview"),
        CallApp("Safari", "com.apple.Safari", "com.apple.WebKit"),
    ]

    /// Browsers that show macOS when a page holds a live (WebRTC) connection. In these, the mic alone isn't a Call:
    /// a dictation page uses it too, without a connection. These all run Chromium's WebRTC code, which does it (checked
    /// on a real Mac with Chrome). Safari and Firefox don't say, so there the mic still counts on its own.
    public static let showsConnections: Set<String> = [
        "com.google.Chrome", "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium",
        "ai.perplexity.comet",
    ]

    /// The Call app a process belongs to: its bundle ID, or a dotted child of it, ignoring case.
    public static func of(_ bundleID: String) -> CallApp? {
        let id = bundleID.lowercased()
        return known.first { app in
            app.bundleIDs.contains { let known = $0.lowercased(); return id == known || id.hasPrefix(known + ".") }
        }
    }

    public static func named(_ id: String) -> CallApp? { known.first { $0.id == id } }
}

/// One process using audio right now, as Core Audio reports it.
public struct AudioClient: Sendable, Equatable {
    public var bundleID: String
    public var input: Bool
    public var output: Bool

    public init(bundleID: String, input: Bool, output: Bool) {
        self.bundleID = bundleID
        self.input = input
        self.output = output
    }
}

public enum CallEvent: Sendable, Equatable {
    case started(CallApp)
    /// `micFree`: seconds since the app last held the mic.
    case ended(CallApp, micFree: TimeInterval)
}

/// Turns snapshots of the audio clients into Call started/ended events.
///
/// A Call starts when one Call app records from the mic for `confirmAfter` seconds while it also plays audio or a
/// camera is on: a voice note, a dictation into a web page, or a video playing in a browser next to a dictation app
/// is not a Call. The camera only backs up an app that already holds the mic (macOS can't say who has the camera),
/// so a camera alone never prompts. It ends when that app has left the mic alone for `endAfter` seconds, so a device switch or a breakout
/// room doesn't split one Call into two.
///
/// Some apps let go of the mic on mute or hold while the other side talks on. So while the Call is being recorded it
/// also goes on for as long as its app plays and there is sound, up to `maxWithoutMic`: a video in the same browser
/// would otherwise keep it on for ever. A Call whose recording the user stopped lasts as long as its app uses audio at all.
public struct CallDetector: Sendable {
    public var confirmAfter: TimeInterval = 5
    public var endAfter: TimeInterval = 20
    /// Without the mic, a recorded Call ends after this long without sound: a pause in the talk is no hang-up.
    public var quietAfter: TimeInterval = 120
    public var maxWithoutMic: TimeInterval = 600
    /// A Call the user stopped recording is over after this long with neither mic nor sound, so the app's next one is
    /// a new Call. While muted it still plays, so it stays the Call they stopped.
    public var declinedEndAfter: TimeInterval = 5
    private var candidates: [CallApp: Date] = [:]
    private var calls: [CallApp: Date] = [:] // → last time the app held the mic
    private var played: [CallApp: Date] = [:] // → last time an app on a Call had its output running

    /// The Call apps whose mic or sound was running in the last sample. A Call that isn't among them may be over and
    /// only in its wait.
    public private(set) var active: Set<CallApp> = []

    public init() {}

    /// True while a Call is in progress or about to be confirmed, so the caller keeps sampling.
    public var isTracking: Bool { !candidates.isEmpty || !calls.isEmpty }
    public var current: [CallApp] { calls.keys.sorted { $0.id < $1.id } }

    /// `soundAt`: when the running recording last heard the Mac play something, nil when nothing records.
    /// `declined`: the Calls whose recording the user stopped.
    /// `connected`: the Call apps with a live connection, nil when macOS can't say (then nothing is held back).
    public mutating func update(_ clients: [AudioClient], cameraOn: Bool = false, soundAt: Date? = nil,
                                declined: Set<CallApp> = [], connected: Set<CallApp>? = nil,
                                at now: Date) -> [CallEvent] {
        var input = Set<CallApp>(), output = Set<CallApp>()
        for client in clients {
            guard let app = CallApp.of(client.bundleID) else { continue }
            if client.input { input.insert(app) }
            if client.output { output.insert(app) }
        }
        active = input.union(output)
        var events: [CallEvent] = []
        for (app, lastInput) in calls {
            if output.contains(app) { played[app] = now }
            if input.contains(app) {
                calls[app] = now
                continue
            }
            let micFree = now.timeIntervalSince(lastInput)
            let playing = played[app].map { now.timeIntervalSince($0) < endAfter } ?? false
            let heard = soundAt.map { now.timeIntervalSince($0) < quietAfter } ?? false
            if declined.contains(app) {
                // Sound alone can't hold it for ever: a video left playing would hide the app's next Calls.
                guard micFree >= maxWithoutMic
                        || now.timeIntervalSince(max(lastInput, played[app] ?? lastInput)) >= declinedEndAfter else { continue }
            } else {
                guard micFree >= (playing && heard ? maxWithoutMic : endAfter) else { continue }
            }
            calls[app] = nil
            played[app] = nil
            events.append(.ended(app, micFree: micFree))
        }
        let onACall = cameraOn ? input : input.intersection(output)
        for app in Array(candidates.keys) where !onACall.contains(app) { candidates[app] = nil }
        for app in onACall where calls[app] == nil {
            // Held back, not dropped: it starts as soon as the connection shows up.
            if let connected, CallApp.showsConnections.contains(app.id), !connected.contains(app) { continue }
            let since = candidates[app] ?? now
            if now.timeIntervalSince(since) >= confirmAfter {
                candidates[app] = nil
                calls[app] = now
                events.append(.started(app))
            } else {
                candidates[app] = since
            }
        }
        // Endings first, then starts, each by app, so a tick's events read the same every time.
        return events.sorted { a, b in
            switch (a, b) {
            case let (.ended(x, _), .ended(y, _)), let (.started(x), .started(y)): x.id < y.id
            case (.ended, .started): true
            case (.started, .ended): false
            }
        }
    }
}
