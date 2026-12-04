#!/bin/zsh -l
# Runs the snapshot measurements three times (or the runs named, as in
# `snapshots.sh 2 3`), one at a time; before each, waits until no other Erlang
# node has run for 30 seconds (an hour at most). An escript's node shows under
# the script's name, not beam.smp, so its `-progname erl' is matched too.
cd ~/wasm_tools_bench
quiet() {
  local calm=0 waited=0
  while (( calm < 6 )); do
    if pgrep -f 'beam.smp|-progname erl' >/dev/null; then calm=0; else calm=$((calm + 1)); fi
    sleep 5; waited=$((waited + 5))
    (( waited > 3600 )) && { echo "gave up waiting for a quiet machine"; exit 1; }
  done
}
E="erl -noshell -pa _build/test/lib/*/ebin -pa ../probes"
(( $# )) || set -- 1 2 3
for i in "$@"; do
  quiet; ./measure.sh snap_rust$i zsh -lc "$E -run probe_snapshot run test/fixtures/component/calculator.component.wasm"
  quiet; ./measure.sh snap_tinygo$i zsh -lc "$E -run probe_snapshot run ../probes/calculator-tinygo.component.wasm"
  quiet; ./measure.sh snap_tinygo_nosched$i zsh -lc "$E -run probe_snapshot run ../probes/calculator-tinygo-nosched.component.wasm"
  quiet; ./measure.sh snap_go$i zsh -lc "$E -run probe_snapshot run ../probes/calculator-go.component.wasm"
  quiet; ./measure.sh snap_js$i zsh -lc "$E -run probe_snapshot run ../probes/calculator-js.component.wasm"
  quiet; ./measure.sh snap_py$i zsh -lc "$E -run probe_snapshot run ../probes/calculator-py.component.wasm"
done
echo done
