// set_device_rate.swift — set an audio device's sample rate from the command line.
//
// In plain terms: macOS audio devices each run at a chosen "sample rate" (e.g.
// 44,100 or 48,000 Hz). mp3rec uses this to force the BlackHole virtual device to
// 44,100 Hz so it matches Spotify's stream exactly. When the rates don't match,
// macOS resamples on the fly and the recording drops little chunks of sound,
// which you hear as crackle. Matching the rate here is what keeps recordings clean.
//
// There's no built-in macOS command to set a device's rate, so this small program
// does it via the CoreAudio API. It finds the first device whose name contains the
// given text and sets its rate.
//
// Usage: swift set_device_rate.swift "BlackHole 2ch" 44100
import CoreAudio
import Foundation

func devices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func name(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceNameCFString,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var cf: CFString? = nil
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cf)
    return (cf as String?) ?? ""
}

func rate(_ id: AudioDeviceID) -> Double {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<Float64>.size)
    var r: Float64 = 0
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &r)
    return r
}

let args = CommandLine.arguments
guard args.count >= 3, let target = Double(args[2]) else {
    FileHandle.standardError.write("usage: set_device_rate.swift <device-name-substring> <rate>\n".data(using: .utf8)!)
    exit(2)
}
let needle = args[1]
for id in devices() where name(id).contains(needle) {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var r = Float64(target)
    let st = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
    let now = rate(id)
    print("\(name(id)): set \(target) -> status \(st), now \(now) Hz")
    exit(st == noErr ? 0 : 1)
}
FileHandle.standardError.write("device matching '\(needle)' not found\n".data(using: .utf8)!)
exit(3)
