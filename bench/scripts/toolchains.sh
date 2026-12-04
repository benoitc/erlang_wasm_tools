#!/bin/zsh -l
# Runs the toolchain measurements one at a time; before each, waits until no
# other Erlang node has run for 30 seconds (an hour at most). An escript's node
# shows under the script's name, not beam.smp, so its `-progname erl' is matched
# too.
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
for i in 1 2; do
  quiet; ./measure.sh tc_py$i zsh -lc "$E -run probe_tc run ../probes/calculator-py.component.wasm"
  quiet; ./measure.sh tc_js$i zsh -lc "$E -run probe_tc run ../probes/calculator-js.component.wasm"
  quiet; ./measure.sh tc_rust$i zsh -lc "$E -s probe_rust run"
  quiet; ./measure.sh tc_fetch$i zsh -lc "$E -run probe_fetch3 run ../probes/fetch_rs.wasm"
  quiet; ./measure.sh tc_tinygo$i zsh -lc "$E -run probe_tc run ../probes/calculator-tinygo.component.wasm"
  quiet; ./measure.sh tc_tinygo_nosched$i zsh -lc "$E -run probe_tc run ../probes/calculator-tinygo-nosched.component.wasm"
  quiet; ./measure.sh tc_go$i zsh -lc "$E -run probe_tc run ../probes/calculator-go.component.wasm"
  quiet; ./measure.sh tc_weather$i zsh -lc "$E -run probe_config run ../probes/get-weather-js.wasm OPENWEATHER_API_KEY get-weather city Paris"
  quiet; ./measure.sh tc_github$i zsh -lc "$E -run probe_config run ../probes/github-js.wasm GITHUB_TOKEN get-repository owner octocat repo hello-world"
done
echo done
