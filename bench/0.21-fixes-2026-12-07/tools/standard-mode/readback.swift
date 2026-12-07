// Set the default output's nominal rate and read it back at once, as OutputDevices.apply does.
import CoreAudio
import Foundation
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
var dev = AudioObjectID(0); var size = UInt32(4); var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev)
func get() -> Double { var r = 0.0; var s = UInt32(8); var a = addr(kAudioDevicePropertyNominalSampleRate); AudioObjectGetPropertyData(dev, &a, 0, nil, &s, &r); return r }
let start = get()
for target in [44100.0, 96000.0, 48000.0, 96000.0, start] where get() != target {
    var r = target; var a = addr(kAudioDevicePropertyNominalSampleRate)
    let t0 = Date(); let st = AudioObjectSetPropertyData(dev, &a, 0, nil, 8, &r)
    let now = get()
    while get() != target, Date().timeIntervalSince(t0) < 5 { usleep(5000) }
    print("set \(Int(target)) status \(st) readback-at-once \(Int(now)) reached after \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
    sleep(2)
}
