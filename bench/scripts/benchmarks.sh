#!/bin/zsh -l
# Runs what docs/benchmarks.md reports, one measurement at a time: the bench
# group three times, the heap floor of data_transform twice, and the heap floor
# under concurrent callers once. Before each, waits until no other Erlang node
# has run for 30 seconds (two hours at most); an escript's node shows under the
# script's name, not beam.smp, so its `-progname erl' is matched too.
cd ~/wasm_tools_bench
quiet() {
  local calm=0 waited=0
  while (( calm < 6 )); do
    if pgrep -f 'beam.smp|-progname erl' >/dev/null; then calm=0; else calm=$((calm + 1)); fi
    sleep 5; waited=$((waited + 5))
    (( waited > 7200 )) && { echo "gave up waiting for a quiet machine"; exit 1; }
  done
}
E="erl -noshell -pa _build/test/lib/*/ebin -pa ../probes"
for i in 1 2 3; do
  quiet; ./measure.sh bench$i zsh -lc "rebar3 ct --suite=test/wasm_tools_bench_SUITE --group=bench"
done
for i in 1 2; do
  quiet; ./measure.sh heapfloor$i zsh -lc "$E -s heapfloor run -s init stop"
done
quiet; ./measure.sh floortp1 zsh -lc "$E -s floortp run -s init stop"
echo done
