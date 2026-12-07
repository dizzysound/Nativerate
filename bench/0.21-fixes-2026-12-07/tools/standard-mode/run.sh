#!/bin/zsh
# usage: run.sh VERSION RUN  -- Standard mode: play local files at alternating rates, read the DAC rate.
W=${0:A:h}; F=$HOME/Work/2026-12-06-nativerate-0.20.2-bench/formats
dac() { $F "MT 48" | grep -oE "current: [0-9]+" | head -1 | awk '{print $2}' }
"$W/$1/Nativerate Dev.app/Contents/MacOS/Nativerate" > $W/$1-run$2.out 2> $W/$1-run$2.err &
APP=$!
sleep 8
echo "version $1 run $2, DAC at launch $(dac)"
for pair in "Waiting:44100" "Skyfall:96000" "Backwoods Song:44100" "Skyfall:96000" "Waiting:44100" "Skyfall:96000"; do
  n=${pair%%:*}; want=${pair##*:}
  osascript -e "tell application \"Music\" to play (first track of library playlist 1 whose name is \"$n\")"
  sleep 10
  echo "$(date +%T) $n want $want got $(dac)"
done
osascript -e 'tell application "Music" to pause'
osascript -e 'tell application id "com.dizzysound.Nativerate.dev" to quit'; wait $APP
