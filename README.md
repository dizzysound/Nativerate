<p align="center"><img src="Nativerate/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x-256.png" width="128" height="128" alt="Nativerate icon"></p>

# Nativerate

[![Support me on Ko-fi](https://img.shields.io/badge/Ko--fi-Support%20me-FF5E5B?logo=kofi&logoColor=white)](https://ko-fi.com/gillespielabs)
Nativerate is free. If it helps you, you can [support its development on Ko-fi](https://ko-fi.com/gillespielabs).

[![Build](https://github.com/dizzysound/Nativerate/actions/workflows/build.yml/badge.svg)](https://github.com/dizzysound/Nativerate/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/dizzysound/Nativerate)](https://github.com/dizzysound/Nativerate/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/dizzysound/Nativerate/total)](https://github.com/dizzysound/Nativerate/releases)
[![License: GPL-3.0](https://img.shields.io/github/license/dizzysound/Nativerate)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS-lightgrey)
[![Stars](https://img.shields.io/github/stars/dizzysound/Nativerate)](https://github.com/dizzysound/Nativerate/stargazers)
![Last tested on macOS 27.2.1](https://img.shields.io/badge/last%20tested%20on-macOS%2027.2.1-blue)

Nativerate plays Apple Music **bit-perfect on your DAC at each track's native sample rate**. In
Exclusive Mode nothing is resampled and tracks don't start at the wrong rate (see
[Known issues](#known-issues) for the exception). It lives in the menu bar.

It started as a fork of [vincentneo/LosslessSwitcher](https://github.com/vincentneo/LosslessSwitcher)
and has grown into a separate app. It keeps upstream's sample-rate switching and adds Exclusive Mode.

<p align="center"><img src="docs/signal-path.svg" width="900" alt="Apple Music on its own: the macOS mixer resamples a 96 kHz track to the device rate and mixes in alerts, so the DAC plays it at 48 kHz. With Nativerate Exclusive Mode: Music plays into the Nativerate device, the engine passes the samples unchanged, and the DAC plays at 96 kHz; other apps and alerts go to the built-in speakers."></p>

Nativerate has two modes:

- **Switching** (upstream's approach, on by default): read Music's logs for the playing track's
  sample rate and set your output device to match. **Settings > Advanced > Run script on rate change**
  runs a shell script of yours after each rate change, with the rate in Hz (and the bit depth, when
  known) as arguments.
- **Exclusive Mode** (off by default): take over the output path, described next.

## How it differs from other tools

Three kinds of tool deal with sample rates on a Mac:

- **A rate switcher** (for example [LosslessSwitcher](https://github.com/vincentneo/LosslessSwitcher))
  reads Music's logs and sets the DAC's nominal sample rate to match the track. It works with Apple
  Music streams. It does not take the DAC for itself and does not touch the macOS mixer.
- **A bit-perfect player** (for example Fidelia) has an exclusive mode and a bit-perfect mode. Fidelia
  does not stream Apple Music; it only syncs Music's local library and playlists.
- **Nativerate** works with Apple Music streams. Music plays into a virtual device. The engine
  passes the samples to the DAC as Music delivers them, with the DAC hogged and in integer format
  when it has one, at the track's native rate. At a rate change it pauses Music, switches the DAC
  and rewinds, so a track does not start at the wrong rate.

**How to check it yourself.** Open **Setup & bit-perfect check…** in the menu: its **Bit-perfect
now** section says whether your current path is bit-perfect and, if not, why. For a test at the
digital output, run [`scripts/loopback`](scripts/loopback/README.md) (results under
[Exclusive Mode](#exclusive-mode)).

## What extra processing can change

Without Exclusive Mode, Music's audio goes through the macOS mixer, and Music's own settings can
change it first. Each step below can change the signal. Whether you hear a change depends on the
step, the track, your DAC and your ears; a good resampler keeps its side effects very small.
Bit-perfect playback removes the question: the DAC gets the samples in the file.

| Step | What it can change | In Exclusive Mode |
|---|---|---|
| **Resampling** to the device rate (macOS mixer) | **Frequency:** the filter removes content above the new rate's limit (above 24 kHz at 48 kHz) when it downsamples, and can roll off the top of the band. **Transients and phase:** depending on the filter, it can ring around sharp attacks; a linear-phase filter rings before them, a minimum-phase filter shifts phase near the top of the band. **Level:** a loud master can peak above full scale after resampling and clip on an integer DAC. | The DAC runs at the track's rate when it supports that rate and your **Highest rate** setting allows it, so nothing is resampled. Otherwise the DAC runs at another rate it allows and the audio is resampled. |
| **Mixing** other apps and alerts into the stream | Other sounds are summed into the music. | Normally other apps and alerts play on another device. With no other output device, other apps are muted. With an older Exclusive Mode driver, other apps still mix into Music. |
| **Software volume** (Music's volume below 100) | **Dynamic range:** the quietest detail moves closer to the DAC's noise floor, and rounding to the DAC's bit depth adds error or dither noise. | On a DAC with its own volume control, volume keys drive it. On a DAC without one, the level stays at full unless you turn on **Software volume**, which scales the samples. Bit-perfect now flags Music's volume. |
| **Sound Check** (Music) | Changes each track's level (a gain; dynamics within the track stay). | Flagged; stations apply it anyway (see **Sound Check** below). |
| **EQ, Sound Enhancer** (Music) | **Frequency and phase:** EQ changes the tonal balance and the phase of the bands it touches. **Spatial cues:** Apple says Sound Enhancer widens the stereo image by adjusting bass and treble. | Sound Enhancer is flagged. Music doesn't expose EQ, so the check asks you to confirm it's off. |
| **Crossfade, AutoMix** (Music) | Blends the end of one track into the next, with level changes. | Flagged: Music's settings show whether AutoMix or Crossfade is on. The check also reminds you to confirm Crossfade is off. |
| **Dolby Atmos** (Music) | **Spatial cues:** Music can play the Atmos mix instead of the stereo master; on stereo outputs, Apple's renderer renders it to stereo. | Flagged for Apple Music streams when the Dolby Atmos setting is not Off. |

This does not mean bit-perfect playback sounds better to everyone. It means the DAC gets exactly
what is in the file. **Bit-perfect now** reports the known changes it can detect and lists what
you must check yourself; it can't prove the samples are identical. The loopback test does that:
it records the DAC's digital output and compares every sample with the test file.

## Exclusive Mode

Turn it on with "Exclusive Mode" in the menu. With it on:

- Music plays to a virtual output device, "Nativerate" (a HAL plug-in, `HALPlugin/`). The
  engine reads it and plays the audio **unchanged** to your DAC (the Output device, or your
  default output), with the DAC hogged and in its non-mixable integer format when it has one. The
  virtual device's clock follows the DAC's, so nothing is resampled.
- At a sample-rate change it catches the end of the old track, pauses Music, switches the DAC,
  rewinds and plays, so no track starts at the wrong rate. Local files and Apple Music streams both
  work. Same-rate and gapless changes pass through untouched. A skip, or a seek well into the new
  track, made while a switch holds Music paused is kept. A late line in Music's log in mid-track
  changes only the label in the menu and never interrupts the audio; a rate correction in a track's
  first seconds still pauses briefly.
- If the DAC doesn't offer a track's rate, Nativerate uses the nearest rate it has (or, with
  **Settings > Prefer closest sample rate multiple**, a multiple or divisor of it first). Above
  **Settings > Highest rate**, it uses the highest allowed rate in the same family (44.1 or 48 kHz),
  else the highest allowed rate; if the DAC has no rate at or below the cap, the cap is ignored.
  Such a track is resampled, so it isn't bit-perfect.
- Other apps and alert sounds go elsewhere (the Mac's built-in speakers by default, your choice
  under **Other apps and alerts**), so they never mix into the DAC's stream.
- With notifications allowed, if the DAC's rate stays changed or another app takes the DAC
  Nativerate was holding, a notification says so, with a **Restore** button.
- If Nativerate can't take the DAC back after an idle release (another app has exclusive use of it, or
  the sound would go to another output), Music stays paused, with a notification if allowed. Release the
  DAC in the other app, then press Play.
- The volume keys drive the DAC's own volume and mute (4 dB per step on a DAC with decibel controls);
  the audio stays at unity.
- While Music is idle and other apps play on the DAC, the keys set their level: the DAC's own volume, or, on a
  DAC with no volume control, the other apps' level in software. Music still plays at full level on such a
  DAC unless **Software volume** is on.
- **A DAC with no volume control** (many fixed-output DACs and some USB DACs; the keys then change nothing
  and the DAC plays at full level): mute still works, as silence. The first time you lower the volume or
  press mute on such a DAC, Nativerate says so in a notification. To make the keys work, turn on **Settings > Software
  volume** (off by default; the option appears when the last DAC held had fixed output, and a DAC
  with a volume control is never scaled, even if the option was on for a previous DAC): the keys then
  scale the output, 0 to -64 dB in 4 dB
  steps. At 0 dB the output is untouched and bit-perfect; below it the samples are scaled (and dithered
  on an integer DAC), so it is not, and the Bit-perfect now section says so. A 24-bit DAC playing
  16-bit tracks has 8 spare bits, so about -48 dB keeps all of the music's resolution (not with
  Integer Mode on: the output then has the track's depth). Or use the DAC's own knob or your
  amplifier's.
- Optional, off by default: **Settings > Advanced > Integer Mode** (shown only for a DAC with an integer
  format): a lossless track plays in the DAC's integer format of its own depth (16, 24 or 32 bit), so a
  DAC-side bit-perfect test sees the track's depth. With no format of that depth, the widest stays. Keep
  Music's volume at 100 and Sound Check and EQ off, or turn on TPDF dither.
- After 60 s without playback it releases the DAC ("Settings > Release DAC when Music is idle"), so
  other apps can use it, and takes it again when Music plays (about 2 s from play to sound on the
  Babyface Pro).
- Optional, off by default: **Settings > Inter-sample overshoot protection**, a fixed -3.0 dB on
  the output for loud masters that peak above full scale between samples. With it on, the output is
  no longer bit-perfect (the Bit-perfect now section says so).
- A window points out Music settings that defeat clean or bit-perfect playback (AutoMix/Crossfade,
  Sound Check, Lossless Audio off, EQ, volume below 100).

With Exclusive Mode on, the menu shows the rate and the track's bit depth, for example "44.1 kHz /
24 bit". It says "lossy" for a lossy track (AAC or MP3), and "? bit" when the depth isn't known yet,
for example when Music reused a decoder and logged nothing new for the track. A lossless stream
that drops to its lossy version (on a slow network) reads "lossy", and reads lossless again if the
lossless version returns. **Settings > Menu bar shows** picks what the menu bar icon shows: icon
only, icon and status mark, short rate, or rate and depth.

**Setup & bit-perfect check…** opens one window with two sections. **Setup** lists the one-time
items (Exclusive Mode driver, Microphone and Automation permissions, Lossless Audio in Music), each
with a fix button or directions. **Bit-perfect now** checks the current path when you open the
window (and on Refresh), never in the background. The window opens by itself once on a fresh
install. The Dolby Atmos line shows only while an Apple Music subscription stream is the current
track.

**Proven bit-perfect at the digital output.** On macOS 27, we cabled an RME Babyface Pro FS's
optical output back into its optical input and played test files through Music and Nativerate in
Exclusive Mode. Every sample
came back identical: **0 differences in all 12 cases**, 44.1 to 192 kHz, 16 and 24 bit. Run it
yourself with [`scripts/loopback`](scripts/loopback/README.md).

**On macOS 26, Music's samples are not bit-exact to the file before they reach Nativerate.** On macOS
26.6.2 (Music 1.6.6), with every setting that changes samples off, Music's output arrives scaled by
about 0.99999997 (-0.0000003 dB): a 16-bit track lands within 0.006 of a 16-bit step of the file's
values, a 24-bit track within 1.5 steps of a 24-bit one. That is far below audibility, and
Nativerate plays what it receives to the DAC unchanged. The Bit-perfect now section reports such a
track as "16 bit (or 24 bit), but not bit-exact", not as a change in Music's settings. On macOS
27.0.1 (Music 1.7), the same measurement found Music's samples equal to the file's, 16 and 24 bit,
and Nativerate's output equal to them. Both were recorded at the virtual device and compared
against the decoded files. macOS 27 fixes the samples, but Music still does not switch the DAC's
rate or take the DAC for itself.

**Sound Check.** The Music settings window, its notification and the top menu line warn when
Music's Sound Check setting is on. The Bit-perfect now section reports any Sound Check scaling Music
logs for the current track, with its scalar.
- Apple Music stations apply Sound Check even with the setting off, and Nativerate can't switch it
  off. For bit-perfect playback, play albums or playlists. Tested on macOS 27.2.1 (December 2026):
  Discovery Station and an artist station were scaled track by track; New Music Mix and library
  playlists were not. Other stations and mixes were not tested.
- Music writes its Sound Check line only when a track starts, so a change made mid-track shows from
  the next track.

The menu shows the rate and the DAC at the top, then **Exclusive Mode**, **Output device**,
**Other apps and alerts** (with Exclusive Mode on), **Setup & bit-perfect check…**, **Settings**,
**Check for updates…**, **About Nativerate** and **Quit Nativerate**. Nativerate checks GitHub
for a newer release at launch and while it stays open, at most once a day (**Settings > Check for
updates automatically**). When one is available, a dot appears on the menu bar item and the
update is offered at the top of the menu. **Check for updates…** looks at once.

Tested on macOS 26 and 27 with a Neumann MT 48, an RME Babyface Pro, an AudioQuest DragonFly and a
MacBook Pro's speakers.
Using something else? A [hardware report](https://github.com/dizzysound/Nativerate/issues/new?template=hardware_report.yml)
takes a minute and helps the next person with the same DAC.

## Requirements

- macOS 15 or later, with Apple Music's Lossless mode on.
- Switching reads Music's logs through `OSLog`, so the user running Nativerate must be an **admin**.
- The app can't be sandboxed, because of how it reads those logs and talks to Core Audio.
- Use it at your own risk: the authors aren't liable for any loss or damage from using it.

## Try it

Download the latest release from [Releases](https://github.com/dizzysound/Nativerate/releases).
From 0.21.1 it is signed with an Apple Developer ID and notarized by Apple.

With [Homebrew](https://brew.sh):

```bash
brew install --cask dizzysound/tap/nativerate
```

Or by hand:

1. Put `Nativerate.app` (from the `.dmg` or `.zip`) in `/Applications` or `~/Applications` (not an
   iCloud-synced Desktop or Documents folder).
2. Open **Nativerate**. macOS may ask you to confirm that you want to open a downloaded app.
3. Quit the original LosslessSwitcher if it's running. Nativerate has its own bundle id
   (`com.dizzysound.Nativerate`; dev builds use `.dev`), so its settings start fresh and both apps
   can be installed.
4. The **Setup** window opens on first launch (later: **Setup & bit-perfect check…** in the menu,
   a speaker icon in the menu bar). Install the **Exclusive Mode driver** (asks for an administrator
   password; audio restarts for a moment), then turn on **Exclusive Mode** in the menu. Exclusive
   Mode can't be turned on without the driver. In 0.30 and earlier there is no Setup window: use
   **Install Exclusive Mode driver…** in the menu.
5. Allow **Microphone** (the engine reads the virtual device's input to play it to the DAC) and
   **Automation** for Music. macOS keeps these grants across updates.

**Coming from LosslessSwitcher or an earlier fork build?** The driver's device was called
"LosslessSwitcher" before plug-in 1.2.0. Nativerate offers the driver update when Exclusive Mode
starts (also under **Settings > Exclusive Mode driver > Update…**); accept it and the device appears as
"Nativerate" in Sound settings.

To remove it: **Settings > Exclusive Mode driver > Remove…**, then delete the app. The engine log is
`~/Library/Logs/Nativerate-ExclusiveMode.log`.

### Remove the driver by hand

Use this if the app is already deleted, does not start, or cannot remove the driver. The driver is
one bundle, `/Library/Audio/Plug-Ins/HAL/LSOutput.driver`, for every version (also when its device
was still called "LosslessSwitcher" or "LosslessSwitcher Output").

1. Quit Nativerate from its menu if it's running, and keep it closed until step 3. A clean quit
   gives the DAC and the default output back. If Nativerate crashed or was force-quit while
   Exclusive Mode was on, the DAC can stay in a format that other apps cannot play to: open
   Nativerate once (at launch it puts the DAC back in a normal format), then quit it from its menu.
2. In Terminal, delete the driver and restart the macOS audio server (asks for your password; all
   audio stops for a few seconds):

   ```sh
   sudo rm -rf /Library/Audio/Plug-Ins/HAL/LSOutput.driver
   sudo killall coreaudiod
   ```

3. Check that it's gone: `ls /Library/Audio/Plug-Ins/HAL` no longer lists `LSOutput.driver`, and
   **System Settings > Sound > Output** no longer shows a "Nativerate" (or "LosslessSwitcher",
   "LosslessSwitcher Output") device. If the sound now plays on the wrong device, choose your output there.

If the device is still listed after step 2, restart the Mac.

## Build it

Requirements: Xcode 27 (the SwiftUI macros need Xcode, not just the Command
Line Tools). The build is universal; it has only been run on Apple Silicon.

```bash
git clone https://github.com/dizzysound/Nativerate.git
cd Nativerate
./scripts/typecheck/make_xcode_dev_app.sh          # bench build: ~/Desktop/Nativerate-Dev-<commit>.zip
RELEASE=1 ./scripts/typecheck/make_xcode_dev_app.sh  # release build: ~/Desktop/Nativerate-<version>.zip
```

The bench build is ad-hoc signed with the **hardened runtime off**: with it on, library validation
refuses the embedded ad-hoc `MediaRemoteAdapter.framework` at launch. With `RELEASE=1` the script
signs with your Developer ID Application certificate and the hardened runtime if your keychain has
one, and otherwise falls back to ad-hoc. To notarize, and for the full release script, see
[`docs/SIGNING-AND-NOTARIZATION.md`](docs/SIGNING-AND-NOTARIZATION.md) (the Xcode project's team
setting is still upstream's; the scripts override it). The Xcode build runs `HALPlugin/build.sh` to
build the plug-in into the app's Resources; see [`HALPlugin/README.md`](HALPlugin/README.md) for
building, testing and installing it by hand.

## CPU and energy use

Measured on one Mac, so treat these as one data point, not a guarantee.

| Case (10 min each, Music playing "Skyfall") | Samples used | CPU % mean | CPU % max | Energy impact mean | Energy impact max |
| --- | --- | --- | --- | --- | --- |
| Standard Mode | 115 | 0.01 | 0.5 | 0.01 | 0.5 |
| Exclusive Mode (requested) | 115 | 0.00 | 0.2 | 0.00 | 0.2 |

- Setup: Nativerate 0.30, macOS 27.2.1, Apple M5 Pro, on AC power, MT 48 DAC.
- Method: `top -pid <Nativerate pid> -stats cpu,power -l 116 -s 5` (5 s samples). The first sample is dropped because `top` has no previous sample to calculate its interval from. "Energy impact" is top's `POWER` column.
- This covers the Nativerate process only, not `coreaudiod` or Music. The Mac was busy with other work during the runs (one-minute load average about 5-10).
- "Exclusive Mode (requested)": the setting was Exclusive Mode; the capture does not show that the exclusive path was active.

## Known issues

- Rare: one heap-corruption crash in about 45 switches on the MT 48, not reproduced under
  AddressSanitizer.
- While the engine holds the DAC, choosing that DAC in the macOS Sound menu makes Control Center
  hang until the engine lets go. Use the app's **Output device** instead.
- Exclusive Mode plays 0.35-0.75 s behind Music (Settings > Switch margin, 0.5 s by default); video
  stays in sync because the driver reports it.
- Music's AutoMix blends tracks, so a clean switch isn't possible; turn it off.
- Rare: Music logs a stream's format more than 3 s after the track starts, and the track then plays
  at the wrong rate.
- Rare: right after a skip, a stream can still play at the wrong rate, when Music's catalog rate for
  it is wrong or the format line Music writes for another track is taken as its own.
- The menu can read "lossy" for a fraction of a second when Music logs a stream's lossy format just
  before its lossless one.

## Troubleshooting

- **All audio stops** (on every app and device): quit Nativerate, then restart the macOS audio
  server before you reboot:

  ```sh
  sudo killall coreaudiod
  ```

  macOS starts it again in a few seconds. Reboot only if that does not help.
- **Reporting a problem:** in the menu, open **About Nativerate > Export logs…** and attach the zip.
  It holds the engine logs still on disk (recent runs), every audio device's state (every stream and
  all physical formats each stream supports), the app's and Music's settings, the last 4 hours of
  the system log filtered to Core Audio and Music, and crash reports of Nativerate and the audio
  server from the last 14 days. It lists running processes, your device names and track names, so
  look inside before you post it publicly.

## License and credits

Nativerate is licensed under GPL-3.0 (see `LICENSE`), as is the project it came from. The original
LosslessSwitcher is Copyright Vincent Neo and contributors; see
[upstream](https://github.com/vincentneo/LosslessSwitcher), and consider
[sponsoring its author](https://github.com/sponsors/vincentneo).

## Tested devices and reports

Nativerate's tested-device list is built by its users. If it works for you, or
it doesn't, **open a pull request that edits this section** with a row for your setup, or an issue
if you'd rather not edit the README.

| Mac | macOS | Audio device | Nativerate version | Mode | Result |
|---|---|---|---|---|---|
| Mac with M5 Pro | 26-27 | Neumann MT 48 | pre-release, Sep 2026 | Exclusive | Works; see Known issues |
| Mac with M1 Pro | 26-27 | RME Babyface Pro | pre-release, Sep 2026 | Exclusive | Works |
| MacBook Air (M2) | 26-27 | AudioQuest DragonFly Black | pre-release, Sep 2026 | Exclusive | Works |

## Dependencies

- [Sweep](https://github.com/JohnSundell/Sweep), by @JohnSundell, an easy-to-use Swift `String` scanner.
- [mediaremote-adapter](https://github.com/dizzysound/mediaremote-adapter), for reading what Music is playing
  through MediaRemote.
