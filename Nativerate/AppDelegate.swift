//
//  AppDelegate.swift
//  Nativerate
//
//  Created by Vincent Neo on 21/4/22.
//

import Cocoa
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    
    // https://stackoverflow.com/a/66160164
    static private(set) var instance: AppDelegate! = nil
    // The menu's instance; a second OutputDevices here ran every detection twice and ignored the selected device.
    var outputDevices: OutputDevices! { MenuBarController.shared.outputDevices }
    private var appNapActivity: NSObjectProtocol?
    
    func checkPermissions(onAuthorized: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Bool, Error>
            do {
                result = .success(try User.current.isAdmin())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                switch result {
                case .success(true):
                    onAuthorized()
                case .success(false):
                    let alert = NSAlert()
                    alert.messageText = "Requires Privileges"
                    alert.informativeText = "Nativerate requires Administrator privileges in order to detect each song's lossless sample rate in the Music app."
                    alert.alertStyle = .critical
                    alert.runModal()
                    NSApp.terminate(self)
                case .failure:
                    let alert = NSAlert()
                    alert.messageText = "Requires Privileges"
                    alert.informativeText = "Nativerate could not check if your account has Administrator privileges. If your account lacks Administrator privileges, sample rate detection will not work."
                    alert.alertStyle = .warning
                    alert.runModal()
                    onAuthorized()
                }
            }
        }
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.instance = self
        // Fresh install: no saved build and no other saved Nativerate setting. Releases before
        // LastRunBuild left other keys, so those users are upgraders and get Setup from the menu only.
        let saved = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        let ownKeys = saved.keys.filter { !$0.hasPrefix("NS") && !$0.hasPrefix("Apple") && $0 != "SetupWindowShown" }
        let freshInstall = UserDefaults.standard.object(forKey: Migrations.kLastRunBuild) == nil && ownKeys.isEmpty
        Migrations.run(currentBuild: currentBuild)
        UpdateNotice.shared.checkIfDue()
        // Opt out of App Nap: this menu-bar app has no main window, so macOS otherwise coalesces
        // audio monitoring, track-switch, and watchdog timers.
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Monitor Apple Music playback and switch audio sample rates without App Nap timer coalescing"
        )
        checkPermissions {
            // The controller acts only once privileges are verified.
            MenuBarController.shared.start()
            SetupChecklist.shared.showOnFirstLaunchIfNeeded(freshInstall: freshInstall)
            OSSelfTestRunner.shared.startIfDue()
        }
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        MenuBarController.shared.stopRenderer(forTermination: true)
        MusicLogObserver.shared.stop(forTermination: true)
        OsascriptRunner.terminateAllActive()
        if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
    }
}
