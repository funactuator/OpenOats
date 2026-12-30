import Foundation

/// Who or what a Call is with, read from the titles of the Call app's windows. A title that isn't clearly a call
/// window's gives no name: the calendar or the notes name the Meeting then, which beats a wrong name.
public enum CallName {
    /// The one name the titles agree on, or nil when there is none or they disagree. `user` is the user's own name,
    /// which names nothing ("<user>'s Zoom Meeting").
    public static func of(_ app: CallApp, titles: [String], user: String = NSFullUserName()) -> String? {
        let names = Set(titles.compactMap { name(in: clean($0), app: app) }.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isOwn($0, user: user) })
        return names.count == 1 ? names.first : nil
    }

    private static let browsers: Set<String> = [
        "com.google.Chrome", "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser",
        "com.microsoft.edgemac", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "org.chromium.Chromium", "com.apple.Safari", "ai.perplexity.comet",
        "app.zen-browser.zen", "com.kagi.kagimacOS", "com.duckduckgo.macos.browser", "net.imput.helium",
        "com.browseros.BrowserOS", "com.sigmaos.sigmaos.macos", "net.waterfox.waterfox", "org.mozilla.librewolf",
        "com.apple.SafariTechnologyPreview",
    ]

    /// FaceTime's own windows, which name nothing.
    private static let faceTimeOwn: Set<String> = ["General", "Settings", "Preferences", "Blocked", "Video", "Window"]

    private static func name(in title: String, app: CallApp) -> String? {
        switch app.name {
        case "WhatsApp": first(/(.+) [-–—] WhatsApp (?:voice |video |group )*call/, title)
        case "Zoom": zoom(title)
        case "Microsoft Teams": teams(title) ?? teamsWindow(title)
        case "Webex": first(/(.+?) [-–—] Webex/, title)
        case "Slack": slack(title)
        case "FaceTime": title.hasPrefix("FaceTime") ? first(/FaceTime with (.+)/, title) : (faceTimeOwn.contains(title) ? nil : title)
        default: browsers.contains(app.id) ? browser(title) : nil
        }
    }

    private static func zoom(_ title: String) -> String? {
        guard let topic = first(/(.+?) [-–—] Zoom/, title), !["Zoom", "Zoom Meeting", "Zoom Webinar", "Launch Meeting", "Join Meeting"].contains(topic),
              !topic.contains("Personal Meeting Room") else { return nil }
        return topic
    }

    private static let teamsTabs = ["Activity", "Calendar", "Chat", "Teams", "Files", "Assignments", "Settings", "Calls", "People", "Notifications", "OneDrive", "Apps"]

    /// The Teams app on the Mac titles a call's window with the person or the subject alone, and the pre-join window
    /// `Meeting join | Subject`. The main window carries a tab word in front.
    private static func teamsWindow(_ title: String) -> String? {
        guard !title.hasSuffix("Microsoft Teams"), !title.hasSuffix("(work or school)"),
              !["Window", "Notification", "Meeting", "Teams NRC", "Microsoft Teams", "Copilot", "Meet", "Communities", "Search", "(No title)"].contains(title), !title.localizedCaseInsensitiveContains("sharing"),
              !teamsTabs.contains(where: { title == $0 || title.hasPrefix($0 + " |") }) else { return nil }
        if let call = first(/Meeting (?:join|compact view) \| ([^|]+?)(?: \| .*)?/, title) { return call }
        return title.contains("|") ? nil : title
    }

    /// `Subject | Microsoft Teams` or `Name | Microsoft Teams`. The app's own tabs carry a tab word in front.
    private static func teams(_ title: String) -> String? {
        guard var name = first(/(.+?) \| Microsoft Teams(?: \(work or school\))?/, title) else { return nil }
        if teamsTabs.contains(where: { name == $0 || name.hasPrefix($0 + " |") }) { return nil }
        name = name.replacing(/^Meeting\ (?:(?:join|compact\ view)\ \|\ |with\ )/, with: "")
        name = name.replacing(/\ \|\ .*/, with: "")
        return ["Meeting", "Copilot", "Meet", "Communities", "Search", "(No title)"].contains(name) ? nil : name
    }

    /// Only a huddle's own window; the main Slack window shows whatever channel is open.
    private static func slack(_ title: String) -> String? {
        first(/Huddle(?: in| with|:) (.+?)(?: [-–—] .*)?/, title) ?? first(/(.+?) [-–—] Huddle(?: [-–—] .*)?/, title)
    }

    /// The front tab of a browser window: Google Meet, or Teams or Zoom on the web.
    private static func browser(_ title: String) -> String? {
        let page = title.replacing(/\ [-–—]\ (?:Google Chrome|Brave|Microsoft\u{200B}? Edge|Mozilla Firefox|Vivaldi|Opera|Chromium|Arc|Audio playing|Camera and microphone recording|Camera recording|Microphone recording|High memory usage|Memory usage|Tab content shared|Desktop content shared|Video playing in picture-in-picture|Audio muted|Pinned|Part of )\b.*/, with: "")
            .replacing(/\ and\ [0-9]+\ more\ (?:pages?|tabs?)\b.*/, with: "")
        if let meeting = first(/(?:Google Meet [-–—] )?Meet [-–—] (.+)/, page) {
            return meeting.wholeMatch(of: /[a-z]{3}-[a-z]{4}-[a-z]{3}/) == nil ? meeting : nil
        }
        return teams(page) ?? zoom(page)
    }

    private static func first(_ pattern: Regex<(Substring, Substring)>, _ title: String) -> String? {
        title.wholeMatch(of: pattern).map { String($0.1) }
    }

    /// Drops the invisible direction marks WhatsApp puts in its titles, and an unread count like `(3) `.
    private static func clean(_ title: String) -> String {
        String(String.UnicodeScalarView(title.unicodeScalars.filter { $0.properties.generalCategory != .format }))
            .replacing(/^\(\d+\)\ /, with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func isOwn(_ name: String, user: String) -> Bool {
        !user.isEmpty && (name.caseInsensitiveCompare(user) == .orderedSame
            || name.localizedCaseInsensitiveContains(user + "'s") || name.localizedCaseInsensitiveContains(user + "’s"))
    }
}
