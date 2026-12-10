# Measurements

This directory keeps what you need to check the figures of
`docs/benchmarks.md` and of the toolchain rows of `docs/features.md`, or to
take them again: the scripts that are not in the test suites, and the raw
output of each run. You need it when you review a speed claim or measure after
a change; to use wasm_tools you do not.

## What is here

| path | what |
| --- | --- |
| `results/<date>-<machine>/` | the raw output of each run: what ran, its output, and the load averages (1, 5 and 15 minutes) at its start and end |
| `scripts/measure.sh` | runs one measurement from the repository and keeps its output, with the load averages, in `results` |
| `scripts/toolchains.sh` | the toolchain rows, one run at a time, each after the machine has been quiet for 30 s |
| `scripts/snapshots.sh`, `scripts/probe_snapshot.erl` | a call with and without `snapshot => true`, for each toolchain's calculator, three times; the two loads side by side and warmed up, since the first 200 or so calls after a load cost more |
| `scripts/versions.sh` | the same probe on two erlang_wasm releases, one after the other on one machine, to tell a change of release from a change of machine |
| `scripts/benchmarks.sh` | everything `docs/benchmarks.md` reports, one run at a time, each after the machine has been quiet for 30 s: the bench group three times, `heapfloor.erl` twice, `floortp.erl` once |
| `scripts/heapfloor.erl`, `scripts/floortp.erl` | the heap floor tables |
| `results/2026-12-08-mini01/onecopy_*` | a call that copies its tool once against twice: `probe_snapshot.erl` for Go and JavaScript, `probe_calls.erl`, from two checkouts side by side |
| `results/2026-12-08-mini01/v022_*` | the same probes on erlang_wasm 0.21.0 (`repo`) and 0.22.0 (`repo022`), alternating, three runs; the machine was busier (5-minute load 2.5 to 4, from outside Erlang) |
| `results/2026-12-10-mini01/` | erlang_wasm 0.22.0 (`repo`) against 0.23.0 (`repo023`), alternating: the same probes three times (`v023_*`), then the JavaScript snapshot probe five times (`js023_*`), as two of the first three JavaScript runs on 0.23.0 were slow |
| `scripts/probe_registry.erl` | a call made directly and through a registry, alternating; `results/2026-12-10-mini01/reg_*` runs it on `main` and on `main` without the change that copies a call's tool once |
| `scripts/probe_calls.erl`, `scripts/probe_heap.erl` | a call through wasm_tools, and the same call with erlang_wasm alone in a fresh process at three heap floors: run from checkouts of several releases, they tell a change of wasm_tools from one of erlang_wasm |
| `scripts/probe_tc.erl`, `scripts/probe_rust.erl`, `scripts/probe_fetch3.erl`, `scripts/probe_config.erl` | the toolchain rows: load, first call, and the calls after it; `probe_config` for a component that reads `wasi:config/store`, called with no `http` grant so its request is refused |

The suite tables come from `test/wasm_tools_bench_SUITE.erl`.

## Take them again

1. Use a machine where nothing else runs, and note its chip, cores, memory, OS,
   OTP release and erlang_wasm version.
2. Build the test profile once, so that nothing is fetched or compiled while
   you measure: `rebar3 as test compile`.
3. Compile the scripts into a directory next to the repository, for example
   `erlc -o ../probes bench/scripts/*.erl`, and put there the components the
   toolchain rows use: the Python, JavaScript, TinyGo and Go calculators,
   built as `docs/features.md` says, and Wassette's `fetch_rs.wasm`,
   `get-weather-js.wasm` and `github-js.wasm`, pulled from `ghcr.io/microsoft`
   and checked against their manifest's digest. `measure.sh` and
   `toolchains.sh` expect the repository in `~/wasm_tools_bench/repo` and the
   scripts in `~/wasm_tools_bench/probes`; change those paths for yours.
4. Run one measurement at a time, through `measure.sh`, and run it again when
   the 5-minute load average is 8 or more at its start or end:

   ```sh
   bench/scripts/measure.sh bench1 zsh -lc "rebar3 ct --suite=test/wasm_tools_bench_SUITE --group=bench"
   ```

5. Run the suite three times, to know the spread between runs, and copy the
   tables into `docs/benchmarks.md`.
