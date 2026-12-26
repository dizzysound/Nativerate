//
//  MenuBarDisplay.swift
//  Nativerate
//
//  What the menu bar item shows, and the short rate text for the "Rate" option.
//

import AppKit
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

    static let updateDotSize: CGFloat = 6

    /// One template image: the speaker with the status mark beside it, then a dot at the top right
    /// while an update is available. `filled` nil leaves the speaker out (the rate options).
    /// A MenuBarExtra label keeps only one Image from a stack, so the two symbols are drawn into one image.
    static func iconImage(filled: Bool?, mark: String?, updateDot: Bool = false) -> NSImage {
        let icon = filled.flatMap {
            NSImage(systemSymbolName: $0 ? "hifispeaker.fill" : "hifispeaker", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        }
        let markImage = mark.flatMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        }
        let gap: CGFloat = icon == nil || markImage == nil ? 0 : 2
        let iconSize = icon?.size ?? .zero
        let markSize = markImage?.size ?? .zero
        let symbolsWidth = iconSize.width + gap + markSize.width
        let dotSpace = updateDot ? (symbolsWidth > 0 ? 2 : 0) + updateDotSize : 0
        let size = NSSize(width: symbolsWidth + dotSpace, height: max(iconSize.height, markSize.height, updateDot ? 14 : 0))
        let image = NSImage(size: size, flipped: false) { _ in
            icon?.draw(in: NSRect(x: 0, y: (size.height - iconSize.height) / 2, width: iconSize.width, height: iconSize.height))
            markImage?.draw(in: NSRect(x: iconSize.width + gap, y: (size.height - markSize.height) / 2, width: markSize.width, height: markSize.height))
            if updateDot {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width - updateDotSize, y: size.height - updateDotSize, width: updateDotSize, height: updateDotSize)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
