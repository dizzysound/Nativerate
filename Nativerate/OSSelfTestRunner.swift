//
//  OSSelfTestRunner.swift
//  Nativerate
//
//  Runs the self-test after a macOS update (see OSSelfTest.swift). Starts at launch, and does
//  nothing when this OS build was already checked and passed.
//

import AppKit
import Foundation

final class OSSelfTestRunner: @unchecked Sendable {
    static let shared = OSSelfTestRunner()

    private let lock = NSLock()
    private var state = OSSelfTestState()
    private var subscription: UUID?
    private var osBuild = ""
    private var finished = true
    private var driverWarned = false
    private var defaults = UserDefaults.standard

    private init() {}

    /// Call once, after the account is known to be an administrator's. `driverWait`: how long the
    /// driver may take to appear after launch (login, coreaudiod restarting).
    func startIfDue(defaults: UserDefaults = .standard, driverWait: TimeInterval = 12) {
        guard let build = OSSelfTest.currentOSBuild() else {
            NSLog("OSSelfTest: OS build unreadable; skipped")
            return
        }
        guard OSSelfTest.isDue(lastChecked: defaults.string(forKey: OSSelfTest.kLastCheckedOSBuild), current: build) else { return }
        lock.lock()
        osBuild = build
        self.defaults = defaults
        state = OSSelfTestState()
        finished = false
        driverWarned = false
        lock.unlock()
        NSLog("OSSelfTest: OS build %@ not checked yet; checking", build)

        let id = MusicLogObserver.shared.subscribe(
            onLines: { [weak self] _, lines in self?.handle(lines: lines) },
            onNote: { _ in }
        )
        // A verdict may have arrived while subscribing; then nobody else will remove this token.
        lock.lock()
        if finished { lock.unlock(); MusicLogObserver.shared.unsubscribe(id) } else { subscription = id; lock.unlock() }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let deadline = Date().addingTimeInterval(driverWait)
            let onDisk = VirtualOutputPlugin.shared.isInstalledOnDisk
            var listed = VirtualDeviceEngine.findDevice() != nil
            while onDisk, !listed, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                listed = VirtualDeviceEngine.findDevice() != nil
            }
            self?.handle(driverOnDisk: onDisk, listed: listed)
        }
    }

    private func handle(lines: [String]) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        state.note(lines: lines)
        let result = evaluateLocked()
        lock.unlock()
        apply(result, driverAlreadyWarned: false)
    }

    private func handle(driverOnDisk: Bool, listed: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        state.noteDriver(installedOnDisk: driverOnDisk, listed: listed)
        // Warn about the driver now: the log check may take a long time (or never finish).
        let warnDriverNow = state.driverFailed && !driverWarned
        if warnDriverNow { driverWarned = true }
        let build = osBuild
        let result = evaluateLocked()
        lock.unlock()
        if warnDriverNow, let w = OSSelfTestState.warning(logFailed: false, driverFailed: true, osBuild: build) { showAlert(w) }
        apply(result, driverAlreadyWarned: warnDriverNow)
    }

    /// Caller holds the lock. Marks the run finished on a verdict.
    private func evaluateLocked() -> (OSSelfTestState.Outcome, String) {
        let outcome = state.outcome
        if outcome != .waiting { finished = true }
        return (outcome, osBuild)
    }

    private func apply(_ result: (OSSelfTestState.Outcome, String), driverAlreadyWarned: Bool) {
        let (outcome, build) = result
        switch outcome {
        case .waiting:
            return
        case .passed:
            defaults.set(build, forKey: OSSelfTest.kLastCheckedOSBuild)
            NSLog("OSSelfTest: OS build %@ passed", build)
            unsubscribe()
        case .failed(let logFailed, let driverFailed):
            // The build is not saved, so the next launch tests again (an app update may fix it).
            NSLog("OSSelfTest: OS build %@ failed (log %d, driver %d)", build, logFailed ? 1 : 0, driverFailed ? 1 : 0)
            unsubscribe()
            if logFailed {
                SwitchGate.block(reason: "Music's log lines do not parse on OS build \(build)")
                // Standard Mode checks the gate; the Exclusive Mode engine must also stop.
                DispatchQueue.main.async { NotificationCenter.default.post(name: .osSelfTestLogFailed, object: nil) }
            }
            lock.lock(); let warned = driverWarned; lock.unlock()
            guard let w = OSSelfTestState.warning(logFailed: logFailed, driverFailed: driverFailed && !warned, osBuild: build) else { return }
            showAlert(w)
        }
    }

    private func showAlert(_ w: (title: String, text: String)) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = w.title
            alert.informativeText = w.text
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    private func unsubscribe() {
        lock.lock(); let id = subscription; subscription = nil; lock.unlock()
        if let id { MusicLogObserver.shared.unsubscribe(id) }
    }
}
