import CoreAudio
import Foundation
import IOKit
import IOKit.ps

func readLidClosed() -> Bool? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, kAppleClamshellStateKey as CFString, nil, 0)?
        .takeRetainedValue() as? Bool
}

final class LidObservation {
    private let port: IONotificationPortRef
    private let changed: @MainActor (Bool) -> Void
    private var notification: io_object_t = IO_OBJECT_NULL

    private init(port: IONotificationPortRef, changed: @escaping @MainActor (Bool) -> Void) {
        self.port = port
        self.changed = changed
    }

    @MainActor
    static func start(_ changed: @escaping @MainActor (Bool) -> Void) throws -> LidObservation {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { throw WiFiError("无法读取 Mac 的盖板状态。") }
        defer { IOObjectRelease(service) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw WiFiError("无法建立盖板事件监听。")
        }
        let observation = LidObservation(port: port, changed: changed)
        let status = IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, message, flags in
            guard message == mywifi_clamshell_message(), let context else { return }
            let closed = UInt(bitPattern: flags) & UInt(kClamshellStateBit) != 0
            // The IOKit port delivers callbacks on the main queue.
            MainActor.assumeIsolated {
                Unmanaged<LidObservation>.fromOpaque(context).takeUnretainedValue().changed(closed)
            }
        }, Unmanaged.passUnretained(observation).toOpaque(), &observation.notification)
        guard status == KERN_SUCCESS else { throw WiFiError("无法监听盖板事件（\(status)）。") }
        IONotificationPortSetDispatchQueue(port, .main)
        return observation
    }

    deinit {
        if notification != IO_OBJECT_NULL { IOObjectRelease(notification) }
        IONotificationPortDestroy(port)
    }
}

/// Returns nil on Macs without an internal battery, where the condition can never apply.
func readOnBattery() -> Bool? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
          sources.contains(where: { source in
              let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
              return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
          }),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
    switch type {
    case kIOPMBatteryPowerKey: return true
    case kIOPMACPowerKey, kIOPMUPSPowerKey: return false
    default: return nil
    }
}

final class PowerObservation {
    private let changed: @MainActor (Bool) -> Void
    private var source: CFRunLoopSource?

    private init(changed: @escaping @MainActor (Bool) -> Void) { self.changed = changed }

    @MainActor
    static func start(_ changed: @escaping @MainActor (Bool) -> Void) throws -> PowerObservation {
        let observation = PowerObservation(changed: changed)
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context, let onBattery = readOnBattery() else { return }
            MainActor.assumeIsolated {
                Unmanaged<PowerObservation>.fromOpaque(context).takeUnretainedValue().changed(onBattery)
            }
        }, Unmanaged.passUnretained(observation).toOpaque())?.takeRetainedValue() else {
            throw WiFiError("无法监听供电变化。")
        }
        observation.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return observation
    }

    deinit { if let source { CFRunLoopSourceInvalidate(source) } }
}

enum BuiltInSpeakerMute {
    static let unavailable = "未找到可独立控制静音的内置扬声器。"
    static let speakerSource: UInt32 = 0x6973706b // 'ispk', the IOKit internal-speaker data source

    private static var muteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        let stride = UInt32(MemoryLayout<UInt32>.stride)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size >= stride, size % stride == 0 else { return [] }
        var values = [UInt32](repeating: 0, count: Int(size / stride))
        let status = values.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(size / stride))) : []
    }

    static func isDedicatedSpeaker(transport: UInt32?, sources: [UInt32], selected: UInt32?, hasJack: Bool) -> Bool {
        transport == kAudioDeviceTransportTypeBuiltIn && !hasJack &&
        sources == [speakerSource] && selected == speakerSource
    }

    static func device() -> AudioDeviceID? {
        let devices = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        let output = kAudioObjectPropertyScopeOutput
        return devices.first { device in
            let transport = property(device, kAudioDevicePropertyTransportType).first
            guard transport == kAudioDeviceTransportTypeBuiltIn else { return false }
            let sources = property(device, kAudioDevicePropertyDataSources, scope: output)
            let selected = property(device, kAudioDevicePropertyDataSource, scope: output).first
            var jack = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyJackIsConnected,
                                                  mScope: output, mElement: kAudioObjectPropertyElementMain)
            guard isDedicatedSpeaker(transport: transport, sources: sources, selected: selected,
                                     hasJack: AudioObjectHasProperty(device, &jack)) else { return false }
            var mute = muteAddress
            var writable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(device, &mute, &writable) == noErr && writable.boolValue
        }
    }

    static func isMuted() -> Bool? {
        guard let device = device(),
              let value = property(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput).first else {
            return nil
        }
        return value != 0
    }

    static func setMuted(_ muted: Bool) throws {
        guard let device = device() else { throw WiFiError(unavailable) }
        var address = muteAddress
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        guard status == noErr else { throw WiFiError("无法切换内置扬声器的静音状态（\(status)）。") }
    }
}

