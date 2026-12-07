#!/bin/bash
# Seek test: play stream N (line in stream-ids.txt), seek inside it twice.
W=~/Work/2026-12-06-nativerate-fixbench
for n in 8 1; do id=$(sed -n ${n}p $W/tools/stream-ids.txt)
  osascript -e "tell application \"Music\" to play (first track of library playlist 1 whose persistent ID is \"$id\")"; echo "$(date +%T) play line $n"; sleep 15
  for p in 60 120; do osascript -e "tell application \"Music\" to set player position to $p"; echo "$(date +%T) seek $p"; sleep 12; done
done
osascript -e 'tell application "Music" to pause'
