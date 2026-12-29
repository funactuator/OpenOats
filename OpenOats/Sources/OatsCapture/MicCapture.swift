@preconcurrency import AVFoundation
import CoreAudio
import OatsCore
import OatsObjC
import os

/// The Mic track: an AVAudioEngine input tap on one device. Used on the LiveCapture queue only.
final class MicCapture: @unchecked Sendable {
    /// What a tap was made for: the input unit's device and the hardware format.
    struct Binding: Equatable {
        var device: AudioDeviceID
        var rate: Double
        var channels: AVAudioChannelCount
    }

    private let queue: DispatchQueue
    private var engine: AVAudioEngine?
    private var bound: Binding?
    /// AVAudioEngine teardown races AVAudioIOUnit callbacks during route changes (AirPods); keep recently
    /// stopped engines alive so AVFAudio's internal queues can drain.
    private var retired: [AVAudioEngine] = []
    private var observer: NSObjectProtocol?
    private(set) var device = AudioDeviceID(kAudioObjectUnknown)
    /// The running engine records through Apple's voice processing, as the call app does.
    private(set) var processed = false
    /// Where voice processing wouldn't start or gave nothing, and when: recorded plainly there.
    private var failedCallMode: (device: AudioDeviceID, at: TimeInterval)?
    /// The mic is too quiet for a plain tap now; read on the audio thread.
    private let tooQuiet = OSAllocatedUnfairLock(initialState: false)
    let activity = Activity()

    init(queue: DispatchQueue) { self.queue = queue }

    /// True when the input unit moved to another device, or the hardware has a usable format other than the tap's. An
    /// unknown device or unusable format (mid switch) is left to the restart and the watchdog.
    static func rebound(_ tap: Binding, now: Binding) -> Bool {
        (now.device != kAudioObjectUnknown && now.device != tap.device)
            || (now.rate > 0 && now.channels > 0 && (now.rate != tap.rate || now.channels != tap.channels))
    }

    /// Whether the running engine is no longer bound the way its tap was made. Cheap; reads the unit and node.
    var isRebound: Bool {
        guard let engine, let bound, let unit = engine.inputNode.audioUnit else { return false }
        let hardware = try? Self.guarded { engine.inputNode.inputFormat(forBus: 0) }
        let now = Binding(device: Self.device(of: unit) ?? AudioDeviceID(kAudioObjectUnknown),
                          rate: hardware?.sampleRate ?? 0, channels: hardware?.channelCount ?? 0)
        return Self.rebound(bound, now: now)
    }

    /// A call app started processing the mic after the tap was made, so it now hears next to nothing.
    var missesVoiceProcessing: Bool { engine != nil && !processed && wantsVoiceProcessing(device) }

    /// Only when a call app already does it: turning it on alone would make the mic quiet for a browser call. It
    /// records from the default input, so only when that is the device asked for; one answer for building and for
    /// checking, or a virtual default mic would have the mic rebuilt without end.
    private func wantsVoiceProcessing(_ device: AudioDeviceID) -> Bool {
        Self.wantsVoiceProcessing(isDefault: device == AudioDevices.defaultInput, callProcesses: AudioDevices.callProcessesMic(device),
                                  failed: failedCallMode?.device == device)
    }

    static func wantsVoiceProcessing(isDefault: Bool, callProcesses: Bool, failed: Bool) -> Bool {
        isDefault && callProcesses && !failed
    }

    /// The running engine records through voice processing but gives nothing: the next one is plain.
    func giveUpVoiceProcessing() {
        if processed { failedCallMode = (device, ProcessInfo.processInfo.systemUptime) }
    }

    /// Other devices, another chance; not at once, as a failed start can itself look like a device change.
    func devicesChanged() {
        if let failed = failedCallMode, ProcessInfo.processInfo.systemUptime - failed.at > 30 { failedCallMode = nil }
    }

    /// Lifts a plain recording for as long as a call app keeps the mic quiet.
    func updateGain() {
        let quiet = engine != nil && !processed && AudioDevices.callProcessesMic(device)
        tooQuiet.withLock { $0 = quiet }
    }

    private static func device(of unit: AudioUnit) -> AudioDeviceID? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    /// Builds a fresh engine on `device`, replacing any running one: through voice processing if the call app uses it,
    /// and plainly if that can't start (mic and speaker on different devices). On failure the engine is retired again.
    func start(device: AudioDeviceID, _ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        stop()
        self.device = device
        activity.touch(delivered: false)
        if wantsVoiceProcessing(device) {
            do { return try run(deliver) { try buildProcessed($0, device: device, $1) } } catch {
                failedCallMode = (device, ProcessInfo.processInfo.systemUptime)
            }
        }
        try run(deliver) { try build($0, device: device, $1) }
    }

    private func run(_ deliver: @escaping @Sendable (CapturedAudio) -> Void,
                     _ build: (AVAudioEngine, @escaping @Sendable (CapturedAudio) -> Void) throws -> Void) throws {
        let engine = AVAudioEngine()
        self.engine = engine
        do { try build(engine, deliver) } catch {
            stop()
            throw error
        }
        updateGain()
    }

