import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

let alac = "2026-12-18 10:00:00.000 Df Music[1:2] [com.apple.coreaudio:] ACAppleLosslessDecoder.cpp:255 Input format: 2 ch, 96000 Hz, 'alac' (0x00000001) from 24-bit source, 4096 frames/packet"
let aac = "2026-12-18 10:00:00.000 Df Music[1:2] [com.apple.coreaudio:] AACDecoder.cpp:99 Input format: 2 ch, 44100 Hz, 'aac ' (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet"
let encoder = "ACMP4AACBaseEncoder.cpp:311 Input format: 2 ch, 44100 Hz, Float32, interleaved"
let float = "AudioConverterDecoder.cpp:12 Input format: 2 ch, 44100 Hz, Float32, interleaved"
// a future macOS wording the parser cannot read
let changed = "ACAppleLosslessDecoder.cpp:255 Input format: stereo, rate=96000, alac, 24-bit"

// due check
check(OSSelfTest.isDue(lastChecked: nil, current: "24G84"), "no stored build is due")
check(OSSelfTest.isDue(lastChecked: "24F74", current: "24G84"), "changed build is due")
check(!OSSelfTest.isDue(lastChecked: "24G84", current: "24G84"), "same build is not due")
check(OSSelfTest.currentOSBuild()?.isEmpty == false, "current OS build is readable")

// candidates
check(OSSelfTest.isDecoderCandidate(alac), "alac line is a candidate")
check(OSSelfTest.isDecoderCandidate(aac), "aac line is a candidate")
check(!OSSelfTest.isDecoderCandidate(encoder), "encoder line is not")
check(!OSSelfTest.isDecoderCandidate(float), "float line is not")
check(!OSSelfTest.isDecoderCandidate("Sound Check on, flags 0x0, err 0, scalar 0.434"), "other line is not")

// parsable line passes the log check
var s = OSSelfTestState()
check(s.log == .pending && s.outcome == .waiting, "starts pending")
s.note(lines: [encoder, "noise", alac])
check(s.log == .passed, "alac line passes")
check(s.outcome == .waiting, "log passed but driver unchecked: waiting")
s.noteDriver(installedOnDisk: false, listed: false)
check(s.driver == .notInstalled && s.outcome == .passed, "no driver installed: passes")

// unparsable lines fail after the limit, not before
s = OSSelfTestState()
s.note(lines: [changed, changed])
check(s.log == .pending, "two unparsed lines still pending")
s.note(lines: [changed])
check(s.log == .failed, "three unparsed lines fail")
check(s.outcome == .failed(logFailed: true, driverFailed: false), "failed outcome without waiting for the driver")
s.note(lines: [alac])
check(s.log == .failed, "failure stays after a later parsable line")

// lines that are not candidates never fail the check
s = OSSelfTestState()
s.note(lines: Array(repeating: encoder, count: 10) + Array(repeating: float, count: 10))
check(s.log == .pending, "encoder and float lines never fail")

// driver
s = OSSelfTestState(); s.note(lines: [alac]); s.noteDriver(installedOnDisk: true, listed: true)
check(s.driver == .loaded && s.outcome == .passed, "loaded driver passes")
s = OSSelfTestState(); s.note(lines: [alac]); s.noteDriver(installedOnDisk: true, listed: false)
check(s.outcome == .failed(logFailed: false, driverFailed: true), "installed but not listed fails")
s = OSSelfTestState(); s.noteDriver(installedOnDisk: true, listed: false)
check(s.driverFailed && s.outcome == .waiting, "driver failure alone keeps waiting for the log check")
s.note(lines: [changed, changed, changed])
check(s.outcome == .failed(logFailed: true, driverFailed: true), "log failure after a driver failure still fails")

// warning text
check(OSSelfTestState.warning(logFailed: false, driverFailed: false, osBuild: "x") == nil, "no warning without failure")
let w = OSSelfTestState.warning(logFailed: true, driverFailed: true, osBuild: "24G84")
check(w?.text.contains("24G84") == true && w?.text.contains("stopped switching") == true, "warning names the build and the stop")
check(w?.text.contains("Exclusive Mode driver") == true, "warning names the driver")
check(w?.text.lowercased().contains("sound") == false, "warning makes no sound claim")

// gate
check(!SwitchGate.isBlocked, "gate open at start")
SwitchGate.block(reason: "test")
check(SwitchGate.isBlocked && SwitchGate.blockedReason == "test", "gate blocks")
SwitchGate.clear()
check(!SwitchGate.isBlocked, "gate clears")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("os_self_test: all passed")
