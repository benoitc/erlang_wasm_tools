#!/bin/zsh -l
# Compares two erlang_wasm releases on the same machine and in the same hour:
# the snapshot probe for each calculator, the two builds one after the other,
# three times. Build wasm_tools on the older release in ~/wasm_tools_bench/repo017
# (here 0.17.0, main before the move to 0.18.1) and on the newer one in
# ~/wasm_tools_bench/repo. Each run waits until no Erlang node has run for 30 s
# (beam.smp, or an escript, which shows under its own name) and keeps the
# probe's output and the load averages in raw/ab_<component>_<017|018>_<run>.txt.
# Name the components to compare (`versions.sh rust tinygo-nosched`); the
# default is go, js, py and tinygo. rust is the repository's calculator fixture,
# the others the calculators in ~/wasm_tools_bench/probes.
cd ~/wasm_tools_bench
quiet() {
  local calm=0 waited=0
  while (( calm < 6 )); do
    if pgrep -f 'beam.smp|-progname erl' >/dev/null; then calm=0; else calm=$((calm + 1)); fi
    sleep 5; waited=$((waited + 5))
    (( waited > 3600 )) && { echo "gave up waiting for a quiet machine"; exit 1; }
  done
}
(( $# )) || set -- go js py tinygo
for i in 1 2 3; do
  for c in "$@"; do
    for v in 017 018; do
      d=repo; [[ $v == 017 ]] && d=repo017
      wasm=../probes/calculator-$c.component.wasm
      [[ $c == rust ]] && wasm=test/fixtures/component/calculator.component.wasm
      out=raw/ab_${c}_${v}_$i.txt
      quiet
      echo "== start load $(sysctl -n vm.loadavg)" > $out
      (cd $d && erl -noshell -pa _build/test/lib/*/ebin -pa ../probes -run probe_snapshot run $wasm) >> $out 2>&1
      echo "== end load $(sysctl -n vm.loadavg); other erlang now: $(pgrep -f 'beam.smp|-progname erl' | wc -l)" >> $out
    done
  done
done
echo done
