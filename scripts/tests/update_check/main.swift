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

// UpdateNotice: when it asks GitHub, and what it answers. The fake replies at once; the result
// arrives on the main queue, so spin the run loop.
var requests = 0
var status = 200
var body = #"{"tag_name":"v0.23","html_url":"https://github.com/dizzysound/Nativerate/releases/tag/v0.23"}"#
var held: (() -> Void)?
var hold = false
let fake: UpdateNotice.Fetch = { request, done in
    requests += 1
    let reply = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
    let data = json(body)
    if hold { held = { done(data, reply, nil) } } else { done(data, reply, nil) }
}
func spin(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
func makeNotice(lastCheckAgo: TimeInterval?, enabled: Bool = true, version: String = "0.22") -> UpdateNotice {
    d.removePersistentDomain(forName: suite)
    if let ago = lastCheckAgo { d.set(Date().addingTimeInterval(-ago), forKey: UpdateCheck.kLastCheck) }
    d.set(enabled, forKey: UpdateCheck.kEnabled)
    requests = 0; status = 200; hold = false
    return UpdateNotice(defaults: d, version: version, fetch: fake)
}
func answer(_ n: UpdateNotice) -> UpdateCheckResult? {
    var result: UpdateCheckResult?
    n.checkNow { result = $0 }
    spin()
    return result
}

var n = makeNotice(lastCheckAgo: 3600)
n.checkIfDue(); spin()
check(requests == 0, "automatic check waits for a day")
check(answer(n) == .available(rel) && requests == 1, "asked check ignores the daily limit")
check(n.available == rel, "asked check shows the release")

n = makeNotice(lastCheckAgo: 3600, version: "0.23")
check(answer(n) == .upToDate && n.available == nil, "asked check: up to date")

n = makeNotice(lastCheckAgo: 3600)
status = 403
check(answer(n) == .failed, "asked check: bad status")
check(abs((d.object(forKey: UpdateCheck.kLastCheck) as! Date).timeIntervalSinceNow + 3600) < 60, "a failed check does not count")
status = 200; body = "not json"
check(answer(n) == .failed, "asked check: bad data")
check(abs((d.object(forKey: UpdateCheck.kLastCheck) as! Date).timeIntervalSinceNow + 3600) < 60, "bad data does not count")
body = #"{"tag_name":"v0.23","html_url":"https://github.com/dizzysound/Nativerate/releases/tag/v0.23"}"#

n = makeNotice(lastCheckAgo: 90000)
UpdateCheck.saveRelease(rel, defaults: d)
body = "<html>sign in to this network</html>"
n.checkIfDue(); spin()
check(UpdateCheck.savedRelease(defaults: d, newerThan: "0.22") == rel, "bad data keeps the saved release")
n.checkIfDue(); spin()
check(requests == 2, "bad data is retried at the next tick")
body = #"{"tag_name":"v0.23","html_url":"https://github.com/dizzysound/Nativerate/releases/tag/v0.23"}"#

n = makeNotice(lastCheckAgo: nil, enabled: false)
n.checkIfDue(); spin()
check(requests == 0, "no automatic check when off")
check(answer(n) == .available(rel) && n.available == rel, "asked check works when off")

n = makeNotice(lastCheckAgo: 3600, enabled: false)
n.enabled = true; spin()
check(requests == 1 && n.available == rel, "turning it on checks at once")
n.enabled = true; spin()
check(requests == 1, "no second check when already on")
n.enabled = false
check(n.available == nil && !d.bool(forKey: UpdateCheck.kEnabled), "turning it off clears the notice")

n = makeNotice(lastCheckAgo: nil)
hold = true
n.checkIfDue()
n.enabled = false
held?(); spin()
check(n.available == nil, "a reply after turning it off is not shown")

n = makeNotice(lastCheckAgo: 3600)
n.start(every: 0.05); spin(0.2)
check(requests == 0, "ticks within the day send nothing")
d.set(Date().addingTimeInterval(-90000), forKey: UpdateCheck.kLastCheck)
spin(0.3)
check(requests == 1 && n.available == rel, "an open app checks again after a day, once")
d.removePersistentDomain(forName: suite)

if failures == 0 { print("update_check: all passed") } else { exit(1) }
