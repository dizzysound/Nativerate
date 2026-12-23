//
//  MenuBarController.swift
//  Nativerate
//
//  Created by Vincent Neo on 18/6/25.
//

import Combine
import Observation
import SwiftUI

@Observable
class MenuBarController {
    // One instance for the whole app: AppDelegate reads its OutputDevices too.
    static let shared = MenuBarController()

    @ObservationIgnored
    var outputDevices: OutputDevices!
    
    @ObservationIgnored
    private var mrController: MediaRemoteController!
    
    // Owned here, next to the only OutputDevices, so there is exactly one switcher.
    @ObservationIgnored
    private var trackBoundarySwitcher: TrackBoundarySwitcher!

    @ObservationIgnored
    var bitPerfectCheck: BitPerfectCheck!

    @ObservationIgnored
    private var virtualEngine: VirtualDeviceEngine!

    @ObservationIgnored
    private var rendererCancellable: AnyCancellable?

    @ObservationIgnored
    private var startGeneration = 0

    @ObservationIgnored
    private var driverOpPending = false
    @ObservationIgnored
    private var afterRecovery = AfterRecovery()

    private init() {
        let outputDevices = OutputDevices()
        self.outputDevices = outputDevices
        DACInfoCache.shared.bind(to: outputDevices)
        self.bitPerfectCheck = BitPerfectCheck(outputDevice: { [weak outputDevices] in
            (outputDevices?.selectedOutputDevice ?? outputDevices?.defaultOutputDevice)?.id
        })
        self.virtualEngine = VirtualDeviceEngine(outputDevices: outputDevices)
    }

    @ObservationIgnored
    private var started = false

    /// Starts everything that acts: the Music listener, the track-boundary switcher, the output recovery
    /// and Exclusive Mode. AppDelegate calls it once the account is known to be an administrator's, so a
    /// non-admin account never gets a hogged DAC behind the "Requires Privileges" alert.
    func start() {
        guard !started else { return }
        started = true
        let outputDevices = self.outputDevices!
        self.mrController = MediaRemoteController(outputDevices: outputDevices)
        self.trackBoundarySwitcher = TrackBoundarySwitcher(outputDevices: outputDevices)
        // an earlier run that died can leave the virtual device as the default output. Exclusive Mode starts
        // once that is recovered; a driver install or removal waits too
        driverOpPending = true
        afterRecovery.begin()
        OutputRecovery.offMain(VirtualDeviceEngine.recoverOutput) { [weak self] in
            guard let self else { return }
            self.driverOpPending = false
            let held = self.afterRecovery.end()
            self.rendererCancellable = Defaults.shared.$userPreferRendererEngine
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] on in
                    if on { self?.startRenderer() } else { self?.stopRendererEngines() }
                }
            held?()
        }
        // stop the engine (it hands the DAC and default output back) when the self-test blocks switching
        NotificationCenter.default.addObserver(forName: .osSelfTestLogFailed, object: nil, queue: .main) { [weak self] _ in
            self?.stopRendererEngines()
        }
    }

    /// Exclusive Mode uses the virtual output device (LSOutput.driver HAL plug-in), which enables
    /// hog mode and non-mixable integer output on the DAC. Without the plug-in nothing starts and
    /// the setting goes off (the menu only offers Exclusive Mode once the driver is installed).
    private func startRenderer() {
        // a driver install or removal in flight starts it afterwards (changeVirtualDevice) if the setting is still on
        guard !driverOpPending, !VirtualOutputPlugin.shared.busy else { return }
        // After a failed OS self-test the engine stays off for this launch (the setting is kept)
        guard !SwitchGate.isBlocked else { return }
        startGeneration += 1
        let gen = startGeneration
        if VirtualDeviceEngine.findDevice() != nil {
            virtualEngine.start()
            DriverUpdatePrompt.shared.showIfOutdated()
            return
        }
        guard VirtualOutputPlugin.shared.isInstalledOnDisk else {
            print("[Exclusive Mode] the virtual output device isn't installed; Exclusive Mode stays off")
            Defaults.shared.userPreferRendererEngine = false
            return
        }
        // installed, but the HAL lists the device a moment later (login, coreaudiod restarting)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = DispatchTime.now() + .seconds(10)
            while DispatchTime.now() < deadline, VirtualDeviceEngine.findDevice() == nil {
                Thread.sleep(forTimeInterval: 0.25)
            }
            let found = VirtualDeviceEngine.findDevice() != nil
            DispatchQueue.main.async {
                guard let self, self.startGeneration == gen, Defaults.shared.userPreferRendererEngine else { return }
                if found {
                    self.virtualEngine.start()
                    DriverUpdatePrompt.shared.showIfOutdated()
                } else {
                    print("[Exclusive Mode] the virtual output device is installed but coreaudiod doesn't list it; Exclusive Mode stays off")
                    Defaults.shared.userPreferRendererEngine = false
                }
            }
        }
    }

    private func stopRendererEngines(completion: (() -> Void)? = nil) {
        startGeneration += 1
        virtualEngine.stopAsync {
            completion?()
        }
    }

    /// Install/update (true) or remove (false) the virtual output device. The engine is stopped
    /// asynchronously first (it hands the DAC and the default output back) and started again afterwards.
    /// `enableAfter`: turn Exclusive Mode on when the install succeeds (the menu's "Install Exclusive
    /// Mode Driver…"). Removing the driver turns Exclusive Mode off (startRenderer finds no device).
    func changeVirtualDevice(install: Bool, enableAfter: Bool = false) {
        let plugin = VirtualOutputPlugin.shared
        guard !plugin.busy else { return }
        guard !driverOpPending else {
            // the menu still offers the command during a recovery: run it afterwards
            _ = afterRecovery.hold { [weak self] in self?.changeVirtualDevice(install: install, enableAfter: enableAfter) }
            return
        }
        driverOpPending = true
        let wasOn = Defaults.shared.userPreferRendererEngine
        stopRendererEngines { [weak self] in
            guard let self else { return }
            let after: (Bool) -> Void = { [weak self] ok in
                guard let self else { return }
                self.afterRecovery.begin()
                OutputRecovery.offMain(VirtualDeviceEngine.recoverOutput) { [weak self] in
                    guard let self else { return }
                    self.driverOpPending = false
                    let held = self.afterRecovery.end()
                    let nowOn = Defaults.shared.userPreferRendererEngine
                    if install, ok, enableAfter, !nowOn {
                        Defaults.shared.userPreferRendererEngine = true // the sink starts it
                    } else if nowOn || wasOn {
                        if nowOn { self.startRenderer() }
                    }
                    held?()
                }
            }
            if install { plugin.install(done: after) } else { plugin.remove(done: after) }
        }
    }

    /// Called on quit: stops the renderer with bounded termination teardown, gives the DAC back,
    /// restores the default output and Music's volume.
    func stopRenderer(forTermination: Bool = true) {
        startGeneration += 1
        // a recovery still moving the default output back finishes before the process exits
        if forTermination { OutputRecovery.waitForPending() }
        virtualEngine.stop(forTermination: forTermination)
        mrController?.stop()
    }
}
