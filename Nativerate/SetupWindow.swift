//
//  SetupWindow.swift
//  Nativerate
//
//  The Setup window: one checklist for the driver, the Microphone and Automation permissions and
//  Music's settings. Opens once on a fresh install and from the menu. Nothing runs in the background:
//  it reads when it opens and on Refresh. The readings reuse the same sources as the Bit-perfect check.
//

import AppKit
import AVFoundation
import Combine
import CoreServices
import SwiftUI

final class SetupChecklist: ObservableObject {
    static let shared = SetupChecklist()
    static let kShown = "SetupWindowShown"

    @Published private(set) var rows = [SetupRow]()
    @Published private(set) var checking = false
    private var generation = 0
    private var window: NSWindow?
    private let queue = DispatchQueue(label: "setupChecklistQueue", qos: .userInitiated)
    private var driverSink: AnyCancellable?

    /// Opens the window once, on the first launch of a fresh install.
    func showOnFirstLaunchIfNeeded(freshInstall: Bool) {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.kShown) == nil else { return }
        defaults.set(true, forKey: Self.kShown)
        if freshInstall { showWindow() }
    }

    func showWindow() {
        refresh()
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView(checklist: self)))
            w.title = "Nativerate setup"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            // the driver install finishes later; re-read when its state changes
            driverSink = VirtualOutputPlugin.shared.$state.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refresh() {
        generation += 1
        let thisRun = generation
        checking = true
        let driver: SetupDriver
        switch VirtualOutputPlugin.shared.state {
        case .notInstalled: driver = .notInstalled
        case .installed: driver = .installed
        case .outdated: driver = .outdated
        }
        queue.async { [weak self] in
            let inputs = Self.read(driver: driver)
            let rows = SetupRows.rows(inputs)
            print("[Setup] " + rows.map { "\($0.id)=\($0.status)" }.joined(separator: " "))
            DispatchQueue.main.async {
                guard let self, self.generation == thisRun else { return }
                self.rows = rows
                self.checking = false
            }
        }
    }

    private static func read(driver: SetupDriver) -> SetupInputs {
        let mic: SetupPermission
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = .granted
        case .denied, .restricted: mic = .denied
        case .notDetermined: mic = .notDetermined
        @unknown default: mic = .unknown
        }
        let running = MusicAppleEvents.isMusicRunning
        let automation = running ? automationStatus(ask: false) : .unknown
        let domain = MusicAppleEvents.musicBundleID as CFString
        CFPreferencesAppSynchronize(domain)
        let lossless = (CFPreferencesCopyAppValue("losslessEnabled" as CFString, domain) as? NSNumber).map { $0.intValue != 0 }
        let sc = MusicSoundCheckPref.parse(CFPreferencesCopyAppValue("optimizeSongVolume" as CFString, domain))
        // an absent key means Music's default, which is on (shared parser)
        let soundCheck: Bool? = sc.isEnabled
        // the volume needs an Apple event; only send one when the permission is already granted (no prompt)
        let volume = (running && automation == .granted) ? MusicAppleEvents.soundVolume() : nil
        return SetupInputs(driver: driver, microphone: mic, musicRunning: running, automation: automation,
                           lossless: lossless, soundCheck: soundCheck, volume: volume)
    }

    /// `ask` true shows the macOS prompt when the permission is undetermined (blocks until answered).
    private static func automationStatus(ask: Bool) -> SetupPermission {
        var target = AEAddressDesc()
        let made = MusicAppleEvents.musicBundleID.withCString { AECreateDesc(DescType(typeApplicationBundleID), $0, strlen($0), &target) }
        guard made == noErr else { return .unknown }
        defer { AEDisposeDesc(&target) }
        let status = AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        default: return .unknown
        }
    }

    func perform(_ action: SetupAction) {
        switch action {
        case .installDriver:
            MenuBarController.shared.changeVirtualDevice(install: true)
        case .requestMicrophone:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
        case .openMicrophoneSettings:
            Self.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .requestAutomation:
            queue.async { [weak self] in
                _ = Self.automationStatus(ask: true)
                DispatchQueue.main.async { self?.refresh() }
            }
        case .openAutomationSettings:
            Self.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        case .setVolume100:
            queue.async { [weak self] in
                MusicAppleEvents.setSoundVolume(100)
                DispatchQueue.main.async { self?.refresh() }
            }
        }
    }

    private static func open(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
}

struct SetupView: View {
    @ObservedObject var checklist: SetupChecklist

    private func symbol(_ s: SetupRow.Status) -> String {
        switch s {
        case .ok: return "checkmark.circle"
        case .todo: return "exclamationmark.triangle"
        case .unknown: return "questionmark.circle"
        }
    }

    private func word(_ s: SetupRow.Status) -> String {
        switch s {
        case .ok: return "OK"
        case .todo: return "Needs setup"
        case .unknown: return "Check manually"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if checklist.checking && checklist.rows.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                }
                .accessibilityElement(children: .combine)
            } else {
                ForEach(checklist.rows) { row in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(row.status)).frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.headline)
                            Text(row.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let action = row.action, let title = row.actionTitle {
                            Button(title) { checklist.perform(action) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(word(row.status)): \(row.title). \(row.detail)")
                }
            }
            Divider()
            Text(SetupRows.latencyNote)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                checklist.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(checklist.checking)
        }
        .padding(16)
        .frame(width: 560, alignment: .leading)
    }
}
