//
//  FormatGuardWatcher.swift
//  Nativerate
//
//  Exclusive Mode: while the engine holds the DAC, polls its nominal rate and hog owner once a second.
//  When another app changes either, shows one notification with a Restore button. It never restores
//  by itself and never repeats a notice for the same change (see FormatGuard).
//

import CoreAudio
import Foundation
import UserNotifications

final class FormatGuardWatcher: NSObject, UNUserNotificationCenterDelegate {
    static let shared = FormatGuardWatcher()
    private static let category = "format-guard"
    private static let restoreAction = "format-guard-restore"

    private var guardState = FormatGuard(ownPid: getpid())
    private var dac = AudioObjectID(0)
    private var dacName = ""
    private var timer: Timer?

    /// Any thread: the engine holds `dac` (hogged or not) at `rate`.
    func begin(dac: AudioObjectID, name: String, rate: Double) {
        DispatchQueue.main.async {
            self.dac = dac; self.dacName = name
            self.guardState.expect(DACState(rate: rate, hogOwner: CA.hogOwner(dac) == getpid() ? getpid() : -1))
            guard self.timer == nil else { return }
            self.installCategory()
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    /// Any thread: the engine itself switched the DAC to `rate`. Not a change by another app.
    func expect(rate: Double) {
        DispatchQueue.main.async {
            guard self.dac != 0 else { return }
            self.guardState.expect(DACState(rate: rate, hogOwner: self.guardState.expected?.hogOwner ?? -1))
        }
    }

    /// Any thread: the engine lets go of the DAC.
    func end() {
        DispatchQueue.main.async {
            self.timer?.invalidate(); self.timer = nil
            self.guardState.reset(); self.dac = 0
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.category])
        }
    }

    private func poll() {
        guard dac != 0 else { return }
        let state = CA.nominalSampleRate(dac).map { DACState(rate: $0, hogOwner: CA.hogOwner(dac)) }
        guard let notice = guardState.observe(state) else { return }
        post(FormatGuard.text(notice, dacName: dacName))
    }

    private func installCategory() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let restore = UNNotificationAction(identifier: Self.restoreAction, title: "Restore", options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [restore], intentIdentifiers: [])])
    }

    private func post(_ text: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = "Nativerate: DAC changed"
            c.body = text
            c.categoryIdentifier = Self.category
            center.add(UNNotificationRequest(identifier: Self.category, content: c, trigger: nil))
        }
    }

    /// The user pressed Restore: set the rate back and take the hog again if it is free.
    private func restore() {
        guard dac != 0, let exp = guardState.expected else { return }
        var log = "format guard: restore to \(Int(exp.rate)) Hz"
        if abs(CA.nominal(dac) - exp.rate) > FormatGuard.rateTolerance {
            log += ", rate \(CA.setNominal(dac, exp.rate))"
        }
        if guardState.expectsHog, CA.hogOwner(dac) == -1 {
            var me = getpid()
            var a = CA.addr(kAudioDevicePropertyHogMode)
            log += ", hog \(AudioObjectSetPropertyData(dac, &a, 0, nil, 4, &me))"
        }
        NSLog("%@", log)
        guardState.expect(exp) // a failed restore reports again only when the state changes
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == Self.restoreAction { DispatchQueue.main.async { self.restore() } }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}
