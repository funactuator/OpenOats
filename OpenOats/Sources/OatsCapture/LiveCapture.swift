import CoreAudio
import Foundation
import IOKit.pwr_mgt
import OatsCore

/// Live capture for the Recorder: the Mic track from the default input device and the System track from a process tap
/// on the default output device. Follows default-device changes (AirPods connect/disconnect) and rebuilds a track that
/// stops delivering, without stopping the recording; the Recorder writes silence over the gap. Keeps the Mac from
/// idle-sleeping while started.
public final class LiveCapture: CaptureSource, @unchecked Sendable {
    /// A track that delivers nothing for this long is rebuilt.
    static let stallAfter: TimeInterval = 4
    private let queue = DispatchQueue(label: "openoats.capture", qos: .userInitiated)
    private let onProblem: @Sendable (String) -> Void
    private lazy var mic = MicCapture(queue: queue)
    private let system = SystemAudioCapture()
    private let rawMic = RawMicCapture()
    private var deliverRaw: (@Sendable (RawMicAudio) -> Void)?
    private var deliver: (@Sendable (CapturedAudio) -> Void)?
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var pending: [Track: DispatchWorkItem] = [:]
    private var watchdog: DispatchSourceTimer?
    /// Mics that went silent since the last default-input change; skipped when picking the next one.
    private var stalledMics: Set<AudioDeviceID> = []
    /// Last default-device change or mic hardware format change, on the `Activity` clock.
    private var routeChangedAt = -TimeInterval.infinity
    private var micRebuiltAt = -TimeInterval.infinity
    private var lastProblem: [Track: String] = [:]
    /// Rebuilds of the System track in a row that brought no audio.
    private var systemTries = 0
    /// System audio has come through on this Mac before, so no permission prompt can be waiting for an answer.
    private var systemHasWorked: Bool {
        get { UserDefaults.standard.bool(forKey: "systemAudioHasWorked") }
        set { UserDefaults.standard.set(newValue, forKey: "systemAudioHasWorked") }
    }
    private var assertion: IOPMAssertionID = 0

    /// `onProblem` gets trouble that doesn't stop the recording (a mic that can't start, a track that can't be rebuilt),
    /// on a background thread or, for the mic at start, on the caller's.
    public init(onProblem: @escaping @Sendable (String) -> Void = { _ in }) {
        self.onProblem = onProblem
    }

    public func onRawMic(_ deliver: @escaping @Sendable (RawMicAudio) -> Void) { queue.sync { deliverRaw = deliver } }

