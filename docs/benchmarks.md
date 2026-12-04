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
27.0.1, Erlang/OTP 29.1.3 (ERTS 17.1.2), erlang_wasm 0.18.1, interpreter only
(the untrusted limits keep fuel, so the compiled tier is off). Measured
2026-12-04 by `bench/scripts/benchmarks.sh`, with no other Erlang node running
and a 5-minute load average between 1.4 and 2.2 at the start and the end of
each run. The raw output of every run is in `bench/results/2026-12-04-mini01/`.

Each timing is the median and the 99th percentile of 2000 calls (100 for
inspect, 20 for load), in microseconds. The suite ran three times; a range gives
the lowest and the highest of the three. A value in parentheses is the previous
measurement, on the same machine with erlang_wasm 0.16.0 on 2026-11-30
(`bench/results/2026-11-30-mini01/`), given where the new one moved past the
spread between runs: the two ranges are further apart than the new one is
wide. Everything else stayed within it.

## Inspect and load

| what | median (us) | p99 (us) |
| --- | --- | --- |
| inspect calculator (13 KB) | 112.8 to 118.7 | 146.6 to 163.2 |
| load and unload calculator | 6246.5 to 6437.6 | 41590.6 to 43505.8 |
| inspect data_transform (49 KB) | 277.0 to 281.5 | 405.4 to 416.6 |
| load and unload data_transform | 12158.3 to 12385.4 | 13258.6 to 14506.1 |
| inspect http_client (85 KB) | 568.9 to 595.9 | 766.0 to 817.0 |
| load and unload http_client | 12712.9 to 12888.7 (17642.7 to 18128.8) | 13390.3 to 13859.6 (18817.0 to 20229.2) |

- Load decodes, checks and compiles the component's core modules once; after
  that every call reuses them.
- erlang_wasm loads at most 50 modules a second on a node
  (`max_module_loads_per_second`). Past it a load answers
  `#{class := overloaded, kind := load_rate_exceeded}` for the rest of that
  second, so the loads above are spaced out. Load components at start, not per
  request.

## Call latency

| what | median (us) | p99 (us) |
| --- | --- | --- |
| calculator add: direct_inline | 95.6 to 100.4 | 149.4 to 155.5 |
| calculator add: direct_spawned | 240.3 to 243.3 | 276.3 to 286.3 |
| calculator add: wasm_tools:call/3 | 191.8 to 195.3 | 219.5 to 226.6 |
| calculator add: through a registry | 194.0 to 196.9 | 221.8 to 231.9 |
| data_transform normalize: direct_inline | 372.2 to 378.7 | 583.3 to 593.6 |
| data_transform normalize: wasm_tools:call/3 | 913.9 to 919.7 (762.7 to 767.3) | 990.0 to 1052.3 (820.2 to 830.7) |

- `direct_inline` is erlang_wasm alone in the calling process: instantiate,
  call, destroy. It cannot be stopped by a deadline or a cancel. `direct_spawned`
  is the same in a fresh process, with no heap floor.
- A wasm_tools call adds a runner and a watchdog process, the argument check
  and the deadline, and still costs less than `direct_spawned`, because its
  runner starts with a heap floor (below).
- A registry adds one message to check the tool out: a few microseconds.
- `data_transform`'s call sits at a threshold. A fresh process that runs it ends
  with a heap of 17,725 words, just past the runner's default floor of 16,384,
  and since erlang_wasm 0.17 that costs about 100 us more. The same wasm_tools
  code shows it: 0.1.1 takes 765 to 774 us on erlang_wasm 0.16 and 895 to
  905 us on 0.17, and 0.2.0 and this version take the same on 0.17 and 0.18.1.
  Run in the calling process, or with a floor of 32,768 words or more, it costs
  the same on every version: about 650 us at 32,768 and 550 us at 65,536
  (`bench/scripts/probe_calls.erl` and `probe_heap.erl`; their output is in
  `bench/results/2026-12-04-mini01/calls_*` and `heap_*`). The calculator's
  call is not near the threshold and did not move.

## Snapshots

What `snapshot => true` changes for one calculator per toolchain (the components
of [Features](features.md)): `multiply(6, 7)` under the default limits, in
milliseconds. Both loads stay side by side; each is called 200 times first,
since a call takes about that long after a load to reach its steady cost, then
20 rounds of 25 calls alternate between them, and a figure is the median of
the round means. Measured on the same machine and erlang_wasm, OTP
29, three runs on 2026-12-04 with no other Erlang node running (5-minute load
average between 0.6 and 1.6), by `bench/scripts/snapshots.sh`; the raw output
is in `bench/results/2026-12-04-mini01/`.

