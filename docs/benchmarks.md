# Benchmarks

This page records what a call costs, measured, so you can judge whether
wasm_tools fits a use and so a change that makes it slower is seen. Each figure
comes from one machine; they are orders of magnitude to compare, not promises.

## Run them

```sh
rebar3 ct --suite=test/wasm_tools_bench_SUITE --group=bench
```

Each case logs a table to its Common Test log (`_build/test/logs/`). The heap
floor tables come from `bench/scripts/heapfloor.erl` and
`bench/scripts/floortp.erl`, and `bench/scripts/benchmarks.sh` runs all of them
as this page's figures were taken. Run one measurement at a time on a quiet
machine, then copy the tables here with the machine, the OTP release and the
erlang_wasm version. `bench/README.md` says how.

## The machine

Apple M5 Pro (a Mac mini), 15 cores (15 schedulers online), 24 GB, macOS
27.0.1, Erlang/OTP 29.1.3 (ERTS 17.1.2), erlang_wasm 0.21.0, interpreter only
(the untrusted limits keep fuel, so the compiled tier is off), with the
runner's default heap floor of 32768 words. Measured 2026-12-08 by
`bench/scripts/benchmarks.sh` and `snapshots.sh`, one run at a time with no
other Erlang node running, and a 5-minute load average between 0.9 and 1.7 at
the start and the end of each run. The raw output of every run is in
`bench/results/2026-12-08-mini01/`.

Each timing is the median and the 99th percentile of 2000 calls (100 for
inspect, 20 for load), in microseconds. The suite ran three times; a range gives
the lowest and the highest of the three. A value in parentheses is the previous
measurement, on the same machine with erlang_wasm 0.18.1 on 2026-12-04
(`bench/results/2026-12-04-mini01/bench_32k_*`), given where the new one moved
past the spread between runs: the two ranges are further apart than the new
one is wide. Everything else stayed within it.

Since erlang_wasm 0.19.0 a new process no longer prepares again the functions
of a module of 256 or fewer, which a call's runner, a new process every time,
did on every call. Most calls take half the time they did, or less.

## Inspect and load

| what | median (us) | p99 (us) |
| --- | --- | --- |
| inspect calculator (13 KB) | 114.4 to 116.1 | 131.5 to 145.2 |
| load and unload calculator | 2286.0 to 7768.9 | 44547.3 to 47981.5 |
| inspect data_transform (49 KB) | 183.0 to 276.9 | 258.2 to 478.0 |
| load and unload data_transform | 14687.3 to 14922.5 (12245.5 to 12338.0) | 16320.9 to 17328.3 (13329.7 to 14949.1) |
| inspect http_client (85 KB) | 561.4 to 580.5 | 734.7 to 776.8 |
| load and unload http_client | 12832.7 to 12963.5 | 13666.0 to 14238.1 |

- Load decodes, checks and compiles the component's core modules once; after
  that every call reuses them. Since erlang_wasm 0.19.0 it also prepares the
  functions of each small module once, which erlang_wasm says makes a cold
  load a little slower; loading `data_transform` took about 2.5 ms more here.
- erlang_wasm loads at most 50 modules a second on a node
  (`max_module_loads_per_second`). Past it a load answers
  `#{class := overloaded, kind := load_rate_exceeded}` for the rest of that
  second, so the loads above are spaced out. Load components at start, not per
  request.

## Call latency

| what | median (us) | p99 (us) |
| --- | --- | --- |
| calculator add: direct_inline | 96.0 to 96.6 | 167.3 to 170.9 (147.3 to 150.3) |
| calculator add: direct_spawned | 104.2 to 105.0 (239.8 to 241.0) | 125.8 to 126.8 (276.5 to 280.8) |
| calculator add: wasm_tools:call/3 | 97.9 to 98.1 (188.9 to 190.0) | 126.1 to 128.0 (214.2 to 222.5) |
| calculator add: through a registry | 101.9 to 103.3 (191.4 to 191.8) | 131.0 to 133.6 (217.3 to 220.1) |
| data_transform normalize: direct_inline | 242.3 to 242.8 (373.9 to 376.1) | 403.0 to 404.9 (584.4 to 626.0) |
| data_transform normalize: wasm_tools:call/3 | 187.2 to 188.2 (659.0 to 665.4) | 214.0 to 217.9 (719.1 to 787.0) |

- `direct_inline` is erlang_wasm alone in the calling process: instantiate,
  call, destroy. It cannot be stopped by a deadline or a cancel. `direct_spawned`
  is the same in a fresh process, with no heap floor.
- A wasm_tools call adds a runner and a watchdog process, the argument check
  and the deadline, and still costs less than `direct_spawned`, because its
  runner starts with a heap floor (below).
- A registry adds one message to check the tool out: a few microseconds.
- The default floor went from 16384 to 32768 words in 0.3.0, for calls like
  `data_transform`'s, which on erlang_wasm 0.18.1 ended just past 16,384 words
  and collected once: 913.9 to 919.7 us with the old floor, 659.0 to 665.4 us
  with the new one (`bench/results/2026-12-04-mini01/`, with the probes
  `bench/scripts/probe_calls.erl` and `probe_heap.erl`). On 0.21.0 the floor
  matters much less (below).

## Snapshots

