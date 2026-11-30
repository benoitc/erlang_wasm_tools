#!/bin/zsh -l
# Runs the toolchain measurements one at a time; before each, waits until no
# other Erlang node has run for 30 seconds (an hour at most).
cd ~/wasm_tools_bench
quiet() {
  local calm=0 waited=0
  while (( calm < 6 )); do
    if pgrep -f beam.smp >/dev/null; then calm=0; else calm=$((calm + 1)); fi
    sleep 5; waited=$((waited + 5))
    (( waited > 3600 )) && { echo "gave up waiting for a quiet machine"; exit 1; }
  done
}
E="erl -noshell -pa _build/test/lib/*/ebin -pa ../probes"
for i in 1 2; do
  quiet; ./measure.sh tc_py$i zsh -lc "$E -run probe_tc run ../probes/calculator-py.component.wasm"
  quiet; ./measure.sh tc_js$i zsh -lc "$E -run probe_tc run ../probes/calculator-js.component.wasm"
  quiet; ./measure.sh tc_rust$i zsh -lc "$E -s probe_rust run"
  quiet; ./measure.sh tc_fetch$i zsh -lc "$E -run probe_fetch3 run ../probes/fetch_rs.wasm"
done
echo done
