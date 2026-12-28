import AudioToolbox
import CoreAudio
import Foundation
import IronPetCore

/// Reads the output volume and the mute state of the default output device with CoreAudio, so the helper reports the real level after a
/// volume key. No subprocess and no Automation prompt. A device with no volume (many HDMI and some USB outputs) gives nil.
package final class LiveOutputVolume: DesktopVolumeReader {
    package static let shared = LiveOutputVolume()

    package func outputVolume() -> DesktopOutputVolume? {
        guard let device = Self.defaultOutputDevice(), let level = Self.level(of: device) else { return nil }
        return DesktopOutputVolume(level: min(max(level, 0), 1), muted: Self.muted(device))
    }

    private static func address(_ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }

    private static func float(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement) -> Float32? {
        var address = address(selector, element: element)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    /// The device's virtual main volume, else the mean of its volume scalar on channels 1 and 2.
    private static func level(of device: AudioObjectID) -> Double? {
        if let main = float(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain) { return Double(main) }
        let channels = [AudioObjectPropertyElement(1), 2].compactMap { float(device, kAudioDevicePropertyVolumeScalar, element: $0) }
        guard !channels.isEmpty else { return nil }
        return Double(channels.reduce(0, +)) / Double(channels.count)
    }

    private static func muted(_ device: AudioObjectID) -> Bool {
        for element in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            var address = address(kAudioDevicePropertyMute, element: element)
            guard AudioObjectHasProperty(device, &address) else { continue }
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr { return value != 0 }
        }
        return false
    }
}
