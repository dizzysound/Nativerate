#!/bin/bash
# usage: sample.sh seconds out.csv
end=$((SECONDS+$1)); echo "t,proc,pid,cpu,rss_kb,threads,fds" > "$2"
while [ $SECONDS -lt $end ]; do
  for name in Nativerate coreaudiod MediaRemoteAdapter; do
    pid=$(pgrep -f "$name" | grep -v $$ | head -1); [ -z "$pid" ] && continue
    read cpu rss < <(ps -o %cpu=,rss= -p $pid)
    th=$(ps -M -p $pid 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
    fds=$(lsof -p $pid 2>/dev/null | wc -l | tr -d ' ')
    echo "$(date +%H:%M:%S),$name,$pid,$cpu,$rss,$th,$fds" >> "$2"
  done; sleep 5
done