@MainActor
final class AutomaticAudio {
    enum Trigger: CaseIterable {
        case lid, battery

        var preference: String {
            switch self {
            case .lid: "muteOnLidClose"
            case .battery: "muteOnBattery"
            }
        }
    }

    struct Source {
        let read: () -> Bool?
        let observe: @MainActor (@escaping @MainActor (Bool) -> Void) throws -> AnyObject
    }

    // Persisted so a relaunch after a crash or forced quit still restores the speaker.
    private static let appliedKey = "automaticMuteApplied"
    private static let restoreKey = "automaticMuteRestoresMuted"

    private let defaults: UserDefaults
    private let sources: [Trigger: Source]
    private let readMuted: () -> Bool?
    private let writeMuted: (Bool) throws -> Void
    private var observations: [Trigger: AnyObject] = [:]
    private var active: Set<Trigger> = []
    private var listenerIssues: [Trigger: String] = [:]
    private var appliedMute: Bool
    private var restoresMuted: Bool
    private(set) var outputIssue: String?
    var onUpdate: (() -> Void)?

    var isMonitoring: Bool { !observations.isEmpty }

    init(defaults: UserDefaults = .standard, sources: [Trigger: Source] = [
        .lid: Source(read: readLidClosed, observe: { try LidObservation.start($0) }),
        .battery: Source(read: readOnBattery, observe: { try PowerObservation.start($0) }),
    ], readMuted: @escaping () -> Bool? = BuiltInSpeakerMute.isMuted,
         writeMuted: @escaping (Bool) throws -> Void = BuiltInSpeakerMute.setMuted) {
        self.defaults = defaults
        self.sources = sources
        self.readMuted = readMuted
        self.writeMuted = writeMuted
        appliedMute = defaults.bool(forKey: Self.appliedKey)
        restoresMuted = defaults.bool(forKey: Self.restoreKey)
        for trigger in Trigger.allCases where defaults.bool(forKey: trigger.preference) {
            startObserving(trigger)
        }
        // One sync after every listener is up, so a restored mute is not briefly released.
        sync()
    }

    func isEnabled(_ trigger: Trigger) -> Bool { observations[trigger] != nil }
    func status(_ trigger: Trigger) -> Bool? { sources[trigger]?.read() }
    func listenerIssue(_ trigger: Trigger) -> String? { listenerIssues[trigger] }

    func setEnabled(_ enabled: Bool, for trigger: Trigger) {
        guard sources[trigger] != nil, enabled != isEnabled(trigger) else { return }
        if enabled {
            guard startObserving(trigger) else {
                onUpdate?()
                return
            }
        } else {
            listenerIssues[trigger] = nil
            observations[trigger] = nil
            active.remove(trigger)
        }
        defaults.set(enabled, forKey: trigger.preference)
        sync()
    }

    @discardableResult
    private func startObserving(_ trigger: Trigger) -> Bool {
        guard let source = sources[trigger] else { return false }
        listenerIssues[trigger] = nil
        do {
            guard source.read() != nil else { throw WiFiError("无法读取系统状态。") }
            observations[trigger] = try source.observe { [weak self] active in
                guard let self, isEnabled(trigger) else { return }
                setActive(active, for: trigger)
                apply()
            }
            return true
        } catch {
            listenerIssues[trigger] = error.localizedDescription
            return false
        }
    }

    func sync() {
        for trigger in observations.keys {
            if let current = status(trigger) { setActive(current, for: trigger) }
        }
        apply()
    }

    /// Stops listening and hands the speaker back in the state it had before automatic mute.
    func stop() {
        observations.removeAll()
        active.removeAll()
        apply()
    }

    private func setActive(_ value: Bool, for trigger: Trigger) {
        if value { active.insert(trigger) } else { active.remove(trigger) }
    }

    private func apply() {
        let shouldMute = !active.isEmpty
        outputIssue = nil
        if shouldMute != appliedMute {
            do {
                if shouldMute {
                    // Remember a mute the user set themselves, so releasing ours keeps it.
                    let wasMuted = readMuted() == true
                    if !wasMuted { try writeMuted(true) }
                    restoresMuted = wasMuted
                } else if !restoresMuted {
                    try writeMuted(false)
                }
                appliedMute = shouldMute
                defaults.set(appliedMute, forKey: Self.appliedKey)
                defaults.set(restoresMuted, forKey: Self.restoreKey)
            } catch {
                outputIssue = error.localizedDescription
            }
        }
        onUpdate?()
    }
}
