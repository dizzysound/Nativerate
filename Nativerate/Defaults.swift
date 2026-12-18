//
//  Defaults.swift
//  Nativerate
//
//  Created by Vincent Neo on 23/4/22.
//

import Foundation

class Defaults: ObservableObject {
    static let shared = Defaults()
    static let kUserPreferIconStatusBarItem = "com.dizzysound.Nativerate-Key-UserPreferIconStatusBarItem"
    static let kSelectedDeviceUID = "com.dizzysound.Nativerate-Key-SelectedDeviceUID"
    static let kUserPreferBitDepthDetection = "com.dizzysound.Nativerate-Key-BitDepthDetection"
    static let kShellScriptPath = "KeyShellScriptPath"
    static let kUserPreferSampleRateMultiples = "PreferSampleRateMultiples"
    static let kMaxSampleRate = "MaxSampleRate"
    static let kUserPreferLocalFileDetection = "PreferLocalFileDetection"
    static let kUserPreferPauseWhileSwitching = "PreferPauseWhileSwitching"
    static let kSwitchGap = "SwitchGap"
    static let kUserPreferRendererEngine = "PreferRendererEngine"
    static let kRendererReleaseWhenIdle = "RendererReleaseWhenIdle"
    static let kOvershootProtection = "OvershootProtection"
    static let kTPDFDither = "TPDFDither"
    static let kSoftwareVolume = "SoftwareVolume"
    static let kIntegerMode = "RendererIntegerMode"
    static let kSwitchMargin = "RendererSwitchMargin"

    // Thread-safe readers backed directly by UserDefaults.standard for background queues/engines.
    static var preferRendererEngine: Bool { UserDefaults.standard.bool(forKey: kUserPreferRendererEngine) }
    static var preferPauseWhileSwitching: Bool { UserDefaults.standard.bool(forKey: kUserPreferPauseWhileSwitching) }
    static var preferLocalFileDetection: Bool { UserDefaults.standard.bool(forKey: kUserPreferLocalFileDetection) }
    static var preferSampleRateMultiples: Bool { UserDefaults.standard.bool(forKey: kUserPreferSampleRateMultiples) }
    /// Highest rate the user allows, in Hz; nil when off.
    static var maxSampleRate: Float64? {
        let v = UserDefaults.standard.double(forKey: kMaxSampleRate)
        return v > 0 ? v : nil
    }
    static var preferBitDepthDetection: Bool { UserDefaults.standard.bool(forKey: kUserPreferBitDepthDetection) }
    static var shellScriptPathValue: String? { UserDefaults.standard.string(forKey: kShellScriptPath) }
    static var selectedDeviceUIDValue: String? { UserDefaults.standard.string(forKey: kSelectedDeviceUID) }
    static var switchGapValue: SwitchGap {
        SwitchGap(rawValue: UserDefaults.standard.string(forKey: kSwitchGap) ?? "") ?? .normal
    }

    private init() {
        UserDefaults.standard.register(defaults: [
            Self.kUserPreferIconStatusBarItem : true,
            Self.kUserPreferBitDepthDetection : false,
            Self.kUserPreferSampleRateMultiples : false,
            Self.kMaxSampleRate : 0.0,
            Self.kUserPreferLocalFileDetection : false,
            Self.kUserPreferPauseWhileSwitching : false,
            Self.kSwitchGap : SwitchGap.normal.rawValue,
            Self.kSwitchMargin : SwitchGap.normal.rawValue,
            Self.kUserPreferRendererEngine : false,
            Self.kRendererReleaseWhenIdle : true,
            Self.kOvershootProtection : false,
            Self.kTPDFDither : false,
            Self.kSoftwareVolume : false,
            Self.kIntegerMode : false
        ])
        
        self.shellScriptPath = UserDefaults.standard.string(forKey: Self.kShellScriptPath)
        self.userPreferIconStatusBarItem = UserDefaults.standard.bool(forKey: Self.kUserPreferIconStatusBarItem)
        self.userPreferBitDepthDetection = UserDefaults.standard.bool(forKey: Self.kUserPreferBitDepthDetection)
        self.userPreferSampleRateMultiples = UserDefaults.standard.bool(forKey: Self.kUserPreferSampleRateMultiples)
        self.userMaxSampleRate = UserDefaults.standard.double(forKey: Self.kMaxSampleRate)
        self.userPreferLocalFileDetection = UserDefaults.standard.bool(forKey: Self.kUserPreferLocalFileDetection)
        self.userPreferPauseWhileSwitching = UserDefaults.standard.bool(forKey: Self.kUserPreferPauseWhileSwitching)
        self.switchGap = SwitchGap(rawValue: UserDefaults.standard.string(forKey: Self.kSwitchGap) ?? "") ?? .normal
        self.switchMargin = SwitchGap(rawValue: UserDefaults.standard.string(forKey: Self.kSwitchMargin) ?? "") ?? .normal
        self.userPreferRendererEngine = UserDefaults.standard.bool(forKey: Self.kUserPreferRendererEngine)
        self.rendererReleaseWhenIdle = UserDefaults.standard.bool(forKey: Self.kRendererReleaseWhenIdle)
        self.overshootProtection = UserDefaults.standard.bool(forKey: Self.kOvershootProtection)
        self.tpdfDither = UserDefaults.standard.bool(forKey: Self.kTPDFDither)
        self.softwareVolume = UserDefaults.standard.bool(forKey: Self.kSoftwareVolume)
        self.integerMode = UserDefaults.standard.bool(forKey: Self.kIntegerMode)
        OvershootProtection.shared.set(self.overshootProtection)
        TPDFDither.shared.set(self.tpdfDither)
        SoftwareVolume.shared.set(self.softwareVolume)
    }

