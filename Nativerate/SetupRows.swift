//
//  SetupRows.swift
//  Nativerate
//
//  The rows of the Setup window as pure data: what each reading means and which fix it offers.
//  Foundation only, so scripts/tests/setup_rows can compile it alone.
//

import Foundation

enum SetupPermission: Equatable {
    case granted
    case denied
    case notDetermined
    case unknown
}

enum SetupDriver: Equatable {
    case notInstalled
    case installed
    case outdated
}

/// What the Setup window's button does. The window maps each case to its system call.
enum SetupAction: Equatable {
    case installDriver
    case requestMicrophone
    case openMicrophoneSettings
    case requestAutomation
    case openAutomationSettings
    case setVolume100
}

struct SetupRow: Equatable, Identifiable {
    enum Status: Equatable { case ok, todo, unknown }

    let id: String
    let title: String
    let status: Status
    let detail: String
    /// A button for the fix; nil when the fix is a plain instruction in `detail`.
    let action: SetupAction?
    let actionTitle: String?
}

struct SetupInputs: Equatable {
    var driver: SetupDriver
    var microphone: SetupPermission
    var musicRunning: Bool
    var automation: SetupPermission
    /// Music's `losslessEnabled` preference; nil when absent.
    var lossless: Bool?
    /// Music's Sound Check preference; nil when absent (Music then treats it as off).
    var soundCheck: Bool?
    /// Music's volume; nil when it couldn't be read.
    var volume: Int?
}

enum SetupRows {

    static let musicSettingsPath = "Music > Settings > Playback"

    static let latencyNote = "Exclusive Mode plays 0.35-0.75 s behind Music (Settings > Switch margin, 0.5 s by default). Pausing and skipping still act at once in Music; the sound follows a moment later."

    static func rows(_ i: SetupInputs) -> [SetupRow] {
        [driver(i), microphone(i), automation(i), lossless(i), soundCheck(i), volume(i)]
    }

    static func allOK(_ rows: [SetupRow]) -> Bool { rows.allSatisfy { $0.status == .ok } }

    private static func driver(_ i: SetupInputs) -> SetupRow {
        switch i.driver {
        case .installed:
            return SetupRow(id: "driver", title: "Exclusive Mode driver", status: .ok, detail: "Installed.", action: nil, actionTitle: nil)
        case .outdated:
            return SetupRow(id: "driver", title: "Exclusive Mode driver", status: .todo, detail: "An older driver is installed. Update it to use Exclusive Mode.", action: .installDriver, actionTitle: "Update…")
        case .notInstalled:
            return SetupRow(id: "driver", title: "Exclusive Mode driver", status: .todo, detail: "Not installed. Only Exclusive Mode needs it; Standard Mode works without it. Installing asks for an administrator password.", action: .installDriver, actionTitle: "Install…")
        }
    }

    private static func microphone(_ i: SetupInputs) -> SetupRow {
        let why = "Exclusive Mode reads Music's sound from Nativerate's own virtual device, and macOS counts that as a microphone. Nothing is recorded."
        switch i.microphone {
        case .granted:
            return SetupRow(id: "microphone", title: "Microphone permission", status: .ok, detail: "Allowed.", action: nil, actionTitle: nil)
        case .notDetermined:
            return SetupRow(id: "microphone", title: "Microphone permission", status: .todo, detail: why, action: .requestMicrophone, actionTitle: "Allow…")
        case .denied:
            return SetupRow(id: "microphone", title: "Microphone permission", status: .todo, detail: "Denied. Allow Nativerate in System Settings > Privacy & Security > Microphone, then turn Exclusive Mode off and on. " + why, action: .openMicrophoneSettings, actionTitle: "Open System Settings")
        case .unknown:
            return SetupRow(id: "microphone", title: "Microphone permission", status: .unknown, detail: "Couldn't be read. Check System Settings > Privacy & Security > Microphone.", action: .openMicrophoneSettings, actionTitle: "Open System Settings")
        }
    }

    private static func automation(_ i: SetupInputs) -> SetupRow {
        let title = "Automation permission for Music"
        switch i.automation {
        case .granted:
            return SetupRow(id: "automation", title: title, status: .ok, detail: "Allowed.", action: nil, actionTitle: nil)
        case .denied:
            return SetupRow(id: "automation", title: title, status: .todo, detail: "Denied. Turn on Music under Nativerate in System Settings > Privacy & Security > Automation. Nativerate needs it to ask Music about the current track.", action: .openAutomationSettings, actionTitle: "Open System Settings")
        case .notDetermined:
            return SetupRow(id: "automation", title: title, status: .todo, detail: "Not asked yet. Nativerate needs it to ask Music about the current track.", action: .requestAutomation, actionTitle: "Allow…")
        case .unknown:
            return SetupRow(id: "automation", title: title, status: .unknown, detail: i.musicRunning ? "Couldn't be read. Check System Settings > Privacy & Security > Automation." : "Music isn't running. Open Music, then press Refresh.", action: nil, actionTitle: nil)
        }
    }

    private static func lossless(_ i: SetupInputs) -> SetupRow {
        let title = "Music: Lossless Audio on"
        switch i.lossless {
        case true?:
            return SetupRow(id: "lossless", title: title, status: .ok, detail: "On.", action: nil, actionTitle: nil)
        case false?:
            return SetupRow(id: "lossless", title: title, status: .todo, detail: "Off. In \(musicSettingsPath), turn on Lossless Audio. Otherwise Apple Music streams lossy AAC.", action: nil, actionTitle: nil)
        case nil:
            return SetupRow(id: "lossless", title: title, status: .unknown, detail: "Not set in Music yet. Check \(musicSettingsPath) for Lossless Audio.", action: nil, actionTitle: nil)
        }
    }

    private static func soundCheck(_ i: SetupInputs) -> SetupRow {
        let title = "Music: Sound Check off"
        if i.soundCheck == true {
            return SetupRow(id: "soundCheck", title: title, status: .todo, detail: "On. In \(musicSettingsPath), turn off Sound Check. It scales each track's level.", action: nil, actionTitle: nil)
        }
        return SetupRow(id: "soundCheck", title: title, status: .ok, detail: "Off.", action: nil, actionTitle: nil)
    }

    private static func volume(_ i: SetupInputs) -> SetupRow {
        let title = "Music: volume 100"
        if let v = i.volume {
            if v == 100 { return SetupRow(id: "volume", title: title, status: .ok, detail: "100.", action: nil, actionTitle: nil) }
            return SetupRow(id: "volume", title: title, status: .todo, detail: "Music's volume is \(v). Below 100 it scales the samples.", action: .setVolume100, actionTitle: "Set to 100")
        }
        return SetupRow(id: "volume", title: title, status: .unknown,
                        detail: !i.musicRunning ? "Music isn't running. Open Music, then press Refresh." : "Couldn't be read. It needs the Automation permission above.",
                        action: nil, actionTitle: nil)
    }
}
