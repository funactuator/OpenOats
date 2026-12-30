import OatsCore
import Testing

@Suite struct CallPeopleTests {
    private func app(_ id: String) -> CallApp { CallApp.of(id)! }

    private func name(_ id: String, _ windows: UINode..., user: String = "Asha Rao") -> String? {
        var roster = CallRoster()
        if let read = CallPeople.read(app(id), windows: windows) { roster.add(read) }
        return roster.name(user: user)
    }

    private func button(_ label: String, id: String = "") -> UINode { UINode("AXButton", description: label, identifier: id) }
    private func text(_ value: String) -> UINode { UINode("AXStaticText", value: value) }

    // MARK: Zoom

    private func zoom(_ children: UINode...) -> UINode { UINode("AXWindow", identifier: "zm.meeting.window.main", children: children) }
    private func box(_ description: String) -> UINode { UINode("AXTabGroup", description: description) }
    private func row(_ name: String, _ kind: String = "PANELIST") -> UINode {
        UINode("AXRow", children: [UINode("AXCell", identifier: "ZMHCTableItemType_\(kind)", children: [text(name)])])
    }

    @Test func readsZoomBoxesWhenTheUserIsKnownByName() {
        let window = zoom(box("Ravi Kumar, Computer audio muted, Video off"), box("Asha Rao, Computer audio unmuted, Video on"),
                          box("Meera Shah, PhD, Computer audio muted, Video off, active speaker"))
        #expect(name("us.zoom.xos", window) == "Ravi Kumar, Meera Shah, PhD")
        // Which box is the user's is unknown: no name, also with two.
        #expect(name("us.zoom.xos", window, user: "asharao") == nil)
        #expect(name("us.zoom.xos", zoom(box("Ravi, Computer audio muted"), box("Asha, Computer audio muted"))) == nil)
    }

    @Test func readsZoomsPeoplePanelAndItsCount() {
        let window = zoom(button("Open participants panel, open, 5 participants", id: "participant"), button("", id: "leave"),
                          UINode("AXOutline", description: "Participants list",
                                 children: [row("Asha (Host, me)"), row("Ravi"), row("Meera (Guest)"), row("Kiran", "WAITINGLIST")]))
        #expect(name("us.zoom.xos", window) == "Ravi, Meera +2")
    }

    @Test func givesNoZoomNameWithoutProofOfTheCall() {
        let tile = box("Ravi, Computer audio muted, Video off")
        #expect(name("us.zoom.xos", UINode("AXWindow", title: "Zoom Workplace", children: [tile, box("Asha Rao, Computer audio muted")])) == nil)
        #expect(name("us.zoom.xos", zoom(tile), zoom(tile)) == nil)
        #expect(name("us.zoom.xos", zoom(button("Join"))) == nil)
    }

    // MARK: Teams

    private func item(_ description: String, _ role: String = "AXMenuItem") -> UINode { UINode(role, description: description) }
    private var hangUp: UINode { UINode("AXButton", domID: "hangup-button") }

    @Test func readsTeamsBoxes() {
        let call = UINode("AXWindow", children: [
            hangUp, item("Myself video, Bad network connection indicator, Asha R, Unmuted, Has context menu", "AXImage"),
            item("Ravi Kumar (Guest), Context menu is available"), item("Shah, Meera, muted, Context menu is available"),
            item("Unknown user, Context menu is available"), item("Kiran, Some new status, Context menu is available"),
        ])
        #expect(name("com.microsoft.teams2", call) == "Ravi Kumar, Shah, Meera")
        // Menus in a chat window carry the same words.
        let chat = UINode("AXWindow", children: [item("Dev, Context menu is available")])
        #expect(name("com.microsoft.teams2", chat) == nil)
        #expect(name("com.microsoft.teams2", chat, call) == "Ravi Kumar, Shah, Meera")
    }

    @Test func readsTeamsPeopleListAndItsCountOnceThoughTwoWindowsShowIt() {
        func person(_ name: String, _ rest: String) -> UINode { UINode("AXRow", description: "\(name), \(rest)", children: [text(name)]) }
        let call = UINode("AXWindow", children: [
            button("Leave (⌘⇧H)"), button("Mute mic"), text("In this meeting, 4 total"),
            UINode("AXOutline", description: "Attendees", children: [person("Asha Rao", "Organizer, Muted"), person("Ravi", "Attendee")]),
        ])
        let compact = UINode("AXWindow", title: "Meeting compact view | Budget", children: [hangUp])
        #expect(name("com.microsoft.teams2", call, compact) == "Ravi +2")
    }

    // MARK: Slack

    private func huddleBox(_ domID: String, _ label: String) -> UINode {
        UINode("AXGroup", domID: "huddle-grid-gridcell-\(domID)", children: [button(label)])
    }

