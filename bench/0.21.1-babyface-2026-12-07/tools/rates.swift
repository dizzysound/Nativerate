// Read-only: lists output devices with current and available nominal rates and the hog owner.
import CoreAudio
import Foundation
func addr(_ s: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: sc, mElement: 0) }
func array<T>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> [T] {
    var a = a; var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(o, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
    var out = [T](repeating: zero, count: Int(n) / MemoryLayout<T>.stride)
    guard AudioObjectGetPropertyData(o, &a, 0, nil, &n, &out) == noErr else { return [] }
    return out
}
for d in array(AudioObjectID(kAudioObjectSystemObject), addr(kAudioHardwarePropertyDevices), AudioObjectID(0)) {
    if array(d, addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), AudioStreamID(0)).isEmpty { continue }
    var name = "?" as CFString; var a = addr(kAudioObjectPropertyName); var n = UInt32(MemoryLayout<CFString>.size)
    _ = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(d, &a, 0, nil, &n, $0) }
    let rate = array(d, addr(kAudioDevicePropertyNominalSampleRate), Float64(0)).first ?? 0
    let ranges = array(d, addr(kAudioDevicePropertyAvailableNominalSampleRates), AudioValueRange())
    let hog = array(d, addr(kAudioDevicePropertyHogMode), pid_t(-1)).first ?? -1
    print("\(name): now \(Int(rate)), hog \(hog), rates \(ranges.map { Int($0.mMaximum) })")
}
