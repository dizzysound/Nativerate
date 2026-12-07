#!/bin/bash
# On the pastor Mac: control run with Nativerate quit, then Standard mode, then back to Exclusive Mode.
cd ~/Work/2026-12-07-nativerate-pastor-bench
ID=com.dizzysound.Nativerate
quit() {
  cp ~/Library/Logs/Nativerate-ExclusiveMode.log "engine-$1.log"
  osascript -e 'with timeout of 20 seconds' -e "tell application id \"$ID\" to quit" -e 'end timeout'
  for i in $(seq 20); do pgrep -x Nativerate >/dev/null || return 0; sleep 1; done
  echo "FAILED to quit Nativerate"; exit 1
}
restore() { # always leave the app running in Exclusive Mode, as it was found
  if pgrep -x Nativerate >/dev/null; then quit before-restore; fi
  defaults write $ID PreferRendererEngine -bool YES
  open -a /Applications/Nativerate.app; sleep 15
  echo "restored: PreferRendererEngine=$(defaults read $ID PreferRendererEngine) pid=$(pgrep -x Nativerate)"
  ./rates
}
trap restore EXIT
quit before-control
echo "=== CONTROL: Nativerate quit"; ./rates
caffeinate -i python3 bench.py burst_mixed
defaults write $ID PreferRendererEngine -bool NO
open -a /Applications/Nativerate.app; sleep 15
echo "=== STANDARD mode, pid $(pgrep -x Nativerate), PreferRendererEngine=$(defaults read $ID PreferRendererEngine)"; ./rates
caffeinate -i python3 bench.py std_local streams cleanup
