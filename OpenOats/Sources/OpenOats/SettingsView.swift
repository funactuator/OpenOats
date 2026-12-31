import OatsCore
import SwiftUI

/// Settings: General, AI, Advanced.
struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        TabView {
            GeneralTab(model: model).tabItem { Label("General", systemImage: "gearshape") }
            AITab(model: model).tabItem { Label("AI", systemImage: "sparkles") }
            AdvancedTab(model: model).tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
        }
        .accessibilityIdentifier("settings.tabView")
        .frame(width: 540, height: 480)
    }
}

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            LabeledContent("Notes folder") {
                HStack {
                    Text(model.settings.notesFolder.path(percentEncoded: false)).lineLimit(1).truncationMode(.middle)
                    Button("Choose…", action: model.chooseNotesFolder)
                }
            }
            Picker("Language", selection: model.language) {
                Text("Same as Mac (\(SettingsModel.languageName(OatsCore.Settings().meetingLanguage)))").tag("")
                ForEach(model.languages, id: \.self) { Text(SettingsModel.languageName($0)).tag($0) }
            }
            LabeledContent("Shortcut") {
                HStack {
                    Text(model.recordingHotkey ? "Press a shortcut…" : model.hotkey?.label ?? "Off").foregroundStyle(.secondary)
                    Button(model.recordingHotkey ? "Cancel" : "Change…") {
                        model.recordingHotkey ? model.endHotkeyRecording() : model.recordHotkey()
                    }
                    if model.hotkey != nil, !model.recordingHotkey { Button("Turn Off") { model.hotkey = nil } }
                }
            }
            Section {
                Toggle(isOn: $model.settings.askToRecordCalls) { SettingLabel("Ask to record", "When a call starts.") }
                    .accessibilityIdentifier("settings.askToRecordCalls")
                ForEach(model.settings.ignoredCallApps, id: \.self) { id in
                    LabeledContent("Muted: \(CallApp.named(id)?.name ?? id)") {
                        Button("Ask Again") { model.settings.ignoredCallApps.removeAll { $0 == id } }
                    }
                }
            } header: { Text("Call alerts") } footer: {
                Text("Zoom, Teams, FaceTime, Slack, browser and more.").foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: model.calendarTitles) { SettingLabel("Calendar names", "Name calls from your calendar.") }
                    .accessibilityIdentifier("settings.titleFromCalendar")
                if model.calendarDenied {
                    LabeledContent("Calendar blocked") {
                        Button("Open Settings") { NSWorkspace.shared.open(CalendarTitles.privacySettings) }
                    }
                }
            } header: { Text("Calendar") } footer: {
                Text("Your calendar stays on this Mac.").foregroundStyle(.secondary)
            }
            if GoogleOAuthClient.configured { GoogleSection(model: model) }
            Section {
                TextEditor(text: $model.vocabulary).font(.body).frame(height: 110)
            } header: { Text("Special words") } footer: {
                Text("Names, one per line. Needs Notes on.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: model.refreshCalendarAccess)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshCalendarAccess() }
    }
}

/// Connect, the two features (each needing its own scope), and the Drive folder.
struct GoogleSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let google = model.settings.google
        Section {
            if google.connected {
                LabeledContent(google.email ?? "Connected") { Button("Disconnect", action: model.disconnectGoogle) }
            } else if model.googleConnecting != nil {
                LabeledContent("Finish in your browser…") { Button("Cancel", action: model.cancelGoogle) }
            } else {
                LabeledContent("Google account") { Button("Connect…", action: model.connectGoogle) }
            }
            if let problem = model.googleProblem { Text(problem).foregroundStyle(.secondary) }
            Toggle(isOn: $model.settings.google.calendarTitles) { SettingLabel("Google names", "Name calls from Google Calendar.") }
                .disabled(!google.scopes.contains(.calendar))
            if google.connected, !google.scopes.contains(.calendar) {
                Text("Calendar blocked. Disconnect, then connect again.").foregroundStyle(.secondary)
            }
            Toggle(isOn: $model.settings.google.driveCopy) { SettingLabel("Copy to Drive", "Your notes, and audio if kept.") }
                .disabled(!google.scopes.contains(.drive))
            if google.connected, !google.scopes.contains(.drive) {
                Text("Drive blocked. Disconnect, then connect again.").foregroundStyle(.secondary)
            }
            if google.copiesToDrive {
                if let id = google.driveFolderID {
                    LabeledContent("Drive folder") { Link("Open in Drive", destination: URL(string: "https://drive.google.com/drive/folders/\(id)")!) }
                } else {
                    TextField("Drive folder", text: $model.settings.google.driveFolderName)
                }
                if let problem = model.driveProblem { Text(problem).foregroundStyle(.secondary) }
            }
        } header: { Text("Google account") } footer: {
            Text("OpenOats can't see your other Drive files.").foregroundStyle(.secondary)
        }
    }
}

