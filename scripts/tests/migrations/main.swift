import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }
struct Boom: Error {}

func freshDefaults() -> UserDefaults {
    let name = "migrations-test-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}
var order: [String] = []
func step(_ build: Int, _ name: String, fail: Bool = false) -> MigrationStep {
    MigrationStep(build: build, name: name) { _ in order.append(name); if fail { throw Boom() } }
}
let quiet: (String) -> Void = { _ in }
let steps = [step(23, "c"), step(22, "b"), step(21, "a")]  // unsorted on purpose

// first install: no steps, build saved
var d = freshDefaults()
check(Migrations.run(currentBuild: "21", defaults: d, steps: steps, log: quiet).isEmpty, "first install runs no steps")
check(d.integer(forKey: Migrations.kLastRunBuild) == 21, "first install saves the build")

// upgrade from 20 to 22: steps 21 and 22 run in order, 23 does not
d = freshDefaults(); d.set(20, forKey: Migrations.kLastRunBuild)
check(Migrations.run(currentBuild: "22", defaults: d, steps: steps, log: quiet) == ["a", "b"], "pending steps run in order")
check(d.integer(forKey: Migrations.kLastRunBuild) == 22, "upgrade saves the new build")
// second launch of the same build: nothing runs
check(Migrations.run(currentBuild: "22", defaults: d, steps: steps, log: quiet).isEmpty, "steps run once only")
// next upgrade runs only step 23
check(Migrations.run(currentBuild: "23", defaults: d, steps: steps, log: quiet) == ["c"], "later upgrade runs only the new step")

// downgrade: nothing runs, saved build stays
check(Migrations.run(currentBuild: "21", defaults: d, steps: steps, log: quiet).isEmpty, "downgrade runs no steps")
check(d.integer(forKey: Migrations.kLastRunBuild) == 23, "downgrade keeps the higher saved build")

// failing step is logged, later steps still run, build is saved
d = freshDefaults(); d.set(20, forKey: Migrations.kLastRunBuild)
var logs: [String] = []
let failing = [step(21, "bad", fail: true), step(22, "after")]
order = []
check(Migrations.run(currentBuild: "22", defaults: d, steps: failing, log: { logs.append($0) }) == ["bad", "after"], "failed step does not stop later steps")
check(logs.count == 1 && logs[0].contains("bad"), "failed step is logged")
check(d.integer(forKey: Migrations.kLastRunBuild) == 22, "build saved after a failed step")

// non-numeric build: skipped, nothing saved
d = freshDefaults()
check(Migrations.run(currentBuild: "abc", defaults: d, steps: steps, log: quiet).isEmpty && d.object(forKey: Migrations.kLastRunBuild) == nil, "non-numeric build is skipped")

// a real-style step: rename a defaults key, idempotent
d = freshDefaults(); d.set(20, forKey: Migrations.kLastRunBuild); d.set(true, forKey: "OldKey")
let rename = MigrationStep(build: 21, name: "rename") { u in
    if let v = u.object(forKey: "OldKey") { if u.object(forKey: "NewKey") == nil { u.set(v, forKey: "NewKey") }; u.removeObject(forKey: "OldKey") }
}
_ = Migrations.run(currentBuild: "21", defaults: d, steps: [rename], log: quiet)
check(d.bool(forKey: "NewKey") && d.object(forKey: "OldKey") == nil, "rename step moves the value")
try? rename.run(d)
check(d.bool(forKey: "NewKey"), "rename step is idempotent")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("migrations: all passed")
