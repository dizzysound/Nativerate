#!/bin/bash
# usage: sample2.sh seconds out.csv name=pid ...
dur=$1; out=$2; shift 2; end=$((SECONDS+dur)); echo "t,proc,pid,cpu,rss_kb,threads,fds" > "$out"
while [ $SECONDS -lt $end ]; do
  for np in "$@"; do n=${np%%=*}; p=${np#*=}; ps -p $p >/dev/null || { echo "$(date +%T),$n,$p,GONE,,," >> "$out"; continue; }
    read cpu rss < <(ps -o %cpu=,rss= -p $p); th=$(ps -M -p $p | tail -n +2 | wc -l | tr -d ' '); fd=$(lsof -p $p 2>/dev/null | wc -l | tr -d ' ')
    echo "$(date +%T),$n,$p,$cpu,$rss,$th,$fd" >> "$out"; done; sleep 5; done
