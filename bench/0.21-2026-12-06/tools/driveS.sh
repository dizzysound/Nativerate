#!/bin/bash
# Play each Apple Music stream (persistent IDs in stream-ids.txt, same 16 as the 0.20.2 bench) for 25 s.
W=~/Work/2026-12-06-nativerate-0.21-bench
while read -r id; do
  osascript -e "tell application \"Music\" to play (first track of library playlist 1 whose persistent ID is \"$id\")" >/dev/null 2>&1
  echo "$(date +%T) play $id rc=$?"; sleep 25
done < $W/tools/stream-ids.txt
osascript -e 'tell application "Music" to pause'; echo "$(date +%T) paused"
