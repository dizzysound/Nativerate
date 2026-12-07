#!/bin/bash
F=~/Work/2026-12-06-nativerate-fixes/data/torture; T=~/Work/2026-12-06-nativerate-fixbench/tools
for s in C1 C1b C2 A; do bash $T/drive2.sh $s > $F/drive$s.txt 2>&1; cp ~/Library/Logs/Nativerate-ExclusiveMode.log $F/engine-$s.log; echo "$s done"; done
osascript -e 'tell application "Music" to pause'; echo STAGE1 DONE
