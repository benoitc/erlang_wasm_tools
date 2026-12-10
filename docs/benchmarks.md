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
27.0.1, Erlang/OTP 29.1.3 (ERTS 17.1.2), erlang_wasm 0.23.0, interpreter only
(the untrusted limits keep fuel, so the compiled tier is off), with the
runner's default heap floor of 32768 words. Measured 2026-12-10 by
`bench/scripts/benchmarks.sh` and `snapshots.sh`, one run at a time with no
other Erlang node running. The 5-minute load average was between 0.7 and 2.1
at the start and the end of each run, and between 2.3 and 2.9 for the three
runs of the suite, from work outside Erlang. The raw output of every run is in
`bench/results/2026-12-10-mini01/`.

Each timing is the median and the 99th percentile of 2000 calls (100 for
inspect, 20 for load), in microseconds. The suite ran three times; a range gives
the lowest and the highest of the three. A value in parentheses is the previous
measurement, on the same machine with erlang_wasm 0.18.1 on 2026-12-04
(`bench/results/2026-12-04-mini01/bench_32k_*`), given where the new one moved
past the spread between runs: the two ranges are further apart than the new
one is wide. Everything else stayed within it. erlang_wasm 0.21.0, measured on
2026-12-08 (`bench/results/2026-12-08-mini01/`), gave the same figures as
0.23.0 but where a note says otherwise.

Since erlang_wasm 0.19.0 a new process no longer prepares again the functions
of a module of 256 or fewer, which a call's runner, a new process every time,
did on every call. Most calls take half the time they did, or less.

## Inspect and load

| what | median (us) | p99 (us) |
| --- | --- | --- |
| inspect calculator (13 KB) | 112.2 to 115.6 | 128.9 to 177.1 |
| load and unload calculator | 7598.9 to 7830.0 | 43525.3 to 46973.2 |
| inspect data_transform (49 KB) | 277.3 to 279.1 | 365.7 to 388.5 |
| load and unload data_transform | 14889.8 to 15116.0 (12245.5 to 12338.0) | 16175.1 to 19150.9 |
| inspect http_client (85 KB) | 570.5 to 575.9 | 797.7 to 818.7 |
| load and unload http_client | 12667.0 to 12878.1 | 13410.3 to 13574.2 |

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
| calculator add: direct_inline | 95.9 to 96.3 | 170.9 to 173.2 (147.3 to 150.3) |
| calculator add: direct_spawned | 104.4 to 104.8 (239.8 to 241.0) | 125.2 to 127.7 (276.5 to 280.8) |
| calculator add: wasm_tools:call/3 | 99.2 to 100.7 (188.9 to 190.0) | 127.9 to 129.3 (214.2 to 222.5) |
| calculator add: through a registry | 115.8 to 116.7 (191.4 to 191.8) | 133.5 to 137.2 (217.3 to 220.1) |
| data_transform normalize: direct_inline | 242.5 to 243.3 (373.9 to 376.1) | 405.0 to 409.7 (584.4 to 626.0) |
| data_transform normalize: wasm_tools:call/3 | 187.7 to 188.5 (659.0 to 665.4) | 215.1 to 220.0 (719.1 to 787.0) |

- `direct_inline` is erlang_wasm alone in the calling process: instantiate,
  call, destroy. It cannot be stopped by a deadline or a cancel. `direct_spawned`
  is the same in a fresh process, with no heap floor.
- A wasm_tools call adds a runner and a watchdog process, the argument check
  and the deadline, and still costs less than `direct_spawned`, because its
  runner starts with a heap floor (below).
