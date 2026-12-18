import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

check(MenuBarDisplay.shortRate(kHz: 96.0) == "96k", "96 kHz")
check(MenuBarDisplay.shortRate(kHz: 44.1) == "44.1k", "44.1 kHz")
check(MenuBarDisplay.shortRate(kHz: 48.0) == "48k", "48 kHz")
check(MenuBarDisplay.shortRate(kHz: 88.2) == "88.2k", "88.2 kHz")
check(MenuBarDisplay.shortRate(kHz: 176.4) == "176.4k", "176.4 kHz")
check(MenuBarDisplay.shortRate(kHz: 192.0) == "192k", "192 kHz")
check(MenuBarDisplay.shortRate(kHz: 44.1000001) == "44.1k", "float noise")

check(MenuBarDisplay.migrated(legacyIcon: true) == .iconAndMark, "old true -> icon and mark")
check(MenuBarDisplay.migrated(legacyIcon: false) == .rateAndDepth, "old false -> rate and depth")
check(MenuBarDisplay.migrated(legacyIcon: nil) == .rateAndDepth, "old absent -> rate and depth")

let suite = "menu-bar-display-test"
let d = UserDefaults(suiteName: suite)!
d.removePersistentDomain(forName: suite)
check(MenuBarDisplay.load(from: d) == .rateAndDepth, "empty defaults -> rate and depth")
d.set(true, forKey: MenuBarDisplay.legacyIconKey)
check(MenuBarDisplay.load(from: d) == .iconAndMark, "legacy true loads icon and mark")
d.set(false, forKey: MenuBarDisplay.legacyIconKey)
check(MenuBarDisplay.load(from: d) == .rateAndDepth, "legacy false loads rate and depth")
for o in MenuBarDisplay.allCases {
    d.set(o.rawValue, forKey: MenuBarDisplay.key)
    check(MenuBarDisplay.load(from: d) == o, "new key wins: \(o)")
}
d.set("garbage", forKey: MenuBarDisplay.key)
check(MenuBarDisplay.load(from: d) == .rateAndDepth, "bad saved value falls back to migration")
d.removePersistentDomain(forName: suite)

check(MenuBarDisplay.iconOnly.showsIcon && !MenuBarDisplay.iconOnly.showsMark, "icon only: no mark")
check(MenuBarDisplay.iconAndMark.showsIcon && MenuBarDisplay.iconAndMark.showsMark, "icon+mark")
check(!MenuBarDisplay.rate.showsIcon && MenuBarDisplay.rate.showsMark, "rate: mark, no icon")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("menu_bar_display: ok")
