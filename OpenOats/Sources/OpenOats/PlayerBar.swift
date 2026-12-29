import AVFoundation
import OatsCore
import SwiftUI

/// Plays a Meeting's tracks together.
@MainActor
final class MeetingPlayer: ObservableObject {
    static let rates: [Float] = [1, 1.25, 1.5, 2]

    @Published private(set) var ready = false
    @Published private(set) var playing = false
    @Published private(set) var time: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    /// True while the echo-free Mic track is being made; the tracks as recorded play meanwhile.
    @Published private(set) var cleaning = false
    @Published var rate: Float = 1 {
        didSet {
            player?.defaultRate = rate
            if playing { player?.rate = rate }
        }
    }
    var scrubbing = false
    private var player: AVPlayer?
    private var observer: Any?
    private var urls: [URL] = []
    private var usingClean: EchoCleaner?

    /// Does nothing for the files already loaded, so a Rename doesn't stop playback. Plays the Mic track without
    /// the far side's echo, making that copy first if need be; on failure the tracks stay as recorded.
    func load(_ files: [URL]) async {
        if files != urls {
            unload()
            guard !files.isEmpty, await open(files), !Task.isCancelled else { return }
            urls = files
        }
        let cleaner = AppModel.shared.settings.load().echoCleaner
        guard let pair = CleanAudio.pair(in: files), usingClean != cleaner else { return }
        cleaning = true
        let clean = await AppModel.cleaner.clean(files, with: cleaner)
        guard !Task.isCancelled, urls == files else { return }
        cleaning = false
        guard let clean else { return }
        let resume = playing, position = time
        guard await open(files.map { $0 == pair.mic ? clean : $0 }), urls == files else { return }
        usingClean = cleaner
        seek(to: position)
        if resume { play() }
    }

    /// Replaces what is playing with these files.
    private func open(_ files: [URL]) async -> Bool {
        guard let composition = try? await TrackAudio.composition(of: files), !Task.isCancelled else { return false }
        duration = composition.duration.seconds
        let item = AVPlayerItem(asset: composition)
        item.audioTimePitchAlgorithm = .timeDomain
        if let player {
            player.replaceCurrentItem(with: item)
            return true
        }
        let player = AVPlayer(playerItem: item)
        player.defaultRate = rate
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                self.playing = player.rate != 0
                if !self.scrubbing { self.time = min(max(0, now.seconds), self.duration) }
            }
        }
        self.player = player
        ready = true
        return true
    }

    /// Releases the audio files.
    func unload() {
        pause()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        urls = []
        usingClean = nil
        cleaning = false
        time = 0
        ready = false
    }

    func play() {
        if time >= duration - 0.1 { seek(to: 0) }
        player?.play()
        playing = player != nil
    }

    func pause() {
        player?.pause()
        playing = false
    }

    func toggle() { playing ? pause() : play() }

    func seek(to seconds: TimeInterval) {
        time = min(max(0, seconds), duration)
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func play(from seconds: TimeInterval) {
        seek(to: seconds)
        play()
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s < 3600 ? String(format: "%02d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
    }
}

/// The bar pinned under the Meeting file.
struct PlayerBar: View {
    @ObservedObject var player: MeetingPlayer
    let spaceToggles: Bool

    var body: some View {
        HStack(spacing: Theme.s2) {
            Button { player.seek(to: player.time - 10) } label: { Image(systemName: "gobackward.10") }
                .help("Back 10 seconds").accessibilityLabel("Back 10 seconds")
            Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill") }
                .help(player.playing ? "Pause (Space)" : "Play (Space)").accessibilityLabel(player.playing ? "Pause" : "Play")
                .keyboardShortcut(spaceToggles ? KeyboardShortcut(.space, modifiers: []) : nil)
            Button { player.seek(to: player.time + 10) } label: { Image(systemName: "goforward.10") }
                .help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds")
            Text(MeetingPlayer.clock(player.time)).padding(.leading, Theme.s2)
            Slider(value: Binding { player.time } set: { player.seek(to: $0) }, in: 0...max(player.duration, 0.1)) {
                player.scrubbing = $0
            }
            .controlSize(.small).tint(Theme.accent).accessibilityLabel("Position")
            Text(MeetingPlayer.clock(player.duration))
            if player.cleaning {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text("Cleaning audio…").help("Removing echo. You can play the recording as it is meanwhile.")
            }
            Menu(Self.label(player.rate)) {
                Picker("Speed", selection: $player.rate) {
                    ForEach(MeetingPlayer.rates, id: \.self) { Text(Self.label($0)).tag($0) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .frame(width: 40).help("Playback speed").accessibilityLabel("Playback speed")
        }
        .buttonStyle(QuietButtonStyle(square: true))
        .font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink2)
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s2)
        .background(Theme.canvas)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.player")
    }

    static func label(_ rate: Float) -> String { "\(rate.formatted())x" }
}