- A registry adds one message to check the tool out. Since 0.4.0 it also
  costs about 10 us more: run side by side, a call through a registry took
  115 us, against 104 to 108 us with the change that copies a call's tool once
  reverted (`bench/scripts/probe_registry.erl`,
  `bench/results/2026-12-10-mini01/reg_*`). A direct call pays 1.5 us for that
  change, and a restored Go call gains 350 us. Why a registry call pays more is
  not known yet.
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
| Go 1.27, wasip1 reactor | 50.7 to 50.8 (53.5 to 53.6) | 6.15 to 6.18 (6.7) |
| TinyGo, default scheduler | 4.3 (9.6 to 9.7) | 1.1 (1.6) |
| JavaScript, componentize-js | 18.7 to 18.8 | 11.4 |
| Python, componentize-py | 78.2 to 79.6 (80.6 to 81.2) | 65.3 to 66.3 (66.7 to 67.5) |
| TinyGo, `-scheduler=none` | 0.11 (0.19) | 0.11 (0.20) |
| Rust | 0.10 to 0.11 (0.19 to 0.20) | 0.06 (0.14) |

- A snapshot pays most for a component that does a lot before its first call:
  Go and TinyGo start their runtime, JavaScript and Python their interpreter.
- For a component that answers in a fraction of a millisecond it changes
  little: 0.04 ms less for the Rust calculator, nothing for TinyGo without its
  scheduler.
- Since 0.4.0 a call copies the image once instead of twice: a restored Go call
  takes 6.15 to 6.18 ms where it took 6.5 to 6.6 on 0.21.0, and a JavaScript one
  11.4 ms where it took 11.7.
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
| 0 | 111 to 120 | 8,893 to 9,021 | 32,883 to 33,829 | 53,198 to 53,418 |
| 8192 | 116 | 9,628 | 36,711 | 53,481 |
| 16384 (default before 0.3.0) | 120 to 123 | 9,626 to 9,666 | 36,804 to 37,369 | 53,284 to 53,494 |
| 32768 (default) | 121 | 9,608 | 36,107 | 53,453 |
| 65536 | 123 | 9,596 to 9,679 | 32,989 to 33,039 | 47,190 to 47,904 |

On erlang_wasm 0.18.1 every floor from 8192 up took about 195 us a call and
gave about 5,200 calls a second for one caller.

data_transform normalize, a record in and out, spawned with erlang_wasm alone
(`heapfloor.erl`, two runs; on 0.18.1 in parentheses):

| min_heap_words | median (us) |
| --- | --- |
| 0 | 211.1 to 211.3 (886.0 to 887.9) |
| 16384 | 168.9 to 169.5 (775.1 to 776.4) |
| 65536 | 165.2 to 165.8 (536.3 to 541.7) |
| 262144 | 165.2 to 165.5 (437.5 to 439.5) |

- A floor still takes about a tenth off a small call and a fifth off one that
  passes a record. Past 16384 words it changes little now, where on 0.18.1
  each step up to 262144 took another fifth or more off `data_transform`.
- A larger floor costs memory held by each running call, which lowers
  throughput when many run at once: at 64 callers, 65536 gives about 11% fewer
  calls a second than 16384 or 32768. Set it per component with
  `limits => #{min_heap_words => W}`.

## Throughput

calculator add, 20,000 calls shared among the callers, each call waited for:

| callers | rate |
| --- | --- |
| 1 | 9,420 to 9,516 calls/s (4,753 to 5,236) |
| 8 | 35,768 to 36,831 calls/s (24,326 to 25,662) |
| 64 | 52,450 to 53,231 calls/s (39,242 to 41,104) |

## Memory

A runner during a call of `custom_host`'s `run`, read from inside the call by a
host function: 365 KB of process memory (heap and stack) at the median, in each
of the three runs, as before. The component's linear memory and compiled code
are not in that figure; erlang_wasm accounts for linear memory per node
(`wasm_engine:stats/0`).

## MCP adapter

| what | median (us) | p99 (us) |
| --- | --- | --- |
| native call through the registry | 117.3 to 117.7 (191.2 to 209.5) | 265.4 to 274.4 (376.3 to 385.8) |
| wasm_tools_mcp:handle/2 (JSON in and out) | 108.3 to 109.3 (191.0 to 192.8) | 134.5 to 138.3 (217.6 to 219.0) |

The handler is called as barrel_mcp calls it, without HTTP: it converts the
JSON arguments, makes the same call, and converts the result. The protocol and
the transport are barrel_mcp's and come on top.
