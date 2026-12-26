//
//  Updater.swift
//  Nativerate
//
//  One-click updates with Sparkle. UpdateNotice (UpdateCheck.swift) still finds out that a newer
//  release exists; this installs it. Sparkle downloads the signed zip named in the appcast,
//  checks its EdDSA signature against SUPublicEDKey, replaces the app, and relaunches it.
//  Sparkle's own scheduled checks stay off (SUEnableAutomaticChecks = NO): the user's
//  "Check for updates automatically" setting and UpdateNotice decide when to look. The menu's
//  "Check for updates…" also opens Sparkle's window, which answers either way.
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

    /// Shows Sparkle's update window. Without a public key Sparkle would refuse every
    /// update, so the release page opens in the browser instead (the old behavior).
    func install(fallback releasePage: URL) {
        guard !Self.publicKey.isEmpty else {
            NSWorkspace.shared.open(releasePage)
            return
        }
        showSparkle()
    }

    /// The menu's "Check for updates…": looks now and always answers.
    func checkForUpdates() {
        guard !Self.publicKey.isEmpty else {
            UpdateNotice.shared.checkNow { self.report($0) }
            return
        }
        // Sparkle's window says found, up to date or failed; this refreshes the menu's notice too.
        UpdateNotice.shared.checkNow()
        showSparkle()
    }

    private func showSparkle() {
        if !started {
            controller.startUpdater()
            started = true
        }
        controller.checkForUpdates(nil)
    }

    /// The answer for a build with no signing key, which has no Sparkle window.
    private func report(_ result: UpdateCheckResult) {
        let alert = NSAlert()
        switch result {
        case .available(let release):
            alert.messageText = "Nativerate \(release.version) is available"
            alert.informativeText = "You have version \(currentVersion)."
            alert.addButton(withTitle: "Open release page")
            alert.addButton(withTitle: "Later")
        case .upToDate:
            alert.messageText = "Nativerate is up to date"
            alert.informativeText = "Version \(currentVersion) is the newest release."
        case .failed:
            alert.messageText = "Could not check for updates"
            alert.informativeText = "GitHub could not be reached or sent an unexpected reply. Try again later."
            alert.alertStyle = .warning
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, case .available(let release) = result {
            NSWorkspace.shared.open(release.url)
        }
    }
}
