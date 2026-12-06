## Summary
Integer Mode picks the DAC depth from Music's **decoder log line** only (`setWantBits(bits…)` in `decide`, `setWantBits(logBits…)` on resume). On macOS 27.2.1 Music logged **no decoder line for any local WAV file** in this bench (40+ track starts, all "no decoder line at it yet"). On the new-track path `wantBits` therefore stays nil and Integer Mode never engages, even though the engine knows the depth from the file header (`fileStats.sourceBits`) and from the samples ("source depth from the samples: 24 bit").

**Traced, not reproduced on hardware.** The bench DAC (Neumann MT 48) offers only 32-bit integer formats, so its output format would be 32-bit either way.

## Evidence
- Integer Mode on (`RendererIntegerMode = 1`). 40+ new-track decisions for 16- and 24-bit WAVs logged no `Integer Mode:` line, and `setWantBits` logs on every change.
- The resume (take-back) path *did* log `Integer Mode: 24-bit asked for, but the DAC has no 24-bit integer format; current format` for the same kind of file. There `resume: … at 176400 Hz (file header)` supplied the depth. So the two paths disagree.
- `scripts/loopback/README.md` says Nativerate logs "no 16-bit integer format" in this case; that line never appears.

## Expected
On the new-track path, fall back to the file header's depth (as the resume path does), or to the sample-grid verdict once it's known. Then Integer Mode works for local files when Music logs no decoder line. Needs a DAC with 16/24-bit integer formats to verify (Babyface Pro, DragonFly).

## Environment
Nativerate 0.20 (15), macOS 27.2.1, Neumann MT 48. Unchanged in 0.20.1.