| component | fresh instance | restored image |
| --- | --- | --- |
| Go 1.27, wasip1 reactor | 53.5 to 53.6 | 6.7 |
| TinyGo, default scheduler | 9.6 to 9.7 | 1.6 |
| JavaScript, componentize-js | 19.6 to 27.8 | 12.1 to 19.2 |
| Python, componentize-py | 80.6 to 81.2 | 66.7 to 67.5 |
| TinyGo, `-scheduler=none` | 0.19 | 0.20 |
| Rust | 0.19 to 0.20 | 0.14 |

- A snapshot pays most for a component that does a lot before its first call:
  Go and TinyGo start their runtime, JavaScript and Python their interpreter.
  One JavaScript run was slower in both columns; the other two agree.
- For a component that answers in a fraction of a millisecond it changes
  little: a quarter less for the Rust calculator, nothing for TinyGo without
  its scheduler.
- erlang_wasm 0.17.0 and 0.18.1 cost the same, except that 0.17.0 restored a
  Python component about 3.5 times slower than it started:
  `bench/scripts/versions.sh` ran both one after the other, on this machine
  and on an Apple M2 (`bench/results/2026-12-04-mini01/ab_*`,
  `bench/results/2026-12-04-m2/`).
- The capture costs one instantiation, at load and after each grant.

## Heap floor

A fresh process that instantiates a component grows its heap step by step;
that is most of the gap between `direct_inline` and `direct_spawned`. The
runner starts with `min_heap_words` (16384 words, 128 KiB, by default).

calculator add, one call at a time and at several concurrent callers
(`floortp.erl`, one run, which measures 0, 16384 and 65536 twice). With one
run, a value in parentheses is the previous one where they differ by more than
5%:

| min_heap_words | median (us) | calls/s, 1 caller | 8 callers | 64 callers |
| --- | --- | --- | --- | --- |
| 0 | 248 to 256 | 4,074 to 4,075 | 20,528 to 20,636 | 33,421 to 35,197 |
| 8192 | 196 | 5,185 | 24,332 | 43,492 (39,610) |
| 16384 (default) | 196 to 200 | 5,207 to 5,217 | 24,437 to 24,729 | 41,648 to 42,714 |
| 32768 | 194 | 5,302 | 24,139 | 40,907 |
| 65536 | 194 to 197 | 5,297 to 5,306 | 23,192 to 23,246 (24,523 to 24,744) | 34,482 to 35,438 |

data_transform normalize, a record in and out, spawned with erlang_wasm alone
(`heapfloor.erl`, two runs):

| min_heap_words | median (us) |
| --- | --- |
| 0 | 886.0 to 887.9 |
| 16384 | 775.1 to 776.4 |
| 65536 | 536.3 to 541.7 |
| 262144 | 437.5 to 439.5 |

This value is a little smaller than the bench suite's (a shorter email, one
tag), and costs the same on erlang_wasm 0.16 and 0.18.1.

- The default gives most of the gain on small calls and the best throughput
  under many concurrent calls. A larger floor helps components that pass large
  values, at the cost of memory held by each running call, which lowers
  throughput when many run at once. Raise it per component with
  `limits => #{min_heap_words => W}`.

## Throughput

calculator add, 20,000 calls shared among the callers, each call waited for:

| callers | rate |
| --- | --- |
| 1 | 5,049 to 5,134 calls/s |
| 8 | 23,197 to 25,569 calls/s |
| 64 | 41,642 to 42,313 calls/s |

## Memory

A runner during a call of `custom_host`'s `run`, read from inside the call by a
host function: 365 KB of process memory (heap and stack) at the median, in each
of the three runs, as before. The component's linear memory and compiled code are not in that
figure; erlang_wasm accounts for linear memory per node (`wasm_engine:stats/0`).

## MCP adapter

| what | median (us) | p99 (us) |
| --- | --- | --- |
| native call through the registry | 194.2 to 203.6 | 378.6 to 390.5 |
| wasm_tools_mcp:handle/2 (JSON in and out) | 198.9 to 202.7 | 229.0 to 233.4 |

The handler is called as barrel_mcp calls it, without HTTP: it converts the
JSON arguments, makes the same call, and converts the result. The protocol and
the transport are barrel_mcp's and come on top.
