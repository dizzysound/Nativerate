# Nativerate Architecture & API Modernization

This document records the core architectural decisions behind Nativerate's audio transport, HAL driver, and macOS system integration (resolving proposals #105, #106, #107, and #108).

---

## 1. Bit-Perfect Transport Boundary: Virtual HAL Driver vs. Core Audio Process Taps (#107)

### Why `AudioHardwareCreateProcessTap` Cannot Replace Exclusive Mode
Core Audio Process Taps (`AudioHardwareCreateProcessTap` / `CATapDescription`, macOS 14.2+) were evaluated and prototyped in the legacy `RendererEngine.swift` implementation:
1. **Not strictly bit-identical:** Core Audio's process tap applies an unbypassable ingestion-side reconstruction/anti-aliasing filter and exposes tapped audio as 32-bit float inside a private HAL Aggregate Device. Synthetic impulse and bit-exact loopback tests confirm it is **not bit-identical** to exclusive integer transport.
2. **Sample-rate & drift coupling:** Process taps inherit the HAL output device's sample rate and require wrapping into a private Aggregate Device, adding aggregate drift complexity and silent-failure traps when Screen & System Audio Recording permission is denied.

### Decision
- **Exclusive Mode (`VirtualDeviceEngine` + `LSOutput.driver`)** is the sole bit-perfect engine: `LSOutput.driver` captures Music's raw samples via loopback, isolates other apps before the HAL mixer (`kAudioServerPlugInIOOperationProcessOutput`), steers its virtual clock via a PI loop (`'LSrs'`) to match the physical DAC's crystal, and outputs directly to the hogged DAC in non-mixable integer or float format without ASRC.
- **Legacy `RendererEngine.swift` has been retired**, removing dead process-tap code while extracting shared `RendererLog` (`RendererLog.swift`) and direct AppleEvent control (`MusicAppleEvents.swift`).
- **Future optional evaluation (non-Music "Other Apps" only):** Because non-Music audio (`OthersPlayer`) intentionally resamples via `AVAudioUnitVarispeed` to built-in speakers, capturing non-Music audio via `CATapDescription(stereoGlobalTapButExcludeProcesses:)` remains an optional future simplification only if the Screen & System Audio Recording permission trade-off becomes acceptable.

---

## 2. HAL Driver Architecture: Hardened `AudioServerPlugIn` vs. `AudioDriverKit` (#106)

| Dimension | `AudioServerPlugIn` (`LSOutput.driver`) | `AudioDriverKit` (`IOUserAudioDriver` `.dext`) |
|---|---|---|
| **Process isolation** | Loaded in `_coreaudiod` (mitigated via lock-free RT paths + ASan/UBSan/TSan harness) | Isolated user-space `.dext` process |
| **Per-client pre-mix isolation** | Native via `kAudioServerPlugInIOOperationProcessOutput` (`inClientID` → `gMusic_PID`) | **Unavailable:** `IOUserAudioDriver` exposes device-level IO streams, not per-client `ProcessOutput` hooks |
| **Steerable virtual clock** | Direct wait-free control in `GetZeroTimeStamp` (`'LSrs'`) | Possible via `IOUserAudioClockDevice`, heavier `IOUserClient` IPC |
| **Signing & distribution** | Standard Developer ID signing | Requires Apple-approved DriverKit entitlements |

### Decision
- **Phase 1 (Current):** Retain `AudioServerPlugIn` (`HALPlugin/LSOutput.c`) as the only macOS driver architecture that supports bit-perfect per-client pre-mix separation of Music from other apps. Enforce C11 race-free atomics across all RT snapshot rings (`LSClockSnapshotSlot`, `LSZTSCacheSlot`), verify continuously with `HALPlugin/test_sanitizers.sh` (ASan + UBSan + TSan), install atomically via `argv`-based `VirtualOutputPlugin` + `launchctl kickstart -kp system/com.apple.audio.coreaudiod` (no `killall`, no shell string interpolation), and provide `scripts/make_driver_pkg.sh` for signed `.pkg` installer distribution.
- **Phase 2 (Strategic Trigger):** Re-evaluate `AudioDriverKit` only if Apple deprecates `AudioServerPlugIn`, adds per-client pre-mix isolation to `AudioDriverKit`, or Mac App Store distribution becomes a project goal.

---

## 3. Native Core Audio Layer & Apple Silicon Audio Workgroups (#105)

- **`CoreAudioHAL.swift` replaces `SimplyCoreAudio`:** Consolidates all HAL property queries, `HALAudioDevice` value snapshots, and `CoreAudioDeviceObserver` (`AudioObjectAddPropertyListenerBlock` on a dedicated serial queue delivering immutable snapshots to the main thread). Eliminates third-party dependency drift and off-main `@Published` races across both standard mode and Exclusive Mode.
- **Audio Workgroups (`kAudioDevicePropertyIOThreadOSWorkgroup`):** `CA.ioThreadWorkgroup(_:)` queries the physical DAC's primary IO thread `os_workgroup_t` (reported in engine startup logs and `LogExport` device snapshots), and `CA.withJoinedWorkgroup(_:_:)` wraps `os_workgroup_join`/`os_workgroup_leave` for auxiliary real-time audio work. The control thread runs at `QOS_CLASS_USER_INITIATED` paired with an App Nap activity token (`.userInitiatedAllowingIdleSystemSleep`), keeping real-time audio strictly inside Core Audio's workgroup-managed IOProcs.

---

## 4. Modern macOS IPC, Timing, Login & Unified Log Primitives (#108)

- **Direct Timed AppleEvents (`MusicAppleEvents.swift`):** Replaces per-query `/usr/bin/osascript` subprocess forks and main-thread-only `NSAppleScript` calls with CoreServices `AESendMessage` using explicit kernel-enforced `timeoutInTicks` (`kAEWaitReply | kAENeverInteract`) and verified `com.apple.Music` sdef FourCC codes. Zero subprocess forks, zero string escaping, sub-millisecond latency, thread-safe from any queue.
- **Monotonic Elapsed Timing (`MonotonicClock.swift`):** All engine deadlines, settle timers, idle timers, stall policies (`StallPolicy.ListenerWatch`), Sound Check track windows (`SourceInference.SoundCheckHistory`), retry backoffs, and log offsets use `MonotonicInstant` backed by Swift's `ContinuousClock` (`mach_continuous_time()`), eliminating NTP clock-step and sleep/wake bugs while reserving `Date` strictly for wall-clock display/persistence.
- **Native Launch-at-Login (`LaunchAtLogin.swift`):** Uses `SMAppService.mainApp` (macOS 13+) with `.requiresApproval` handling directly in Settings > General.
- **Unified Music Log Observer (`MusicLogObserver.swift`):** Consolidates `Console.swift` and `VirtualDeviceEngine` onto a single bounded, properly reaped `/usr/bin/log stream` subprocess with raw-byte line framing, EOF cleanup, exponential backoff, and clean shutdown on app termination.
