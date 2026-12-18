//
//  Updater.swift
//  Nativerate
//
//  One-click updates with Sparkle. UpdateNotice (UpdateCheck.swift) still finds out that a newer
//  release exists; this installs it. Sparkle downloads the signed zip named in the appcast,
//  checks its EdDSA signature against SUPublicEDKey, replaces the app, and relaunches it.
//  Sparkle's own scheduled checks stay off (SUEnableAutomaticChecks = NO): the user's
//  "Check for updates" setting and UpdateNotice decide when to look.
//

import AppKit
import Sparkle

final class AppUpdater {
    static let shared = AppUpdater()

    private let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    private var started = false

    /// The public key from Info.plist. Empty in a build made without a signing key.
    static var publicKey: String {
        (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// Starts Sparkle and shows its update window. Without a public key Sparkle would refuse every
    /// update, so the release page opens in the browser instead (the old behavior).
    func install(fallback releasePage: URL) {
        guard !Self.publicKey.isEmpty else {
            NSWorkspace.shared.open(releasePage)
            return
        }
        if !started {
            controller.startUpdater()
            started = true
        }
        controller.checkForUpdates(nil)
    }
}
