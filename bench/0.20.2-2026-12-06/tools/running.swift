import CoreAudio
import Foundation
func prop<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ v: inout T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> OSStatus {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var sz = UInt32(MemoryLayout<T>.size); return AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v)
}
var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var sz: UInt32 = 0; AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz)
var ids = [AudioObjectID](repeating: 0, count: Int(sz) / 4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &ids)
let n = Int(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "1") ?? 1
for i in 0..<n {
    var line = "\(Date()) "
    for d in ids {
        var name: CFString = "" as CFString; _ = prop(d, kAudioObjectPropertyName, &name)
        var some: UInt32 = 0, me: UInt32 = 0, hog: pid_t = 0
        _ = prop(d, kAudioDevicePropertyDeviceIsRunningSomewhere, &some); _ = prop(d, kAudioDevicePropertyDeviceIsRunning, &me); _ = prop(d, kAudioDevicePropertyHogMode, &hog)
        line += "[\(name): somewhere \(some) hog \(hog)] "
    }
    print(line); if i < n - 1 { Thread.sleep(forTimeInterval: 1) }
}
