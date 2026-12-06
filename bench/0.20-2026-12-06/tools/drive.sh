#!/bin/bash
# Clean Music driver for the Nativerate 0.20 bench (2026-12-06). Never stops Music during a switch.
# usage: drive.sh A|B|C    output: timestamps on stdout; engine log is read afterwards.
set -uo pipefail
SIG=~/Work/2026-12-06-nativerate-bench/rig/signals
ts() { date +%H:%M:%S; }
state() { osascript -e 'tell application "Music" to player state as string' 2>/dev/null; }
play_file() { # build the file reference outside the tell block (the rig's in-tell form errors -1728)
  osascript -e "set f to POSIX file \"$1\"" -e 'tell application "Music" to play f' >/dev/null 2>&1
  echo "$(ts) play $(basename "$1") rc=$?"
}
cur() { osascript -e 'tell application "Music" to try
return (player state as string) & "|" & (name of current track)
on error
return (player state as string) & "|"
end try' 2>/dev/null; }
wait_end() { # the track must be seen playing, then off it for 4 s in a row: Nativerate pauses Music
  # during a switch, so a short pause is not the end. timeout s
  local name=$1 t0=$SECONDS seen=0 off=0 c
  while [ $((SECONDS - t0)) -lt "$2" ]; do
    c=$(cur)
    if [ "$c" = "playing|$name" ]; then seen=1; off=0
    elif [ $seen = 1 ]; then off=$((off + 1)); [ $off -ge 8 ] && { echo "$(ts) left $name after $((SECONDS - t0)) s ($c)"; return 0; }
    fi
    sleep 0.5
  done
  echo "$(ts) TIMEOUT on $name (seen playing: $seen; $(cur))"; return 1
}
dac_rate() { ~/Work/2026-12-06-nativerate-bench/formats "MT 48" | awk '{for(i=1;i<=NF;i++) if($i=="current:") {print $(i+1); exit}}'; }

case "${1:-}" in
A) # one play per file, each to the end; order alternates rates both ways
  for f in 44100_16 96000_24 48000_16 192000_24 88200_16 176400_24 44100_24 192000_16 48000_24 96000_16 176400_16 88200_24; do
    play_file "$SIG/ref_$f.wav"; wait_end "ref_$f" 45; echo "$(ts) DAC after: $(dac_rate)"; sleep 2
  done ;;
B) # natural boundaries: a playlist, played straight through
  P="Nativerate Bench $(date +%Y-%m-%d-%H%M)"
  ORDER="44100_16 96000_24 96000_16 48000_16 192000_24 88200_16 88200_24 176400_24 44100_24 44100_16"
  args=(); for f in $ORDER; do args+=("$SIG/ref_$f.wav"); done
  osascript - "$P" "${args[@]}" <<'APPLESCRIPT'
on run argv
  set pname to item 1 of argv
  set refs to {}
  repeat with i from 2 to count of argv
    set end of refs to (POSIX file (item i of argv)) as alias
  end repeat
  tell application "Music"
    set p to make new user playlist with properties {name:pname}
    repeat with r in refs
      add r to p
    end repeat
    play p
  end tell
end run
APPLESCRIPT
  echo "$(ts) playlist '$P' started rc=$?"
  for f in $ORDER; do wait_end "ref_$f" 60; done
  echo "$(ts) DAC after: $(dac_rate)" ;;
C) # rapid skips: five plays 0.6 s apart, the last one must win; then a mid-track skip
  for f in 96000_24 44100_16 192000_24 48000_16 176400_24; do play_file "$SIG/ref_$f.wav"; sleep 0.6; done
  wait_end ref_176400_24 60; echo "$(ts) DAC after burst: $(dac_rate) (want 176400)"
  play_file "$SIG/ref_44100_24.wav"; sleep 5; play_file "$SIG/ref_88200_16.wav"
  wait_end ref_88200_16 60; echo "$(ts) DAC after mid-track skip: $(dac_rate) (want 88200)" ;;
D) # natural boundaries with content to the last sample (no silence padding): does the latch catch the end?
  T=~/Work/2026-12-06-nativerate-bench/rig/tails
  P="Nativerate Bench tails $(date +%Y-%m-%d-%H%M)"
  ORDER="tail_44100_16 tail_96000_24 tail_48000_24 tail_44100_16"
  osascript - "$P" "$T/tail_44100_16.wav" "$T/tail_96000_24.wav" "$T/tail_48000_24.wav" "$T/tail_44100_16.wav" <<'APPLESCRIPT'
on run argv
  set pname to item 1 of argv
  set refs to {}
  repeat with i from 2 to count of argv
    set end of refs to (POSIX file (item i of argv)) as alias
  end repeat
  tell application "Music"
    set p to make new user playlist with properties {name:pname}
    repeat with r in refs
      add r to p
    end repeat
    play p
  end tell
end run
APPLESCRIPT
  echo "$(ts) playlist '$P' started rc=$?"
  for f in $ORDER; do wait_end "$f" 40; done
  echo "$(ts) DAC after: $(dac_rate)" ;;
*) echo "usage: $0 A|B|C|D"; exit 2 ;;
esac
