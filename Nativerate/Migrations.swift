//
//  Migrations.swift
//  Nativerate
//
//  One-time upgrade steps. On launch the app compares the build that ran last with the current build,
//  runs each pending step once in order, then saves the current build.
//

import Foundation

struct MigrationStep {
    /// The step runs when the last build is below this number and the current build is at or above it.
    let build: Int
    let name: String
    /// Must be safe to run twice. Throwing is logged and does not stop launch.
    let run: (UserDefaults) throws -> Void
}

enum Migrations {
    static let kLastRunBuild = "LastRunBuild"

    /// Real steps, oldest first. Add new ones at the end with a build number above the last.
    static let steps: [MigrationStep] = []

    /// Returns the names of the steps that ran (including ones that failed).
    @discardableResult
    static func run(currentBuild: String,
                    defaults: UserDefaults = .standard,
                    steps: [MigrationStep] = Migrations.steps,
                    log: (String) -> Void = { NSLog("Migrations: %@", $0) }) -> [String] {
        guard let current = Int(currentBuild) else { log("current build \"\(currentBuild)\" is not a number; skipped"); return [] }
        // First install: no saved build. Nothing to migrate; just record the build.
        guard defaults.object(forKey: kLastRunBuild) != nil else {
            defaults.set(current, forKey: kLastRunBuild)
            return []
        }
        let last = defaults.integer(forKey: kLastRunBuild)
        // Same build, or a downgrade: do nothing and keep the higher saved build.
        guard current > last else { return [] }
        var ran: [String] = []
        for step in steps.sorted(by: { $0.build < $1.build }) where step.build > last && step.build <= current {
            ran.append(step.name)
            do { try step.run(defaults) } catch { log("step \"\(step.name)\" failed: \(error)") }
        }
        defaults.set(current, forKey: kLastRunBuild)
        return ran
    }
}
