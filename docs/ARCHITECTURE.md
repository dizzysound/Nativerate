# Nativerate Architecture & API Modernization

This document records the core architectural decisions behind Nativerate's audio transport, HAL driver, and macOS system integration (resolving proposals #105, #106, #107, and #108).

---

## 1. Bit-Perfect Transport Boundary: Virtual HAL Driver vs. Core Audio Process Taps (#107)

### Why `AudioHardwareCreateProcessTap` Cannot Replace Exclusive Mode
Core Audio process taps (`AudioHardwareCreateProcessTap` / `CATapDescription`) were prototyped in the research repository (`dizzysound/music-tap-spike`, branch `renderer`, `log.md`, September 2026, macOS 26.6.2, Neumann MT 48) and shipped for a time as `RendererEngine.swift`. What was measured there:
1. **No exclusive access to the DAC:** a tap needs Music to render into the same device's mix. With the DAC hogged, Music moves to another device; with a non-mixable format set, the tap has no format and delivers nothing.
2. **Bit-exactness was not the deciding problem:** on a mixable device with nothing else playing, the renderer's output matched what the tap delivered, sample for sample, at the HAL mix. Compared with the source file, 16-bit material was recoverable exactly and a small share of 24-bit samples differed by one step; the measurement could not tell Music's part in that from the tap's (see the macOS 26 note in the README).
3. **Fragile across rate changes:** a running tap stopped delivering audio correctly after the device changed rate, so every switch had to rebuild it. It also needs the System Audio Recording permission.

### Decision
- **Exclusive Mode (`VirtualDeviceEngine` + `LSOutput.driver`)** is the sole bit-perfect engine: `LSOutput.driver` loops Music's samples back to its input, isolates other apps before the HAL mixer (`kAudioServerPlugInIOOperationProcessOutput`), and has its virtual clock steered (`'LSrs'`) by the engine to match the DAC's. The engine reads that loopback and plays it on the hogged DAC, in a non-mixable integer format when the DAC has one, without asynchronous sample-rate conversion.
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
- **Phase 1 (Current):** Retain `AudioServerPlugIn` (`HALPlugin/LSOutput.c`) as the only macOS driver architecture that supports bit-perfect per-client pre-mix separation of Music from other apps. Enforce C11 race-free atomics across all RT snapshot rings (`LSClockSnapshotSlot`, `LSZTSCacheSlot`), verify continuously with `HALPlugin/test_sanitizers.sh` (ASan + UBSan + TSan), install from the app (`VirtualOutputPlugin`: paths passed to AppleScript as `argv` and quoted, a staged copy swapped into place with rollback, then `launchctl kickstart -kp system/com.apple.audio.coreaudiod`, falling back to `killall coreaudiod` because SIP refuses the kickstart), and provide `scripts/make_driver_pkg.sh` to build a standalone `.pkg` (signing it needs a Developer ID Installer certificate; releases currently ship the driver only inside the app).
- **Phase 2 (Strategic Trigger):** Re-evaluate `AudioDriverKit` only if Apple deprecates `AudioServerPlugIn`, adds per-client pre-mix isolation to `AudioDriverKit`, or Mac App Store distribution becomes a project goal.

---

## 3. Native Core Audio Layer & Apple Silicon Audio Workgroups (#105)

- **`CoreAudioHAL.swift` replaces `SimplyCoreAudio`:** Consolidates all HAL property queries, `HALAudioDevice` value snapshots, and `CoreAudioDeviceObserver` (`AudioObjectAddPropertyListenerBlock` on a dedicated serial queue delivering immutable snapshots to the main thread). Eliminates third-party dependency drift and off-main `@Published` races across both standard mode and Exclusive Mode.
- **Audio Workgroups (`kAudioDevicePropertyIOThreadOSWorkgroup`):** `CA.ioThreadWorkgroup(_:)` queries the physical DAC's primary IO thread `os_workgroup_t` (reported in engine startup logs and `LogExport` device snapshots), and `CA.withJoinedWorkgroup(_:_:)` wraps `os_workgroup_join`/`os_workgroup_leave` for auxiliary real-time audio work (nothing calls it yet). The control thread runs at `QOS_CLASS_USER_INITIATED` and the app holds an App Nap activity token (`.userInitiatedAllowingIdleSystemSleep`, `.latencyCritical`), keeping real-time audio strictly inside Core Audio's workgroup-managed IOProcs.

---

## 4. Modern macOS IPC, Timing, Login & Unified Log Primitives (#108)

- **Direct Timed AppleEvents (`MusicAppleEvents.swift`):** For playback control and track queries, replaces per-query `/usr/bin/osascript` subprocess forks and main-thread-only `NSAppleScript` calls with CoreServices `AESendMessage` using explicit kernel-enforced `timeoutInTicks` (`kAEWaitReply | kAENeverInteract`) and verified `com.apple.Music` sdef FourCC codes. These queries fork no subprocess, need no string escaping, and are safe from any queue. `osascript` is still run for driver install and removal (`OsascriptRunner`) and for the Music state in a log export.
- **Monotonic Elapsed Timing (`MonotonicClock.swift`):** All engine deadlines, settle timers, idle timers, stall policies (`StallPolicy.ListenerWatch`), Sound Check track windows (`SourceInference.SoundCheckHistory`), retry backoffs, and log offsets use `MonotonicInstant` backed by Swift's `ContinuousClock` (`mach_continuous_time()`), eliminating NTP clock-step and sleep/wake bugs while `Date` is kept for wall-clock display, persistence and APIs that require it (such as `NSCondition.wait(until:)`).
- **Native Launch-at-Login (`LaunchAtLogin.swift`):** Uses `SMAppService.mainApp` (macOS 13+) with `.requiresApproval` handling directly in Settings > General.
- **Unified Music Log Observer (`MusicLogObserver.swift`):** Gives `Console.swift` (Switching mode, which still falls back to `OSLogStore` when the stream has no recent line) and `VirtualDeviceEngine` a single bounded, properly reaped `/usr/bin/log stream` subprocess with raw-byte line framing, EOF cleanup, exponential backoff, and clean shutdown on app termination.
