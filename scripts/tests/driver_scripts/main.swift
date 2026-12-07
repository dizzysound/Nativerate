import Foundation

// The shell commands the driver installer runs as root, executed here unprivileged with launchctl,
// killall and chown replaced by stubs. macOS 14.4+ refuses `launchctl kickstart` for coreaudiod
// under SIP ("150: Operation not permitted"), so the restart has to fall back to killall.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if !ok { failures += 1; print("FAIL \(name) \(detail())") }
}

let fm = FileManager.default
let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("driver_scripts-\(getpid())")
try! fm.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: work) }
let calls = work.appendingPathComponent("calls").path

func stub(_ name: String, _ body: String) -> String {
    let p = work.appendingPathComponent(name).path
    try! "#!/bin/sh\necho \"\(name) $*\" >> '\(calls)'\n\(body)\n".write(toFile: p, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
    return p
}
let launchctl = stub("launchctl", "[ \"$KICKSTART\" = ok ] && exit 0; echo 'Operation not permitted' >&2; exit 150")
let killall = stub("killall", "[ \"$KILLALL\" = fail ] && exit 1; exit 0")
let chown = stub("chown", "exit 0")

func stubbed(_ command: String) -> String {
    let s = command.replacingOccurrences(of: "/bin/launchctl", with: launchctl)
        .replacingOccurrences(of: "/usr/bin/killall", with: killall)
        .replacingOccurrences(of: "/usr/sbin/chown", with: chown)
    // nothing may reach the real coreaudiod, whatever the command looks like
    let rest = s.replacingOccurrences(of: launchctl, with: "").replacingOccurrences(of: killall, with: "")
    precondition(!rest.contains("launchctl") && !rest.contains("killall "), "unstubbed restart command: \(command)")
    return s
}

func sh(_ command: String, kickstart: String = "refused", killallResult: String = "ok") -> (status: Int32, calls: [String]) {
    try? fm.removeItem(atPath: calls)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.environment = ["KICKSTART": kickstart, "KILLALL": killallResult, "PATH": work.path]
    p.standardError = Pipe()
    try! p.run()
    p.waitUntilExit()
    let log = (try? String(contentsOfFile: calls, encoding: .utf8)) ?? ""
    return (p.terminationStatus, log.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("chown") })
}

/// The command an AppleScript template would hand to `do shell script`, without running it.
func command(of script: String, _ arguments: [String]) -> String {
    let admin = "do shell script cmd with administrator privileges with prompt promptText"
    precondition(script.contains(admin), "template no longer ends in the expected admin call")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script.replacingOccurrences(of: admin, with: "return cmd")] + arguments
    let out = Pipe()
    p.standardOutput = out
    try! p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    precondition(p.terminationStatus == 0, "template did not compile")
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
}

let src = work.appendingPathComponent("src.driver").path
let dst = work.appendingPathComponent("LSOutput.driver").path
func reset() {
    for p in [src, dst, dst + ".new", dst + ".old"] { try? fm.removeItem(atPath: p) }
    try! fm.createDirectory(atPath: src, withIntermediateDirectories: true)
    try! "new".write(toFile: src + "/payload", atomically: true, encoding: .utf8)
}
func installed() -> Bool { (try? String(contentsOfFile: dst + "/payload", encoding: .utf8)) == "new" }

let kick = "launchctl kickstart -kp system/com.apple.audio.coreaudiod"
let kill = "killall coreaudiod"

// install
let install = stubbed(command(of: DriverScripts.install, [src, dst, dst + ".new", dst + ".old", "prompt"]))
reset()
var r = sh(install)
check("install: refused kickstart falls back to killall", r.status == 0 && r.calls == [kick, kill], "\(r)")
check("install: driver copied", installed())
reset()
r = sh(install, kickstart: "ok")
check("install: no killall when kickstart works", r.status == 0 && r.calls == [kick], "\(r)")
reset()
r = sh(install, killallResult: "fail")
check("install: fails when neither restarts coreaudiod", r.status != 0, "\(r)")
reset()
try! fm.removeItem(atPath: src) // the copy fails
r = sh(install)
check("install: a failed copy fails and restarts nothing", r.status != 0 && r.calls.isEmpty, "\(r)")

// remove
let remove = stubbed(command(of: DriverScripts.remove, [dst, "prompt"]))
try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
r = sh(remove)
check("remove: refused kickstart falls back to killall", r.status == 0 && r.calls == [kick, kill], "\(r)")
check("remove: driver gone", !fm.fileExists(atPath: dst))

// the .pkg's postinstall
let pkg = try! String(contentsOfFile: "../make_driver_pkg.sh", encoding: .utf8)
let body = pkg.components(separatedBy: "<<'EOF'\n")[1].components(separatedBy: "\nEOF")[0]
precondition(body.contains("DST=\"/Library/Audio/Plug-Ins/HAL/LSOutput.driver\""))
let postinstall = stubbed(body.replacingOccurrences(of: "DST=\"/Library/Audio/Plug-Ins/HAL/LSOutput.driver\"", with: "DST='\(dst)'"))
try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
r = sh(postinstall.replacingOccurrences(of: "/usr/bin/xattr", with: "true").replacingOccurrences(of: "/bin/chmod", with: "true"))
check("pkg postinstall: refused kickstart falls back to killall", r.status == 0 && r.calls == [kick, kill], "\(r)")

if failures == 0 { print("driver_scripts: ok") } else { exit(1) }
