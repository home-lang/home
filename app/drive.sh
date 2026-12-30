#!/bin/bash
# drive.sh <bun|home>: start the installed Buddy and open its pages.
side=$1; out=$PWD/out-$side; mkdir -p $out; port=47520; base=http://127.0.0.1:$port
A=$PWD/Buddy.app/Contents; export HARNESS_DATA_DIR=$PWD/data HARNESS_PORT=$port HARNESS_DESKTOP_QUIET=1
mkdir -p data; log=~/Library/Logs/Buddy.log
ms(){ perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
t=$(ms); $A/MacOS/Buddy > $out/stdout.log 2>&1 < /dev/null &
for i in $(seq 1 600); do c=$(curl -s -o /dev/null -m 20 -w '%{http_code}' $base/health); [ "$c" != 000 ] && break; sleep 0.1; done
echo "$side: /health $c, $(( $(ms)-t )) ms after start"
server(){ pgrep -f 'bundle/main.js' | tail -1; }
for round in 1 2 3; do [ $SECONDS -gt 200 ] && break; for p in / /threads /tools /inbox /workflows /issues /issues/new /usage /licenses /settings /drivers /projects/recent /threads/search?q=a /outside-agents /search-hosts /browser-profiles /health; do
  f=$out/$(echo "$p" | tr '/?=' '___').$round
  curl -s -m 20 -D $f.head -o $f -w "%{http_code} %{size_download} %{time_total}" $base$p > $f.t & pid=$!
  ( sleep 1.5; kill -0 $pid 2>/dev/null && sample $(server) 2 -file $f.sample >/dev/null 2>&1 ) & w=$!
  wait $pid; echo "$side $round $p $(cat $f.t)"; [ -f $f.sample ] || { kill $w 2>/dev/null; wait $w 2>/dev/null; }
done; echo "$side memory: $(ps -o rss= -p $(server)) KB, cpu $(ps -o time= -p $(server))"; done
sleep 5; echo "$side idle cpu over 10 s:"; a=$(ps -o time= -p $(server)); sleep 10; echo "$a -> $(ps -o time= -p $(server))"
ps -axo pid,ppid,rss,command | grep Buddy.app | grep -v grep | cut -c1-120
cp $log $out/buddy.log; echo "== log"; cut -c1-600 $log | tail -40
for s in $out/*.sample; do [ -f "$s" ] && { echo "== $s"; grep -A30 "Call graph" "$s" | cut -c1-140; }; done
pkill -f Buddy.app; true
