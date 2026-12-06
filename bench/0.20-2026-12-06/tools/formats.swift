import CoreAudio
import Foundation
func prop<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ t: T.Type) -> [T] {
  var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
  let n = Int(size) / MemoryLayout<T>.stride
  let p = UnsafeMutablePointer<T>.allocate(capacity: n); defer { p.deallocate() }
  guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, p) == noErr else { return [] }
  return Array(UnsafeBufferPointer(start: p, count: n))
}
let want = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "MT 48"
for d in prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, AudioObjectID.self) {
  var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var name: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
  AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &name)
  guard let n = name?.takeRetainedValue() as String?, n == want else { continue }
  let hog = prop(d, kAudioDevicePropertyHogMode, kAudioObjectPropertyScopeGlobal, pid_t.self)
  print("device \(d) \(n) hog owner \(hog)")
  for s in prop(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, AudioStreamID.self) {
    let cur = prop(s, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, AudioStreamBasicDescription.self).first!
    print(" stream \(s) current: \(cur.mSampleRate) Hz \(cur.mBitsPerChannel)/\(cur.mBytesPerFrame / max(cur.mChannelsPerFrame,1)*8) bit flags \(String(cur.mFormatFlags, radix: 16)) ch \(cur.mChannelsPerFrame)")
    var seen = Set<String>()
    for f in prop(s, kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal, AudioStreamRangedDescription.self) {
      let m = f.mFormat
      let k = "\(m.mBitsPerChannel)-bit in \(m.mBytesPerFrame / max(m.mChannelsPerFrame,1)) bytes, \(m.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? "float" : "int"), \(m.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 ? "non-mixable" : "mixable"), ch \(m.mChannelsPerFrame)"
      if seen.insert(k).inserted { print("  avail: \(k) (e.g. \(m.mSampleRate) Hz)") }
    }
  }
}
