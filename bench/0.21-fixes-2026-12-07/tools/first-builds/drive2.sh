#!/bin/bash
# Music driver for the Nativerate fix bench (bad75e7) (2026-12-06). Never stops Music during a switch.
# usage: drive2.sh P|A|C1|C2|R    Timestamps on stdout; the engine log is read afterwards.
set -uo pipefail
W2=~/Work/2026-12-06-nativerate-0.20.2-bench; SIG=$W2/sig2; OLD=~/Work/2026-12-06-nativerate-bench/rig/signals
LOG=~/Library/Logs/Nativerate-ExclusiveMode.log
ts() { python3 -c 'import datetime;print(datetime.datetime.now().strftime("%H:%M:%S.%f")[:12])'; }
play_file() { # the file reference is built outside the tell block (the in-tell form errors -1728 on 27.2.1)
  osascript -e "set f to POSIX file \"$1\"" -e 'tell application "Music" to play f' >/dev/null 2>&1
  echo "$(ts) play $(basename "$1") rc=$?"
}
cur() { osascript -e 'tell application "Music" to try
return (player state as string) & "|" & (name of current track) & "|" & (player position as string)
on error
return (player state as string) & "||"
end try' 2>/dev/null; }
wait_end() { # seen playing, then off it for 4 s in a row (Nativerate pauses Music mid-switch). args: name timeout
  local name=$1 t0=$SECONDS seen=0 off=0 c
  while [ $((SECONDS - t0)) -lt "$2" ]; do
    c=$(cur)
    if [[ "$c" == "playing|$name|"* ]]; then seen=1; off=0
    elif [ $seen = 1 ]; then off=$((off + 1)); [ $off -ge 8 ] && { echo "$(ts) left $name after $((SECONDS - t0)) s ($c)"; return 0; }
    fi
    sleep 0.5
  done
  echo "$(ts) TIMEOUT on $name (seen playing: $seen; $(cur))"; return 1
}
wait_switch_done() { # until the engine logs a new "switch N done" or "stays paused"; timeout s
  local n0; n0=$(grep -c "done .* after the request\|stays paused" "$LOG"); local t0=$SECONDS
  while [ $((SECONDS - t0)) -lt "$1" ]; do
    [ "$(grep -c "done .* after the request\|stays paused" "$LOG")" -gt "$n0" ] && return 0; sleep 0.3
  done; return 1
}
dac_rate() { $W2/formats "MT 48" | awk '{for(i=1;i<=NF;i++) if($i=="current:") {print $(i+1); exit}}'; }
playlist() { # name files... ; imports the files in one add, then builds the playlist in order and checks its count
  local p=$1; shift
  osascript - "$p" "$@" <<'APPLESCRIPT'
on run argv
  set pname to item 1 of argv
  set refs to {}
  repeat with i from 2 to count of argv
    set end of refs to (POSIX file (item i of argv)) as alias
  end repeat
  tell application "Music"
    set imported to add refs
    delay 2
    set p to make new user playlist with properties {name:pname}
    repeat with i from 2 to count of argv
      set fp to item i of argv
      set nm to text 1 thru -5 of (do shell script "basename " & quoted form of fp)
      set t to (first track of library playlist 1 whose name is nm)
      duplicate t to p
    end repeat
    set n to count of tracks of p
    if n is not (count of argv) - 1 then error "playlist has " & n & " tracks, want " & ((count of argv) - 1)
    play p
    return n
  end tell
end run
APPLESCRIPT
  echo "$(ts) playlist '$p' started rc=$?"
}
probe() { echo "$(ts) probe: $(cur) DAC $(dac_rate)"; }
case "${1:-}" in
P) # natural boundaries, continuous content, 10 rate changes + 5 same-rate (run with the debug recorder on)
  ORDER="44100_16_a 44100_16_b 96000_24_a 96000_24_b 48000_24_a 48000_24_b 192000_24_a 88200_24_a 88200_24_b 44100_16_c 176400_24_a 48000_24_c 44100_16_d 96000_24_c 96000_24_d 44100_24_a"
  args=(); for f in $ORDER; do args+=("$SIG/u_$f.wav"); done
  playlist "Nativerate Bench fix P $(date +%H%M%S)" "${args[@]}"
  for f in $ORDER; do wait_end "u_$f" 60; done; probe ;;
A) # one play per file, each to the end
  for f in 44100_16 96000_24 48000_16 192000_24 88200_16 176400_24 44100_24 192000_16 48000_24 96000_16 176400_16 88200_24; do
    play_file "$OLD/ref_$f.wav"; wait_end "ref_$f" 45; echo "$(ts) DAC after: $(dac_rate)"; sleep 2
  done ;;
C1) # #111: burst while engaged. Settle on a 44.1k track, then 5 plays ${GAP:-0.6} s apart; the last must win
  play_file "$SIG/u_44100_16_a.wav"; sleep 9; probe
  for f in 96000_24_a 48000_24_a 192000_24_a 44100_24_a 176400_24_a; do play_file "$SIG/u_$f.wav"; sleep "${GAP:-0.6}"; done
  sleep 1; probe; wait_end u_176400_24_a 60; echo "$(ts) DAC after burst: $(dac_rate) (want 176400)" ;;
C1b) # #111 variant: the burst lands on a track at the rate the DAC already had before the burst
  play_file "$SIG/u_48000_24_b.wav"; sleep 9; probe
  for f in 96000_24_b 192000_24_a 88200_24_a 48000_24_c; do play_file "$SIG/u_$f.wav"; sleep "${GAP:-0.6}"; done
  sleep 1; probe; wait_end u_48000_24_c 60; echo "$(ts) DAC after burst: $(dac_rate) (want 48000)" ;;
C2) # #112: burst while stepped aside. Pause, wait 75 s for the idle release, then burst
  play_file "$SIG/u_48000_24_a.wav"; sleep 6; osascript -e 'tell application "Music" to pause'; echo "$(ts) paused; waiting 75 s"
  sleep 75; grep -n "stepp\|releas" "$LOG" | tail -2 | cut -c1-160
  for f in 96000_24_c 44100_16_b 192000_24_a 88200_24_b; do play_file "$SIG/u_$f.wav"; sleep "${GAP:-0.6}"; done
  sleep 1; probe; wait_end u_88200_24_b 60; echo "$(ts) DAC after: $(dac_rate) (want 88200)" ;;
R) # take-back of the same track: pause mid-track past the idle release, play again; it must continue, not restart
  play_file "$SIG/u_96000_24_d.wav"; sleep 7; probe; osascript -e 'tell application "Music" to pause'; probe
  echo "$(ts) paused; waiting 75 s"; sleep 75; grep -n "stepp\|releas" "$LOG" | tail -2 | cut -c1-160
  osascript -e 'tell application "Music" to play'; echo "$(ts) play (resume)"; wait_switch_done 20; sleep 1; probe; sleep 2; probe ;;
*) echo "usage: $0 P|A|C1|C1b|C2|R"; exit 2 ;;
esac
