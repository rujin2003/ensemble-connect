import CoreAudio
import Foundation

struct AudioError: LocalizedError {
    let message: String
    let status: OSStatus
    init(_ message: String, _ status: OSStatus = 0) { self.message = message; self.status = status }
    var errorDescription: String? { status == 0 ? message : "\(message) (error \(status))" }
}

@inline(__always)
func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw AudioError(what(), status) }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default value: T) -> T {
        var addr = address(selector, scope)
        var out = value
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &out)
        return status == noErr ? out : value
    }

    static func getArray<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buffer) == noErr else { return [] }
        return Array(UnsafeBufferPointer(start: buffer, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func defaultOutputDevice() -> AudioObjectID {
        get(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(kAudioObjectUnknown))
    }

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return status == noErr && obj != kAudioObjectUnknown ? obj : nil
    }
}

struct AudioDevice: Identifiable, Hashable {
    enum Kind { case builtIn, bluetooth, usb, hdmi, airPlay, other }

    let objectID: AudioObjectID
    let uid: String
    let name: String
    let kind: Kind
    let sampleRate: Double
    /// Everything macOS reports between handing audio over and it leaving the device.
    let reportedLatencyMs: Double

    var id: String { uid }

    var symbol: String {
        switch kind {
        case .builtIn: "laptopcomputer"
        case .bluetooth: "hifispeaker.fill"
        case .usb: "cable.connector"
        case .hdmi: "tv"
        case .airPlay: "airplayaudio"
        case .other: "speaker.wave.2"
        }
    }

    /// Real output devices people can pick. Aggregate and multi-output devices are left
    /// out: Ensemble replaces them.
    static func outputs() -> [AudioDevice] {
        HAL.getArray(HAL.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self).compactMap(make)
    }

    static func make(_ id: AudioObjectID) -> AudioDevice? {
        let out = kAudioObjectPropertyScopeOutput
        let streams = HAL.getArray(id, kAudioDevicePropertyStreams, out, of: AudioStreamID.self)
        guard let firstStream = streams.first else { return nil }

        let transport: UInt32 = HAL.get(id, kAudioDevicePropertyTransportType, default: 0)
        let kind: Kind
        switch transport {
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeUnknown:
            return nil
        case kAudioDeviceTransportTypeBuiltIn: kind = .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = .bluetooth
        case kAudioDeviceTransportTypeUSB: kind = .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: kind = .hdmi
        case kAudioDeviceTransportTypeAirPlay: kind = .airPlay
        default: kind = .other
        }

        guard let uid = HAL.string(id, kAudioDevicePropertyDeviceUID),
              let name = HAL.string(id, kAudioObjectPropertyName) else { return nil }

        let rate: Double = HAL.get(id, kAudioDevicePropertyNominalSampleRate, out, default: 48_000)
        let latency: UInt32 = HAL.get(id, kAudioDevicePropertyLatency, out, default: 0)
        let safety: UInt32 = HAL.get(id, kAudioDevicePropertySafetyOffset, out, default: 0)
        let buffer: UInt32 = HAL.get(id, kAudioDevicePropertyBufferFrameSize, out, default: 512)
        let streamLatency: UInt32 = HAL.get(firstStream, kAudioStreamPropertyLatency, default: 0)
        let frames = Double(latency + safety + buffer + streamLatency)

        return AudioDevice(objectID: id, uid: uid, name: name, kind: kind, sampleRate: rate,
                           reportedLatencyMs: frames / max(rate, 1) * 1000)
    }
}

/// Calls back on the main queue whenever devices are added or removed.
final class DeviceListWatcher {
    private var addr = HAL.address(kAudioHardwarePropertyDevices)
    private let block: AudioObjectPropertyListenerBlock

    init(onChange: @escaping () -> Void) {
        block = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(HAL.system, &addr, .main, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(HAL.system, &addr, .main, block)
    }
}