    private func build(_ engine: AVAudioEngine, device: AudioDeviceID, _ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        let input = engine.inputNode
        // Order matters: prepare, set the device, then read the format.
        try Self.guarded { engine.prepare() }
        guard let unit = input.audioUnit else { throw CaptureError.micFailed("no input unit") }
        var id = device
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                             UInt32(MemoryLayout<AudioDeviceID>.size))
        // The tap must run at the engine's input hardware rate, or AVFAudio raises. The node's output format can lag a
        // device switch (#70: USB mic at 48 kHz, node at 44.1 kHz), and the device's nominal rate can disagree with the
        // hardware mid Bluetooth A2DP ↔ HFP switch, so both are only fallbacks. The Resampler takes any rate.
        let hardware = input.inputFormat(forBus: 0), output = input.outputFormat(forBus: 0)
        let usable = hardware.sampleRate > 0 && hardware.channelCount > 0
        let rate = usable ? hardware.sampleRate
            : AudioDevices.nominalSampleRate(device).flatMap { $0 > 0 ? $0 : nil } ?? output.sampleRate
        let channels = usable ? hardware.channelCount : output.channelCount
        guard rate > 0, channels > 0, let tapFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)
        else { throw CaptureError.micFailed("no usable input format") }
        // Read back, so a fresh engine is never rebound by construction.
        bound = Binding(device: Self.device(of: unit) ?? device, rate: rate, channels: channels)
        try tap(input, format: tapFormat, deliver)
        observe(engine)
        try Self.guarded { try engine.start() }
    }

    /// Records as the call app does. The formats are only known once the engine runs, and the device can't be chosen.
    private func buildProcessed(_ engine: AVAudioEngine, device: AudioDeviceID, _ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        let input = engine.inputNode
        try Self.guarded { try input.setVoiceProcessingEnabled(true) }
        processed = true
        // Leave the call's own sound as loud as it was.
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        try tap(input, format: nil, deliver)
        observe(engine)
        try Self.guarded {
            engine.prepare()
            try engine.start()
        }
        let hardware = input.inputFormat(forBus: 0)
        let unit = input.audioUnit.flatMap(Self.device(of:))
        bound = Binding(device: unit ?? device, rate: hardware.sampleRate, channels: hardware.channelCount)
    }

    private func tap(_ input: AVAudioInputNode, format: AVAudioFormat?, _ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        let resampler = Resampler(.mic, tooQuiet: { [tooQuiet] in tooQuiet.withLock { $0 } }, deliver)
        let activity = activity
        let processed = processed
        try Self.guarded {
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                activity.touch()
                let heard = processed ? Self.firstChannel(of: buffer) : buffer
                resampler.convert(heard, hostTime: when.isHostTimeValid ? when.hostTime : 0)
            }
        }
    }

    private func observe(_ engine: AVAudioEngine) {
        // The engine stops silently when another app grabs the mic or the graph renegotiates; restart it. If that
        // fails, or it runs but stays silent, the mic stops delivering and the LiveCapture watchdog rebuilds it.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let engine = self?.engine, !engine.isRunning else { return }
                try? Self.guarded { try engine.start() }
            }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        bound = nil
        guard let engine else { return }
        _ = OatsCatchException { engine.inputNode.removeTap(onBus: 0) }
        _ = OatsCatchException { engine.stop() }
        // Retired engines stay alive; one still processing would hold the mic that way for every other app.
        if processed { _ = OatsCatchException { try? engine.inputNode.setVoiceProcessingEnabled(false) } }
        processed = false
        _ = OatsCatchException { engine.reset() }
        retired.append(engine)
        if retired.count > 8 { retired.removeFirst() }
        self.engine = nil
    }

    /// Voice processing hands out several channels; the processed voice is the first.
    private static func firstChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard buffer.format.channelCount > 1, let data = buffer.floatChannelData,
              let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength) else { return buffer }
        mono.frameLength = buffer.frameLength
        mono.floatChannelData![0].update(from: data[0], count: Int(buffer.frameLength))
        return mono
    }

    /// Runs an AVFAudio call, turning a thrown error or a raised NSException (which Swift can't catch) into `micFailed`.
    static func guarded<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, any Error>?
        if let exception = OatsCatchException({ result = Result(catching: body) }) {
            throw CaptureError.micFailed(exception.localizedDescription)
        }
        guard let result else { throw CaptureError.micFailed("no result") }
        do { return try result.get() } catch { throw CaptureError.micFailed(error.localizedDescription) }
    }
}

enum CaptureError: LocalizedError {
    case noInputDevice, noOutputDevice
    case micFailed(String)
    case tapCreationFailed(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case tapFormatUnavailable(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case startFailed(OSStatus)

    /// Core Audio races that a fresh tap usually gets past.
    var isTransient: Bool {
        switch self {
        case .tapFormatUnavailable(kAudioHardwareBadObjectError), .ioProcCreationFailed(kAudioHardwareBadObjectError),
             .startFailed(kAudioHardwareBadObjectError), .tapCreationFailed(kAudioHardwareBadObjectError): true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .noInputDevice: "No microphone is available."
        case .noOutputDevice: "No audio output device is currently available."
        case let .micFailed(reason): "The microphone could not start: \(reason)."
        case let .tapCreationFailed(s):
            "System audio capture could not start. Enable System Audio Recording for OpenOats in System Settings > Privacy & Security (OSStatus \(s))."
        case let .aggregateDeviceCreationFailed(s): "Unable to create the Core Audio aggregate device (OSStatus \(s))."
        case let .tapFormatUnavailable(s): "Unable to inspect the system audio tap format (OSStatus \(s))."
        case let .ioProcCreationFailed(s): "Unable to create the system audio IO callback (OSStatus \(s))."
        case let .startFailed(s): "Unable to start system audio capture (OSStatus \(s))."
        }
    }
}