struct AITab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            BackendSection(
                title: "Notes", offName: "Off", presets: Preset<NotesBackendType>.all,
                footer: "Online services get your transcript.",
                choice: model.choice(\.notes, presets: Preset<NotesBackendType>.all, off: .none, custom: .openAICompatible),
                config: $model.settings.notes, key: model.apiKey(\.notes), status: model.notesTest, test: model.testNotes
            )
            .accessibilityIdentifier("settings.notesBackend")
            BackendSection(
                title: "Speech to text", offName: "This Mac", presets: Preset<TranscriptionBackendType>.all,
                footer: "This Mac keeps your audio private.",
                choice: model.choice(\.transcription, presets: Preset<TranscriptionBackendType>.all, off: .onDevice, custom: .openAIStyle),
                config: $model.settings.transcription, key: model.apiKey(\.transcription), status: model.transcriptionTest,
                test: model.testTranscription
            )
            .accessibilityIdentifier("settings.transcriptionBackend")
        }
        .formStyle(.grouped)
    }
}

/// One backend slot: off, a Preset (address and model prefilled as placeholders), or a custom server.
struct BackendSection<Kind: Codable & Sendable & Hashable>: View {
    let title: String, offName: String, presets: [Preset<Kind>], footer: String
    @Binding var choice: String
    @Binding var config: BackendConfig<Kind>
    @Binding var key: String
    let status: String?
    let test: () -> Void

    var body: some View {
        Section {
            Picker("Service", selection: $choice) {
                Text(offName).tag("")
                ForEach(presets, id: \.name) { Text($0.name).tag($0.name) }
                Text("Own server").tag("custom")
            }
            if !choice.isEmpty {
                let preset = presets.first { $0.name == choice }
                TextField("Address", text: $config.address.orEmpty, prompt: Text(preset?.address ?? "http://localhost:8000/v1"))
                TextField("Model", text: $config.model.orEmpty, prompt: Text(preset?.model ?? "Automatic"))
                if preset?.needsKey ?? true { KeyField(key: $key) }
                HStack {
                    Button("Test", action: test)
                    if let status { Text(status).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
        } header: { Text(title) } footer: { Text(footer).foregroundStyle(.secondary) }
    }
}

/// The API key, saved on Return, on leaving the field or after a pause in typing, not per keystroke.
struct KeyField: View {
    @Binding var key: String
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        SecureField("Key", text: Binding { draft ?? key } set: { draft = $0 })
            .focused($focused)
            .onSubmit(save)
            .onChange(of: focused) { if !focused { save() } }
            .task(id: draft) {
                guard draft != nil, (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
                save()
            }
            .onDisappear(perform: save)
    }

    private func save() {
        if let draft, draft != key { key = draft }
        draft = nil
    }
}

/// A setting's name with a small line under it.
struct SettingLabel: View {
    let title: String, help: String

    init(_ title: String, _ help: String) { self.title = title; self.help = help }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(help).font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel
    @State private var resetting = false

    var body: some View {
        Form {
            Section {
                TextEditor(text: model.notesPrompt).font(.body.monospaced()).frame(minHeight: 240)
                Button("Reset") { resetting = true }.disabled(model.settings.notesPrompt == nil)
                    .confirmationDialog("Reset instructions?", isPresented: $resetting) {
                        Button("Reset", role: .destructive) { model.settings.notesPrompt = nil }
                    } message: {
                        Text("Your text will be lost.")
                    }
            } header: { Text("Notes instructions") } footer: {
                Text("Tells the AI how to write notes.").foregroundStyle(.secondary)
            }
            Toggle(isOn: $model.settings.deleteAudioAfterProcessing) {
                VStack(alignment: .leading, spacing: 2) {
                    SettingLabel("Delete audio", "After the notes are ready.")
                    Label("Deleted for good. No playback.", systemImage: "exclamationmark.triangle")
                        .labelStyle(.titleAndIcon).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                Picker("Remove echo", selection: $model.settings.echoCleaner) {
                    ForEach(EchoCleaner.allCases, id: \.self) { Text($0.installed ? $0.name : "\($0.name), not available").tag($0) }
                }
                .accessibilityIdentifier("settings.echoCleaner")
            } footer: {
                Text("Cleans your voice. The recording stays.").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Share usage data", isOn: $model.settings.shareUsage)
            } footer: {
                Text("Call count, length and language, your Mac's language and region, and a random ID. Never audio, text or names.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