    /// Settings > Exclusive Mode: Inter-sample overshoot protection (a fixed -3.0 dB on the output).
    @Published var overshootProtection: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kOvershootProtection)
            OvershootProtection.shared.set(newValue)
        }
    }

    /// Settings > Exclusive Mode: TPDF dither when B requantizes to an integer DAC under 32 bits.
    @Published var tpdfDither: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kTPDFDither)
            TPDFDither.shared.set(newValue)
        }
    }

    /// Settings > Exclusive Mode: the volume keys scale the output when the DAC has no volume control of its own.
    @Published var softwareVolume: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kSoftwareVolume)
            SoftwareVolume.shared.set(newValue)
        }
    }

    /// Exclusive Mode, Advanced (Integer Mode): a lossless track plays in the DAC's non-mixable integer
    /// format of its own depth (16, 24 or 32 bit) when the DAC has one (the engine reads the key at each
    /// track's switch decision).
    @Published var integerMode: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kIntegerMode)
        }
    }

    /// Exclusive Mode: give the DAC and the default output back while Music is idle (engine reads
    /// the UserDefaults key; the delay is RendererIdleSeconds, default 60).
    @Published var rendererReleaseWhenIdle: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kRendererReleaseWhenIdle)
        }
    }

    /// Exclusive Mode (`VirtualDeviceEngine`) owns rate switching and bit-perfect DAC playback via `LSOutput.driver`.
    @Published var userPreferRendererEngine: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferRendererEngine)
        }
    }

    /// Exclusive Mode: how far the DAC trails Music (SwitchGap.margin), so a late-reported skip is still
    /// cut at the gap between the tracks. The engine reads the key at its next rate change or start.
    @Published var switchMargin: SwitchGap {
        willSet {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.kSwitchMargin)
        }
    }

    @Published var switchGap: SwitchGap {
        willSet {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.kSwitchGap)
        }
    }
    
    @Published var userPreferPauseWhileSwitching: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferPauseWhileSwitching)
        }
    }
    
    @Published var userPreferLocalFileDetection: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferLocalFileDetection)
        }
    }
    
    /// Highest sample rate in Hz; 0 is off.
    @Published var userMaxSampleRate: Double {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kMaxSampleRate)
        }
    }

    @Published var userPreferSampleRateMultiples: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferSampleRateMultiples)
        }
    }
    
    @Published var userPreferIconStatusBarItem: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferIconStatusBarItem)
        }
    }
    
    var selectedDeviceUID: String? {
        get {
            return UserDefaults.standard.string(forKey: Self.kSelectedDeviceUID)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.kSelectedDeviceUID)
        }
    }
    
    @Published var shellScriptPath: String? {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kShellScriptPath)
        }
    }
    
    @Published var userPreferBitDepthDetection: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: Self.kUserPreferBitDepthDetection)
        }
    }


    @MainActor func setPreferBitDepthDetection(newValue: Bool) {
        self.userPreferBitDepthDetection = newValue
    }
    
    @MainActor func setShellScriptPath(newValue: String?) {
        self.shellScriptPath = newValue
    }
    
    @MainActor func setPreferSampleRateMultiple(newValue: Bool) {
        self.userPreferSampleRateMultiples = newValue
    }

    var statusBarItemTitle: String {
        let title = self.userPreferIconStatusBarItem ? "Show Sample Rate" : "Show Icon"
        return title
    }
}
