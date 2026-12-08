import CoreAudio
import CoreServices
import Foundation

var failed = 0
func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got != want {
        print("FAIL \(name): got \(got), want \(want)")
        failed += 1
    } else {
        print("ok   \(name)")
    }
}

// MARK: - MonotonicInstant (#108)

let m0 = MonotonicInstant.now
Thread.sleep(forTimeInterval: 0.02)
let m1 = MonotonicInstant.now
check("#108 MonotonicInstant advances monotonically", m1 > m0, true)
check("#108 MonotonicInstant elapsed >= 15 ms", m1.timeIntervalSince(m0) >= 0.015, true)
check("#108 MonotonicInstant addingTimeInterval", m0.addingTimeInterval(5.5).timeIntervalSince(m0) == 5.5, true)
check("#108 MonotonicInstant distantPast < now < distantFuture", MonotonicInstant.distantPast < m0 && m0 < MonotonicInstant.distantFuture, true)

// MARK: - MusicAppleEvents FourCC & Enum Decoding (#108)

check("#108 fourCC('hook')", MusicAppleEvents.fourCC("hook"), 0x686F6F6B)
check("#108 fourCC('pPlS')", MusicAppleEvents.fourCC("pPlS"), 0x70506C53)
check("#108 fourCC('pEQ ')", MusicAppleEvents.fourCC("pEQ "), 0x70455120)
check("#108 decodePlayerState playing", MusicAppleEvents.decodePlayerState(MusicAppleEvents.statePlaying), "playing")
check("#108 decodePlayerState paused", MusicAppleEvents.decodePlayerState(MusicAppleEvents.statePaused), "paused")
check("#108 decodePlayerState stopped", MusicAppleEvents.decodePlayerState(MusicAppleEvents.stateStopped), "stopped")
check("#108 decodePlayerState fast forwarding", MusicAppleEvents.decodePlayerState(MusicAppleEvents.stateFastForwarding), "fast forwarding")
check("#108 decodePlayerState rewinding", MusicAppleEvents.decodePlayerState(MusicAppleEvents.stateRewinding), "rewinding")
check("#108 decodePlayerState unknown -> nil", MusicAppleEvents.decodePlayerState(0x3F3F3F3F), nil)
check("#108 decodeCloudStatus subscription", MusicAppleEvents.decodeCloudStatus(MusicAppleEvents.cloudSubscription), "subscription")
check("#108 decodeCloudStatus matched", MusicAppleEvents.decodeCloudStatus(MusicAppleEvents.cloudMatched), "matched")
check("#108 decodeCloudStatus uploaded", MusicAppleEvents.decodeCloudStatus(MusicAppleEvents.cloudUploaded), "uploaded")
check("#108 decodeCloudStatus purchased", MusicAppleEvents.decodeCloudStatus(MusicAppleEvents.cloudPurchased), "purchased")
check("#108 decodeCloudStatus unknown code -> empty", MusicAppleEvents.decodeCloudStatus(0x3F3F3F3F), "")

// MARK: - MusicLogObserver Backoff (#108)

check("#108 backoff healthy uptime (>= 30s) -> 1s", MusicLogObserver.backoffDelay(quickDeaths: 0, livedSeconds: 45), 1.0)
check("#108 backoff 1st quick death -> 1s", MusicLogObserver.backoffDelay(quickDeaths: 1, livedSeconds: 2), 1.0)
check("#108 backoff 2nd quick death -> 2s", MusicLogObserver.backoffDelay(quickDeaths: 2, livedSeconds: 2), 2.0)
check("#108 backoff 3rd quick death -> 4s", MusicLogObserver.backoffDelay(quickDeaths: 3, livedSeconds: 2), 4.0)
check("#108 backoff 4th quick death -> 8s", MusicLogObserver.backoffDelay(quickDeaths: 4, livedSeconds: 2), 8.0)
check("#108 backoff 5th quick death -> 16s", MusicLogObserver.backoffDelay(quickDeaths: 5, livedSeconds: 2), 16.0)
check("#108 backoff 6th quick death -> 30s cap", MusicLogObserver.backoffDelay(quickDeaths: 6, livedSeconds: 2), 30.0)
check("#120 MusicLogObserver predicate excludes Encoder.cpp", MusicLogObserver.predicate.contains("NOT eventMessage CONTAINS \"Encoder.cpp\""), true)

// MARK: - CoreAudioHAL (#105)

check("#105 CA.lookup(0) -> nil", HALAudioDevice.lookup(id: 0), nil)
check("#105 CA.nominalSampleRate(0) -> nil", CA.nominalSampleRate(0), nil)
// readChunk must not raise when the descriptor is closed under it (#145)
do {
    var fds: [Int32] = [0, 0]
    _ = pipe(&fds)
    _ = write(fds[1], "abc\n", 4)
    check("#145 readChunk returns pending bytes", MusicLogObserver.readChunk(fd: fds[0])?.count, 4)
    close(fds[1])
    check("#145 readChunk at EOF -> empty", MusicLogObserver.readChunk(fd: fds[0])?.isEmpty, true)
    close(fds[0])
    check("#145 readChunk on closed fd -> nil (no crash)", MusicLogObserver.readChunk(fd: fds[0]) == nil, true)
}

// ensureStarted/subscribe must respect backoff and the circuit breaker (#145)
check("#145 shouldSpawn: first start", MusicLogObserver.shouldSpawn(active: false, processRunning: false, retryPending: false, quickDeaths: 0), true)
check("#145 shouldSpawn: running -> no", MusicLogObserver.shouldSpawn(active: true, processRunning: true, retryPending: false, quickDeaths: 0), false)
check("#145 shouldSpawn: exited, no backoff -> yes", MusicLogObserver.shouldSpawn(active: true, processRunning: false, retryPending: false, quickDeaths: 0), true)
check("#145 shouldSpawn: backoff pending -> no", MusicLogObserver.shouldSpawn(active: true, processRunning: false, retryPending: true, quickDeaths: 2), false)
check("#145 shouldSpawn: at maxQuickDeaths -> yes", MusicLogObserver.shouldSpawn(active: true, processRunning: false, retryPending: false, quickDeaths: 5), true)
check("#145 shouldSpawn: circuit breaker open -> no", MusicLogObserver.shouldSpawn(active: true, processRunning: false, retryPending: false, quickDeaths: 6), false)
check("#145 shouldSpawn: start in flight -> no", MusicLogObserver.shouldSpawn(active: true, processRunning: false, retryPending: false, quickDeaths: 0, launching: true), false)

check("#105 CA.ioThreadWorkgroup(0) -> nil", CA.ioThreadWorkgroup(0) == nil, true)
check("#105 CA.array on unknown object -> empty", CA.array(0, CA.addr(kAudioDevicePropertyStreams), AudioStreamID.self).isEmpty, true)

// Validate live HAL device enumeration doesn't crash and produces consistent snapshots
let outputs = HALAudioDevice.allOutputDevices()
for d in outputs {
    check("#105 HALAudioDevice id != 0 (\(d.name))", d.id != 0, true)
    check("#105 HALAudioDevice non-empty name", !d.name.isEmpty, true)
}

if failed > 0 {
    print("FAILED: \(failed) checks")
    exit(1)
}
print("all passed")
