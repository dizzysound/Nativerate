import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

let good = SetupInputs(driver: .installed, microphone: .granted, musicRunning: true, automation: .granted, lossless: true, soundCheck: false, volume: 100)
let goodRows = SetupRows.rows(good)
check(goodRows.count == 6, "six rows")
check(SetupRows.allOK(goodRows), "all ok when everything is set")
check(goodRows.allSatisfy { $0.action == nil }, "no buttons when ok")

func row(_ i: SetupInputs, _ id: String) -> SetupRow { SetupRows.rows(i).first { $0.id == id }! }
var i = good

i.driver = .notInstalled
check(row(i, "driver").status == .todo && row(i, "driver").action == .installDriver, "missing driver offers install")
i.driver = .outdated
check(row(i, "driver").action == .installDriver && row(i, "driver").actionTitle == "Update…", "old driver offers update")
i = good

i.microphone = .notDetermined
check(row(i, "microphone").action == .requestMicrophone, "undetermined microphone asks")
i.microphone = .denied
check(row(i, "microphone").action == .openMicrophoneSettings && row(i, "microphone").status == .todo, "denied microphone opens settings")
i.microphone = .unknown
check(row(i, "microphone").status == .unknown, "unreadable microphone is unknown")
i = good

i.automation = .denied
check(row(i, "automation").action == .openAutomationSettings, "denied automation opens settings")
i.automation = .notDetermined
check(row(i, "automation").action == .requestAutomation, "undetermined automation asks")
i.automation = .unknown; i.musicRunning = false
check(row(i, "automation").status == .unknown && row(i, "automation").detail.contains("isn't running"), "automation unknown while Music is closed")
i = good

i.lossless = false
check(row(i, "lossless").status == .todo && row(i, "lossless").action == nil, "lossless off is an instruction")
i.lossless = nil
check(row(i, "lossless").status == .unknown, "lossless absent is unknown")
i = good

i.soundCheck = true
check(row(i, "soundCheck").status == .todo, "sound check on is a todo")
i.soundCheck = nil
check(row(i, "soundCheck").status == .ok, "sound check absent counts as off")
i = good

i.volume = 80
check(row(i, "volume").action == .setVolume100 && row(i, "volume").detail.contains("80"), "low volume offers set to 100")
i.volume = nil
check(row(i, "volume").status == .unknown, "unread volume is unknown")

let all = SetupRows.rows(good).map { $0.title + $0.detail }.joined() + SetupRows.latencyNote
check(!all.lowercased().contains("sounds better") && !all.lowercased().contains("better sound"), "no sound-quality claims in copy")
check(SetupRows.latencyNote.contains("0.35-0.75 s"), "latency note states the range")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("setup_rows: ok")