    @Test func readsSlackHuddleBoxes() {
        let huddle = UINode("AXWindow", children: [
            button("Leave Huddle"), huddleBox("self_U0AAAAAAAAA", "View Asha's profile"),
            huddleBox("1f2e_U0BBBBBBBBB", "View Ravi's profile"), huddleBox("9c8d_U0BBBBBBBBB", "View Ravi's profile"),
            huddleBox("5a6b_U0CCCCCCCCC", "View Ravi’s profile"), huddleBox("7777_pending", "View Meera's profile"),
        ])
        #expect(name("com.tinyspeck.slackmacgap", huddle) == "Ravi, Ravi")
        #expect(name("com.tinyspeck.slackmacgap", UINode("AXWindow", children: Array(huddle.children.dropFirst()))) == nil)
    }

    // MARK: Meet

    private func meet(_ children: [UINode], at url: String = "https://meet.google.com/abc-defg-hij") -> UINode {
        UINode("AXWebArea", url: url, children: [button("Leave call"), button("Turn off microphone (⌘ + d)")] + children)
    }

    private func tile(_ text: String) -> UINode { UINode("AXGroup", classes: ["oZRSLe"], children: [self.text(text)]) }

    @Test func readsMeetsPeopleList() {
        func person(_ name: String, _ shown: String? = nil) -> UINode {
            UINode("AXGroup", description: name, children: [text(shown ?? name)])
        }
        let list = UINode("AXList", description: "Participants",
                          children: [person("Asha R", "Asha R (You)"), person("Ravi"), person("Meera")])
        #expect(name("com.google.Chrome", meet([list, tile("Ravi")])) == "Ravi, Meera")
    }

    @Test func readsMeetsBoxes() {
        let boxes = [tile("You"), tile("Ravi K."), tile("Ravi K. (Presenting)"), tile("Your presentation"), tile("Your camera is on.")]
        #expect(name("com.brave.Browser", meet(boxes)) == "Ravi K.")
        #expect(name("com.google.Chrome", meet(boxes, at: "https://meet.google.com/landing")) == nil)
        #expect(name("com.apple.Safari", meet(boxes)) == nil)
        #expect(name("com.google.Chrome", meet([tile("Ravi"), tile("Meera")])) == nil)
    }

    // MARK: Over a Call

    @Test func keepsEveryoneSeenInTheOrderTheyCame() {
        var roster = CallRoster()
        roster.add(CallRead(tiles: [.init("Ravi"), .init("Asha Rao")]))
        #expect(roster.name(user: "Asha Rao") == "Ravi")
        roster.add(CallRead(tiles: [.init("Meera"), .init("Asha Rao")]))
        roster.add(CallRead(tiles: [.init("Kiran"), .init("Ravi")]))
        #expect(roster.name(user: "Asha Rao") == "Ravi, Meera")
        roster.add(CallRead(count: 3))
        #expect(roster.name(user: "Asha Rao") == "Ravi, Meera +1")
        #expect(roster.name(user: "Rao, Asha") == "Ravi, Meera +1")
    }

    // MARK: What is kept

    @Test func keepsWordsOfTheCallWindowOnly() {
        let chat = UINode("AXWindow", title: "Chat | Dev", children: [text("a private message")])
        let call = UINode("AXWindow", children: [hangUp, text("In this meeting")])
        let dump = CallPeople.dump(app("com.microsoft.teams2"), windows: [chat, call])
        #expect(dump.contains("In this meeting") && !dump.contains("private") && !dump.contains("Dev"))
        let channel = UINode("AXWindow", children: [text("a private message"), huddleBox("x_U0BBBBBBBBB", "View Ravi's profile")])
        let slack = CallPeople.dump(app("com.tinyspeck.slackmacgap"), windows: [channel])
        #expect(slack.contains("View Ravi's profile") && !slack.contains("private"))
        #expect(CallPeople.dump(app("us.zoom.xos"), windows: [zoom(box(String(repeating: "a", count: 500)))], limit: 1).count < 100)
    }

    @Test func takesNoStateOrIconWordForAName() {
        func teams(_ label: String) -> [String] {
            let window = UINode("AXWindow", children: [UINode("AXButton", domID: "hangup-button"), UINode("AXMenuItem", description: label)])
            return CallPeople.read(CallApp.of("com.microsoft.teams2")!, windows: [window])?.tiles.map(\.name) ?? []
        }
        #expect(teams("Myself video, Rao, Asha, Unmuted, Has context menu") == ["Rao, Asha"])
        #expect(teams("Ravi Kumar, Organizer, Context menu is available") == ["Ravi Kumar"])
        #expect(teams("Ravi Kumar, Some Word, Context menu is available") == [])
    }
}