    public func start(_ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        try queue.sync {
            guard self.deliver == nil else { return }
            self.deliver = deliver
            // A mic that can't start (input mid Bluetooth A2DP ↔ HFP switch) doesn't lose the meeting: record system
            // audio and let the watchdog retry the mic, and the other way round: one side is better than none.
            var problems: [Track: any Error] = [:]
            do { try startMic() } catch { problems[.mic] = error }
            do { try system.start(deliver) } catch { problems[.system] = error }
            if let error = problems[.system], problems[.mic] != nil {
                teardown()
                throw error
            }
            followRawMic()
            for (track, error) in problems {
                lastProblem[track] = error.localizedDescription
                onProblem(error.localizedDescription)
            }
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "OpenOats is recording a meeting" as CFString, &assertion)
            listen(kAudioHardwarePropertyDefaultInputDevice) {
                $0.mic.devicesChanged()
                $0.routeChanged(rebuildMic: true)
            }
            // The tap is bound to the output device's UID. Output changes (Bluetooth A2DP ↔ HFP) can also silence the
            // mic; rebuilding it here would cost ~0.5 s of speech each time, so the watchdog handles that, with every mic
            // eligible again.
            listen(kAudioHardwarePropertyDefaultOutputDevice) {
                $0.mic.devicesChanged()
                $0.routeChanged(rebuildMic: false)
                $0.systemTries = 0
                $0.rebuild(.system, deviceChanged: true)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.checkStalls() }
            timer.resume()
            watchdog = timer
        }
    }

    public func stop() { queue.sync { teardown() } }

    private func teardown() {
        for (address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
        listeners = []
        pending.values.forEach { $0.cancel() }
        pending = [:]
        watchdog?.cancel()
        watchdog = nil
        rawMic.follow(nil, nil)
        mic.stop()
        system.stop()
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        assertion = 0
        deliver = nil
    }

    private func listen(_ selector: AudioObjectPropertySelector, _ action: @escaping (LiveCapture) -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self.map(action) }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
            listeners.append((address, block))
        }
    }

    /// A default device or the mic's hardware format changed: every mic is eligible again, and silence that follows
    /// isn't held against the mic.
    private func routeChanged(rebuildMic: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        routeChangedAt = now
        stalledMics = []
        if rebuildMic { rebuild(.mic, deviceChanged: true, after: Self.routeRebuildDelay(sinceLast: now - micRebuiltAt)) }
    }

    /// A burst of route changes causes one rebuild, and at most one every 2 s.
    static func routeRebuildDelay(sinceLast: TimeInterval) -> TimeInterval {
        max(0.5, 2 - sinceLast)
    }

    /// Whether a mic silent for `silentFor` seconds is to blame: not if a route changed shortly before it went silent.
    static func blamesMic(silentFor: TimeInterval, sinceRouteChange: TimeInterval) -> Bool {
        sinceRouteChange > silentFor + 2
    }

    /// Rebuilds `track` after a short pause, so a burst of device notifications causes one rebuild.
    private func rebuild(_ track: Track, deviceChanged: Bool, after delay: TimeInterval? = nil) {
        if deviceChanged, track == .mic { stalledMics = [] }
        pending[track]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let deliver else { return }
            pending[track] = nil
            if track == .mic { micRebuiltAt = ProcessInfo.processInfo.systemUptime }
            do {
                if track == .mic { try startMic() } else { try system.start(deliver) }
                lastProblem[track] = nil
            } catch {
                // Retried by the watchdog; report each distinct problem once.
                let message = error.localizedDescription
                if lastProblem[track] != message { onProblem(message) }
                lastProblem[track] = message
            }
            if track == .mic { followRawMic() }
        }
        pending[track] = item
        queue.asyncAfter(deadline: .now() + (delay ?? (deviceChanged ? 0.5 : 0)), execute: item)
    }

    /// CoreAudio can announce a new default device before a Bluetooth device has finished connecting, or a mic can go
    /// silent after an HFP switch, with no further notification. Rebuild whatever stopped delivering.
    private func checkStalls() {
        let silent = mic.activity.age
        mic.updateGain()
        rawMic.check()
        // A Bluetooth headset profile switch can rebind the input unit with no notification, leaving the engine running
        // and silent; a silent mic no longer bound the way its tap was made is rebuilt now, as a route change. A fresh
        // engine reads its binding back, so it is never rebound.
        if pending[.mic] == nil, mic.missesVoiceProcessing || (silent >= 1 && mic.isRebound) {
            routeChanged(rebuildMic: true)
        } else if silent >= Self.stallAfter, pending[.mic] == nil {
            if Self.blamesMic(silentFor: silent, sinceRouteChange: ProcessInfo.processInfo.systemUptime - routeChangedAt) {
                // Voice processing is to blame before the mic is.
                if mic.processed { mic.giveUpVoiceProcessing() } else { stalledMics.insert(mic.device) }
            }
            rebuild(.mic, deviceChanged: false)
        }
        let outputRunning = AudioDevices.defaultOutput.flatMap { AudioDevices.value($0, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) } == 1
        let delivered = system.activity.delivered, age = system.activity.age
        if delivered, !systemHasWorked { systemHasWorked = true }
        if system.activity.flowing, age < 1 { systemTries = 0 }
        if pending[.system] == nil, Self.rebuildsSystem(started: system.started, hasWorked: delivered || systemHasWorked,
                                                        silentFor: age, outputRunning: outputRunning, tries: systemTries) {
            systemTries += 1
            rebuild(.system, deviceChanged: false)
        }
    }

    /// A tap that couldn't start is tried again. A running one only delivers while the output device runs, so an idle one
    /// isn't stalled; nor is one on a Mac where none ever delivered (the system-audio permission prompt may be up, and
    /// Core Audio blocks teardown until it is answered). Tries in a row get further apart, up to 32 s.
    static func rebuildsSystem(started: Bool, hasWorked: Bool, silentFor: TimeInterval, outputRunning: Bool, tries: Int) -> Bool {
        silentFor >= stallAfter * Double(1 << min(tries, 3)) && (!started || (hasWorked && outputRunning))
    }

    /// The raw mic, only beside a voice-processed Mic track: a plain one is the raw mic. After the tracks have started,
    /// as Core Audio starts things one by one.
    private func followRawMic() { rawMic.follow(mic.processed ? mic.device : nil, deliverRaw) }

    private func startMic() throws {
        guard let deliver else { return }
        guard let device = AudioDevices.fallbackMic(excluding: stalledMics) ?? AudioDevices.defaultInput else {
            mic.stop()
            throw CaptureError.noInputDevice
        }
        try mic.start(device: device, deliver)
    }
}
