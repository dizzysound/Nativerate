//
//  SetupWindow.swift
//  Nativerate
//
//  The Setup window: "Setup" (one-time: driver, Microphone and Automation permissions, Lossless Audio)
//  and "Bit-perfect now" (live: BitPerfectCheck's readings of Music's volume, Sound Check and so on).
//  Opens once on a fresh install and from the menu. Nothing runs in the background: it reads when it
//  opens and on Refresh.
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
    let bitPerfect: BitPerfectCheck

    init(bitPerfect: BitPerfectCheck = MenuBarController.shared.bitPerfectCheck) {
        self.bitPerfect = bitPerfect
    }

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
            let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView(checklist: self, bitPerfect: bitPerfect)))
            w.title = "Nativerate setup"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            // the driver install finishes later; re-read when its state changes
            driverSink = VirtualOutputPlugin.shared.$state.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh(live: false) }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Re-reads Setup, and the live Bit-perfect section unless `live` is false (the driver callback
    /// must not send Apple events to Music while the window may be closed).
    func refresh(live: Bool = true) {
        if live { bitPerfect.refresh() }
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
        return SetupInputs(driver: driver, microphone: mic, musicRunning: running, automation: automation, lossless: lossless)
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
    @ObservedObject var bitPerfect: BitPerfectCheck


    private var checkingRow: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Checking…")
        }
        .accessibilityElement(children: .combine)
    }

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

    private func symbol(_ ok: Bool?) -> String {
        switch ok {
        case true?: return "checkmark.circle"
        case false?: return "exclamationmark.triangle"
        case nil: return "questionmark.circle"
        }
    }

    private func word(_ ok: Bool?) -> String {
        switch ok {
        case true?: return "OK"
        case false?: return "Warning"
        case nil: return "Check manually"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Setup").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if checklist.checking && checklist.rows.isEmpty {
                checkingRow
            }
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
            Divider()
            Text("Bit-perfect now").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if bitPerfect.checking {
                checkingRow
            } else {
                ForEach(bitPerfect.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(item.ok)).frame(width: 20)
                        Text(item.text).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let action = item.action, let title = item.actionTitle {
                            Button(title) { checklist.perform(action) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(word(item.ok)): \(item.text)")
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
            .disabled(checklist.checking || bitPerfect.checking)
        }
        .padding(16)
        .frame(width: 560, alignment: .leading)
    }
}
