#!/bin/zsh -l
# measure.sh NAME CMD...: runs CMD from the repository, alone, and keeps its
# output in raw/NAME.txt between two lines that give the load averages
# (1, 5 and 15 minutes) at the start and at the end.
name=$1; shift
raw=~/wasm_tools_bench/raw; mkdir -p $raw; out=$raw/$name.txt
cd ~/wasm_tools_bench/repo
l0=$(sysctl -n vm.loadavg)
echo "== $name: start $(date "+%Y-%m-%d %H:%M:%S"), load averages $l0" > $out
"$@" >> $out 2>&1
rc=$?
if [[ $name == bench* ]]; then
  run=$(ls -td _build/test/logs/ct_run.* | head -1)
  for f in $run/*/run.*/wasm_tools_bench_suite.*.html; do
    sed -e "s/<[^>]*>//g" -e "s/&gt;/>/g" -e "s/&lt;/</g" -e "s/&amp;/\\&/g" $f | grep -E "^(###|\\||median)" >> $out
  done
fi
l1=$(sysctl -n vm.loadavg)
echo "== $name: end $(date "+%Y-%m-%d %H:%M:%S"), exit $rc, load averages $l1" >> $out
echo "$name: exit $rc; load at start $l0, at end $l1"
