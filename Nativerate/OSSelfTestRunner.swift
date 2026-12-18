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
        lock.unlock()
        NSLog("OSSelfTest: OS build %@ not checked yet; checking", build)

        subscription = MusicLogObserver.shared.subscribe(
            onLines: { [weak self] _, lines in self?.handle(lines: lines) },
            onNote: { _ in }
        )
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
        apply(result)
    }

    private func handle(driverOnDisk: Bool, listed: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        state.noteDriver(installedOnDisk: driverOnDisk, listed: listed)
        let result = evaluateLocked()
        lock.unlock()
        apply(result)
    }

    /// Caller holds the lock. Marks the run finished on a verdict.
    private func evaluateLocked() -> (OSSelfTestState.Outcome, String) {
        let outcome = state.outcome
        if outcome != .waiting { finished = true }
        return (outcome, osBuild)
    }

    private func apply(_ result: (OSSelfTestState.Outcome, String)) {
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
            if logFailed { SwitchGate.block(reason: "Music's log lines do not parse on OS build \(build)") }
            guard let w = OSSelfTestState.warning(logFailed: logFailed, driverFailed: driverFailed, osBuild: build) else { return }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = w.title
                alert.informativeText = w.text
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    private func unsubscribe() {
        if let id = subscription { MusicLogObserver.shared.unsubscribe(id) }
        subscription = nil
    }
}
