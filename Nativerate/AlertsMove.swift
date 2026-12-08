//
//  AlertsMove.swift
//  Nativerate
//

import Foundation

/// The record of an alert-sound move ([device before, device the engine moved them to]) that
/// restoreAlerts() reads on stop and after a crash.
enum AlertsMove {
    /// The record to store when the engine moves the alerts to `target`, or nil to store nothing.
    /// An earlier unrestored record keeps its "before" device; its "moved to" device follows the
    /// target, or a second move (the user picks another "Other apps and alerts" device while
    /// Exclusive Mode is on) leaves the record naming the old target and the restore refuses to run.
    static func record(saved: [String]?, before: String, target: String) -> [String]? {
        if let saved, saved.count == 2 { return saved[1] == target ? nil : [saved[0], target] }
        return before != target ? [before, target] : nil
    }
}
