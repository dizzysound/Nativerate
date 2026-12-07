#!/bin/bash
# Full re-bench of the dev build; the engine log is copied after each stage.
F=~/Work/2026-12-06-nativerate-fixes/data/fix6; T=~/Work/2026-12-06-nativerate-fixbench/tools; L=~/Library/Logs
snap() { cp $L/Nativerate-ExclusiveMode.log $F/engine-$1.log; for n in 1 2; do [ $L/Nativerate-ExclusiveMode.$n.log -nt $F/bench.sh ] && cp $L/Nativerate-ExclusiveMode.$n.log $F/engine-$1.$n.log; done; echo "$(date +%T) stage $1 done"; }
bash $T/driveSeek.sh > $F/driveSeek.txt 2>&1; snap seek
bash $T/driveS.sh   > $F/driveS.txt 2>&1; snap streams
bash $T/drive2.sh P > $F/driveP.txt 2>&1; snap P
bash $T/drive2.sh R > $F/driveR.txt 2>&1; snap R
osascript -e 'tell application "Music" to pause'; echo BENCH DONE
