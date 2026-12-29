import AppKit
import CoreAudio
import CoreMediaIO
import Foundation
import IOKit.pwr_mgt
import OatsCore

/// Reports Calls from Core Audio's per-process state: samples the audio clients (and whether a camera is on) every
/// 1 s, and at once when an input device starts. It never sleeps until then: a Call that starts while our own
/// recording holds the mic starts no device, and one missed notification would be a missed Call. Reads only who is using audio and whether a camera runs, never audio or video, so it needs no permission.
public final class CallWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.openoats.calls", qos: .utility)
    private let soundAt: @Sendable () -> Date?
    private let declined: @Sendable () -> Set<CallApp>
    private let onSample: @Sendable ([CallEvent], _ active: Set<CallApp>) -> Void
    private var detector = CallWatcher.quickDetector()
    private var devices: [AudioDeviceID] = []
    /// The loop now running; a wake-up replaces it.
    private var round = 0
    private var running = false
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.wake() }
    private static let interval: TimeInterval = 1

    /// Confirms a Call after 1 s instead of 5, so little of its start is lost.
    private static func quickDetector() -> CallDetector {
        var detector = CallDetector()
        detector.confirmAfter = 1
        return detector
    }

    /// `soundAt`: when the running recording last heard the Mac play something, nil when nothing records.
    /// `declined`: the Calls whose recording the user stopped.
    /// `onSample` gets every sample's events, also when there are none, and the Call apps using audio right now.
    public init(soundAt: @escaping @Sendable () -> Date? = { nil }, declined: @escaping @Sendable () -> Set<CallApp> = { [] },
                onSample: @escaping @Sendable ([CallEvent], _ active: Set<CallApp>) -> Void) {
        self.soundAt = soundAt
        self.declined = declined
        self.onSample = onSample
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            var address = Self.address(kAudioHardwarePropertyDevices)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            wake()
        }
    }

    /// Calls in progress are dropped without an `ended` event.
    public func stop() {
        queue.sync {
            guard running else { return }
            running = false
            var address = Self.address(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            watch([])
            detector = Self.quickDetector()
        }
    }

    /// A device appeared or started/stopped somewhere: follow the device list, and sample now.
    private func wake() {
        guard running else { return }
        watch(AudioDevices.inputDevices())
        round += 1
        sample(round)
    }

    private func watch(_ now: [AudioDeviceID]) {
        var address = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        for id in devices where !now.contains(id) { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
        for id in now where !devices.contains(id) { AudioObjectAddPropertyListenerBlock(id, &address, queue, listener) }
        devices = now
    }

    private func sample(_ current: Int) {
        guard running, current == round else { return }
        let clients = Self.audioClients()
        let cameraOn = clients.contains(where: \.input) && Self.cameraOn() // only ever backs up an app on the mic
        let events = detector.update(clients, cameraOn: cameraOn, soundAt: soundAt(), declined: declined(),
                                     connected: Self.connectedApps(), at: Date())
        onSample(events, detector.active)
        queue.asyncAfter(deadline: .now() + Self.interval) { [weak self] in self?.sample(current) }
    }

    /// Every other process with a running input or output stream (macOS 14 process objects).
    public static func audioClients() -> [AudioClient] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        let me = getpid()
        return objects.compactMap { object in
            let input = (AudioDevices.value(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0
            let output = (AudioDevices.value(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0
            guard input || output, AudioDevices.value(object, kAudioProcessPropertyPID, pid_t(0)) != me else { return nil }
            let bundleID = AudioDevices.value(object, kAudioProcessPropertyBundleID, Unmanaged<CFString>?.none)??
                .takeRetainedValue() as String?
            return AudioClient(bundleID: bundleID ?? "", input: input, output: output)
        }
    }

    /// The Call apps whose browser keeps the Mac awake for a live WebRTC connection ("WebRTC has active
    /// PeerConnections", as `pmset -g assertions` lists it). nil when macOS doesn't answer.
    public static func connectedApps() -> Set<CallApp>? {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let byProcess = unmanaged?.takeRetainedValue() as NSDictionary? as? [NSNumber: [[String: Any]]]
        else { return nil }
        return Set(byProcess.compactMap { pid, assertions in
            guard assertions.contains(where: { ($0["AssertName"] as? String)?.contains("WebRTC") == true }),
                  let id = NSRunningApplication(processIdentifier: pid.int32Value)?.bundleIdentifier
            else { return nil }
            return CallApp.of(id)
        })
    }

    /// Whether any camera is in use by any process (CoreMediaIO; which process isn't exposed).
    public static func cameraOn() -> Bool {
        func address(_ selector: Int) -> CMIOObjectPropertyAddress {
            CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        }
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var devices = address(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(system, &devices, 0, nil, size, &used, &ids) == noErr else { return false }
        return ids.contains { id in
            var running = address(kCMIODevicePropertyDeviceIsRunningSomewhere)
            var value: UInt32 = 0
            return CMIOObjectGetPropertyData(id, &running, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == noErr
                && value != 0
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}
