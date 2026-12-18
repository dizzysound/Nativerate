//
//  MenuBarDisplay.swift
//  Nativerate
//
//  What the menu bar item shows, and the short rate text for the "Rate" option.
//

import Foundation

enum MenuBarDisplay: String, CaseIterable, Identifiable {
    case iconOnly, iconAndMark, rate, rateAndDepth

    var id: String { rawValue }

    static let key = "com.dizzysound.Nativerate-Key-MenuBarDisplay"
    /// The old on/off setting. Stays readable; no longer written.
    static let legacyIconKey = "com.dizzysound.Nativerate-Key-UserPreferIconStatusBarItem"

    var title: String {
        switch self {
        case .iconOnly: return "Icon only"
        case .iconAndMark: return "Icon and status mark"
        case .rate: return "Rate"
        case .rateAndDepth: return "Rate and depth"
        }
    }

    var showsIcon: Bool { self == .iconOnly || self == .iconAndMark }
    var showsMark: Bool { self != .iconOnly }

    /// Saved choice, or a migration from the old bool (true -> icon and mark; false -> rate and depth).
    /// The app registers the old key with default true, so an untouched old toggle (absent) also
    /// loads icon and mark, which is what that user saw before. Only an unregistered store maps absent -> rate and depth.
    static func load(from defaults: UserDefaults) -> MenuBarDisplay {
        if let raw = defaults.string(forKey: key), let saved = MenuBarDisplay(rawValue: raw) { return saved }
        return migrated(legacyIcon: defaults.object(forKey: legacyIconKey) as? Bool)
    }

    static func migrated(legacyIcon: Bool?) -> MenuBarDisplay {
        legacyIcon == true ? .iconAndMark : .rateAndDepth
    }

    /// "96k", "44.1k", "176.4k". `kHz` is the rate in kHz.
    static func shortRate(kHz: Double) -> String {
        let rounded = (kHz * 10).rounded() / 10
        if rounded == rounded.rounded() { return String(format: "%.0fk", rounded) }
        return String(format: "%.1fk", rounded)
    }
}