What `snapshot => true` changes for one calculator per toolchain (the components
of [Features](features.md)): `multiply(6, 7)` under the default limits, in
milliseconds. Both loads stay side by side; each is called 200 times first,
since a call takes about that long after a load to reach its steady cost, then
20 rounds of 25 calls alternate between them, and a figure is the median of
the round means. Three runs, by `bench/scripts/snapshots.sh`; a value in
parentheses is the previous one, on erlang_wasm 0.18.1
(`bench/results/2026-12-04-mini01/snap_*`), where it moved.

| component | fresh instance | restored image |
| --- | --- | --- |
| Go 1.27, wasip1 reactor | 50.0 to 50.3 (53.5 to 53.6) | 6.5 to 6.6 |
| TinyGo, default scheduler | 4.2 to 4.3 (9.6 to 9.7) | 1.1 (1.6) |
| JavaScript, componentize-js | 18.7 to 18.8 | 11.7 |
| Python, componentize-py | 77.8 to 78.1 (80.6 to 81.2) | 65.2 to 65.3 (66.7 to 67.5) |
| TinyGo, `-scheduler=none` | 0.11 (0.19) | 0.12 (0.20) |
| Rust | 0.10 to 0.11 (0.19 to 0.20) | 0.06 (0.14) |

- A snapshot pays most for a component that does a lot before its first call:
  Go and TinyGo start their runtime, JavaScript and Python their interpreter.
- For a component that answers in a fraction of a millisecond it changes
  little: 0.04 ms less for the Rust calculator, nothing for TinyGo without its
  scheduler.
- erlang_wasm 0.17.0 and 0.18.1 cost the same, except that 0.17.0 restored a
  Python component about 3.5 times slower than it started:
  `bench/scripts/versions.sh` ran both one after the other, on this machine
  and on an Apple M2 (`bench/results/2026-12-04-mini01/ab_*`,
  `bench/results/2026-12-04-m2/`).
- The capture costs one instantiation, at load and after each grant.

## Heap floor

A fresh process that instantiates a component grows its heap step by step;
that is the gap between `direct_inline` and `direct_spawned`. The runner
starts with `min_heap_words` (32768 words, 256 KiB, by default since 0.3.0;
16384 before).

calculator add, one call at a time and at several concurrent callers
(`floortp.erl`, one run, which measures 0, 16384 and 65536 twice):

| min_heap_words | median (us) | calls/s, 1 caller | 8 callers | 64 callers |
| --- | --- | --- | --- | --- |
| 0 | 117 to 133 | 8,405 to 8,427 | 33,448 to 34,472 | 52,955 to 53,702 |
| 8192 | 114 | 9,906 | 37,030 | 53,942 |
| 16384 (default before 0.3.0) | 114 to 121 | 9,838 to 9,899 | 37,025 to 37,593 | 54,470 to 54,851 |
| 32768 (default) | 116 | 9,952 | 37,052 | 53,676 |
| 65536 | 117 to 122 | 9,927 to 9,943 | 33,285 to 33,582 | 46,247 to 47,821 |

On erlang_wasm 0.18.1 every floor from 8192 up took about 195 us a call and
gave about 5,200 calls a second for one caller.

data_transform normalize, a record in and out, spawned with erlang_wasm alone
(`heapfloor.erl`, two runs; on 0.18.1 in parentheses):

| min_heap_words | median (us) |
| --- | --- |
| 0 | 211.4 to 212.3 (886.0 to 887.9) |
| 16384 | 169.0 to 169.6 (775.1 to 776.4) |
| 65536 | 165.3 to 165.9 (536.3 to 541.7) |
| 262144 | 165.0 to 165.8 (437.5 to 439.5) |

- A floor still takes about a tenth off a small call and a fifth off one that
  passes a record. Past 16384 words it changes little now, where on 0.18.1
  each step up to 262144 took another fifth or more off `data_transform`.
- A larger floor costs memory held by each running call, which lowers
  throughput when many run at once: at 64 callers, 65536 gives about 13% fewer
  calls a second than 16384 or 32768. Set it per component with
  `limits => #{min_heap_words => W}`.

## Throughput

calculator add, 20,000 calls shared among the callers, each call waited for:

| callers | rate |
| --- | --- |
| 1 | 9,523 to 9,723 calls/s (4,753 to 5,236) |
| 8 | 36,346 to 37,724 calls/s (24,326 to 25,662) |
| 64 | 52,858 to 54,168 calls/s (39,242 to 41,104) |

## Memory

A runner during a call of `custom_host`'s `run`, read from inside the call by a
host function: 365 KB of process memory (heap and stack) at the median, in each
of the three runs, as before. The component's linear memory and compiled code
are not in that figure; erlang_wasm accounts for linear memory per node
(`wasm_engine:stats/0`).

## MCP adapter

| what | median (us) | p99 (us) |
| --- | --- | --- |
| native call through the registry | 108.5 to 111.6 (191.2 to 209.5) | 139.8 to 261.6 (376.3 to 385.8) |
| wasm_tools_mcp:handle/2 (JSON in and out) | 101.6 to 108.3 (191.0 to 192.8) | 132.5 to 134.5 (217.6 to 219.0) |

The handler is called as barrel_mcp calls it, without HTTP: it converts the
JSON arguments, makes the same call, and converts the result. The protocol and
the transport are barrel_mcp's and come on top.
