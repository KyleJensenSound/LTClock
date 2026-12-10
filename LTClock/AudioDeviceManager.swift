import Foundation
import CoreAudio
import AVFoundation

struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let outputChannelCount: Int
}

enum AudioDeviceManager {

    /// Lists all devices on the system that have at least one output channel.
    static func listOutputDevices() -> [AudioOutputDevice] {
        var devices: [AudioOutputDevice] = []

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else {
            return devices
        }
        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return devices
        }

        for deviceID in deviceIDs {
            let channels = outputChannelCount(for: deviceID)
            guard channels > 0 else { continue }
            let name = deviceName(for: deviceID)
            devices.append(AudioOutputDevice(id: deviceID, name: name, outputChannelCount: channels))
        }

        return devices
    }

    static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return 0
        }

        let bufferListPointer = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        defer { bufferListPointer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferListPointer) == noErr else {
            return 0
        }

        let bufferList = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        var total = 0
        for buffer in bufferList {
            total += Int(buffer.mNumberChannels)
        }
        return total
    }

    /// Reads the device's actual hardware nominal sample rate (e.g. 44100, 48000, 96000).
    /// LTC bit timing and the output format MUST be built from this, not an assumed constant --
    /// otherwise the AUHAL ends up clocked differently than the bitstream math assumes, and
    /// every bit cell plays back stretched/compressed, which a receiver reports as "wrong fps."
    static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return (status == noErr && rate > 0) ? rate : 48000.0
    }

    /// Safely reads a device's display name without forming a raw pointer directly to a CFString.
    static func deviceName(for deviceID: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceName: CFString = "" as CFString
        var dataSize = UInt32(MemoryLayout<CFString>.size)

        let status: OSStatus = withUnsafeMutablePointer(to: &deviceName) { cfStringPointer -> OSStatus in
            cfStringPointer.withMemoryRebound(to: UInt8.self, capacity: Int(dataSize)) { rawPointer in
                AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPointer)
            }
        }

        guard status == noErr else {
            return "Unknown Device"
        }
        return deviceName as String
    }
}
