## Summary
After updating to 0.20.2, Exclusive Mode never started: the engine logged `virtual device not found`, then `setup failed; engine idle until it is turned off`. It stayed idle for 4 minutes, until Exclusive Mode was turned off and on. The device was missing only for a 2 s window: the driver withdraws it on purpose when the previous renderer dies. The new copy looked for it once, inside that window, and never looked again. Traced from the engine and driver logs (1 of 1). Not reproduced on demand in 3 tries.

## Environment
Nativerate 0.20.2 (build 17, commit 0dbed51), driver 1.3.0 (11); Mac17,8 (M5 Pro), macOS 27.2.1; Neumann MT 48. Bench of 2026-12-06.

## Timeline (2026-12-06, CST)
| Time | Source | Event |
|---|---|---|
| 16:10:02.448 | driver | `client 1977 (pid 98282) removed`, the old 0.20 app. It exited without a clean stop: its log has no `engine stopped`, and the new copy logged `recovering the output after an unclean exit` |
| 16:10:03.910 | engine | 0.20.2 log starts. Microphone permission is not determined, so it asks: a new ad-hoc copy |
| 16:10:05.645 | driver | `attached renderer (pid 98282) has had no client for 3 s …`, then `device withdrawn so coreaudiod picks another default output` (`LS_BlinkDevice`, 2 s) |
| 16:10:05.866 | engine | `microphone permission granted`, then `virtual device not found`, then `setup failed; engine idle until it is turned off` |
| 16:10:07.85 | driver | the device is back, with object ID 174 (162 before) |
| 16:14:00 | engine | engine starts normally after Exclusive Mode was toggled |

## Cause (traced from code)
- `setUp()` calls `Self.findDevice()` once. If the device is missing, the engine goes to `waitWhileIdleUntilStop()`.
- The driver's `LS_ScheduleDetachCheckLocked` → `LS_BlinkDevice` withdraws the device 3 s after the attached renderer loses its last client, for 2 s (`kAttached_GraceSec` 3, blink 2 s).
- A copy launched 3.2–5.4 s after the old one died finds no device.
- On a normal relaunch the window is hard to hit. In 3 kill-and-relaunch tries (+1.6, +3.2 and +3.4 s), the app either attached within the 3 s grace, or waited about 5 s before setup while recovering and found the device back.
- The update hit it: the old copy ended without a clean stop, and the new copy's Microphone prompt happened to put setup inside the window. How the old copy ended (force quit, or replaced while running) isn't known.

## Expected
If the virtual device is missing at setup, wait for it. For example, retry `findDevice()` for about 5 s, or listen for `kAudioHardwarePropertyDevices` while idle. A 2 s blink should never leave Exclusive Mode silently off.

## Evidence
`bench/0.20.2-2026-12-06/logs/engine-launch-idle-1610.log` (engine) and `logs/driver-1610-withdraw.txt` (driver `os_log`).
