import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

check(UpdateCheck.isNewer("0.23", than: "0.22"), "0.23 > 0.22")
check(UpdateCheck.isNewer("v0.23", than: "0.22"), "v prefix")
check(UpdateCheck.isNewer("0.10", than: "0.9"), "numeric, not text")
check(UpdateCheck.isNewer("0.22.1", than: "0.22"), "extra part")
check(!UpdateCheck.isNewer("0.22.0", than: "0.22"), "missing part is 0")
check(!UpdateCheck.isNewer("0.22", than: "0.22"), "equal")
check(!UpdateCheck.isNewer("0.21", than: "0.22"), "older")
check(!UpdateCheck.isNewer("0.23-beta", than: "0.22"), "non-numeric part")
check(!UpdateCheck.isNewer("", than: "0.22"), "empty")

func json(_ s: String) -> Data { s.data(using: .utf8)! }
let ok = UpdateCheck.parseRelease(json(#"{"tag_name":"v0.23","html_url":"https://github.com/dizzysound/Nativerate/releases/tag/v0.23","draft":false,"prerelease":false}"#))
check(ok?.version == "0.23" && ok?.url.host == "github.com", "parse release")
check(UpdateCheck.parseRelease(json(#"{"tag_name":"v0.23","html_url":"https://github.com/x","draft":true}"#)) == nil, "draft")
check(UpdateCheck.parseRelease(json(#"{"tag_name":"v0.23","html_url":"https://github.com/x","prerelease":true}"#)) == nil, "prerelease")
check(UpdateCheck.parseRelease(json(#"{"tag_name":"v0.23","html_url":"https://evil.example/x"}"#)) == nil, "foreign host")
check(UpdateCheck.parseRelease(json(#"{"tag_name":"v0.23","html_url":"http://github.com/x"}"#)) == nil, "http")
check(UpdateCheck.parseRelease(json("not json")) == nil, "bad data")

let now = Date()
check(UpdateCheck.isDue(now: now, lastCheck: nil), "never checked")
check(!UpdateCheck.isDue(now: now, lastCheck: now.addingTimeInterval(-3600)), "1 h ago")
check(!UpdateCheck.isDue(now: now, lastCheck: now.addingTimeInterval(-86399)), "just under a day")
check(UpdateCheck.isDue(now: now, lastCheck: now.addingTimeInterval(-86400)), "a day ago")
check(UpdateCheck.isDue(now: now, lastCheck: now.addingTimeInterval(3600)), "clock moved back")

let suite = "update_check_test"
let d = UserDefaults(suiteName: suite)!
d.removePersistentDomain(forName: suite)
check(UpdateCheck.savedRelease(defaults: d, newerThan: "0.22") == nil, "nothing saved")
let rel = ReleaseInfo(version: "0.23", url: URL(string: "https://github.com/dizzysound/Nativerate/releases/tag/v0.23")!)
UpdateCheck.saveRelease(rel, defaults: d)
check(UpdateCheck.savedRelease(defaults: d, newerThan: "0.22") == rel, "saved release restored")
check(UpdateCheck.savedRelease(defaults: d, newerThan: "0.23") == nil, "saved release already installed")
d.set(["version": "0.23", "url": "https://evil.example/x"], forKey: UpdateCheck.kLastRelease)
check(UpdateCheck.savedRelease(defaults: d, newerThan: "0.22") == nil, "saved foreign host")
d.removePersistentDomain(forName: suite)

if failures == 0 { print("update_check: all passed") } else { exit(1) }
