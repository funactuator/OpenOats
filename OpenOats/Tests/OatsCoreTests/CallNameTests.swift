import OatsCore
import Testing

@Suite struct CallNameTests {
    private func name(_ app: String, _ titles: String...) -> String? {
        CallName.of(CallApp.of(app)!, titles: titles, user: "Asha Rao")
    }

    @Test func readsTheCallWindowOfEachApp() {
        #expect(name("net.whatsapp.WhatsApp", "\u{200E}WhatsApp", "\u{200E}Ravi Textiles - WhatsApp voice call") == "Ravi Textiles")
        #expect(name("net.whatsapp.WhatsApp", "Family - WhatsApp video call") == "Family")
        #expect(name("us.zoom.xos", "Zoom Workplace", "Weekly sync - Zoom") == "Weekly sync")
        #expect(name("com.microsoft.teams2", "Chat | Ravi | Acme | a@b.com | Microsoft Teams", "Budget review | Microsoft Teams") == "Budget review")
        #expect(name("com.microsoft.teams2", "Meeting with Ravi Kumar | Microsoft Teams") == "Ravi Kumar")
        // The titles the Teams app on the Mac really shows during a call: no "| Microsoft Teams" at the end.
        #expect(name("com.microsoft.teams2", "Chat | Project - Internal", "Meera Shah", "Window") == "Meera Shah")
        #expect(name("com.microsoft.teams2", "Chat | Acme | new-joiners", "Chat | Ravi Kumar", "Meeting join | Quick Sync", "Quick Sync", "Window") == "Quick Sync")
        #expect(name("com.microsoft.teams2", "Chat | Ravi Kumar", "Calendar", "Microsoft Teams", "Window") == nil)
        #expect(name("com.tinyspeck.slackmacgap", "general (Channel) - Acme - Slack", "Huddle in #design - Acme") == "#design")
        #expect(name("com.google.Chrome", "Meet - Design review - Camera and microphone recording - Google Chrome - Work") == "Design review")
        #expect(name("com.brave.Browser", "Standup | Microsoft Teams - Brave") == "Standup")
        #expect(name("com.apple.FaceTime", "FaceTime with Ravi") == "Ravi")
    }

    @Test func givesNoNameRatherThanAWrongOne() {
        #expect(name("net.whatsapp.WhatsApp", "WhatsApp") == nil)
        #expect(name("us.zoom.xos", "Zoom Meeting", "Asha Rao's Zoom Meeting - Zoom") == nil)
        #expect(name("com.microsoft.teams2", "Calendar | Microsoft Teams", "Teams NRC") == nil)
        #expect(name("com.google.Chrome", "Meet - abc-defg-hij - Google Chrome") == nil)
        #expect(name("com.google.Chrome", "Inbox - Gmail - Google Chrome") == nil)
        #expect(name("com.apple.FaceTime", "FaceTime") == nil)
        #expect(name("us.zoom.xos", "One - Zoom", "Two - Zoom") == nil)
    }
}
