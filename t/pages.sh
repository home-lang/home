#!/bin/bash
# pages.sh <label> <port> <cache: cold|warm> <exe> [args]: time pages of the released app's server on one runtime.
L=$1; P=$2; C=$3; shift 3
D=$RUNNER_TEMP/data-$L
if [ $C = cold ]; then rm -rf "$D"; mkdir -p "$D/database"; gunzip -c t/seed.sqlite.gz > "$D/database/stacks.sqlite"; fi
mkdir -p "$D/storage/framework/stx"; [ -n "$PAGES_FROM" ] && cp -R "$PAGES_FROM/." "$D/storage/framework/stx/"
T=$PWD/t; ids=(1450304136 1433526517 1416748898 1534192231); G=
[ -n "$ALL" ] && G=,/s/1450304136,/s/1433526517,/inbox,/threads,/issues,/pull-requests,/usage,/buddies,/tools?project=1,/settings/about/licenses,/new
for n in $(seq 1 ${TURNS:-6}); do for i in "${ids[@]}"; do G=$G,/s/$i; done; done
cd "$APP"
echo "== $L $C"
BUDDY_DATA_DIR=$D BUDDY_PORT=$P HARNESS_DATA_DIR=$D HARNESS_PORT=$P MAIN=$PWD/packages/server/bundle/main.js PAGES=${G#,} HARNESS_DESKTOP_QUIET=1 CRAFT_BIN=$RUNNER_TEMP/window \
  perl -e 'alarm shift; exec @ARGV' 240 "$@" "$T/ptime.mjs" > "$RUNNER_TEMP/$L-$C.log" 2>&1
grep -a "PAGE" "$RUNNER_TEMP/$L-$C.log" | awk '{ if ($2=="up") print "up",$3; else { n++; t=$(NF-1); m=$NF; if (n==1) f=t; if (n>4) { s+=t; k++; if (t>x) x=t } if ($3!=200) bad++ } } END { print "pages",n,"not200",bad+0,"first",f,"later avg",(k? s/k : 0),"later max",x,"memory",m }'
grep -a "PAGE" "$RUNNER_TEMP/$L-$C.log" | cut -c1-90; ls "$D/storage/framework/stx/page-plans"
grep -a "rror" "$RUNNER_TEMP/$L-$C.log" | head -5 | cut -c1-200; exit 0
