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
`bench/scripts/floortp.erl`. Run one measurement at a time on a quiet machine,
then copy the tables here with the machine, the OTP release and the erlang_wasm
version. `bench/README.md` says how the figures below were taken.

## The machine

Apple M5 Pro (a Mac mini), 15 cores (15 schedulers online), 24 GB, macOS
27.0.1, Erlang/OTP 29.1.3 (ERTS 17.1.2), erlang_wasm 0.16.0, interpreter only
(the untrusted limits keep fuel, so the compiled tier is off). Measured
2026-11-30, with a 5-minute load average between 1.1 and 2.0 at the start and
the end of each run. The raw output of every run is in
`bench/results/2026-11-30-mini01/`.

Each timing is the median and the 99th percentile of 2000 calls (100 for
inspect, 20 for load), in microseconds. The suite ran three times; a range gives
the lowest and the highest of the three. A value in parentheses is the previous
measurement, on an Apple M4 Pro (14 cores) with erlang_wasm 0.15.0, given where
the new one moved past the spread between runs: the old value lies further from
the new range than the range is wide. The machine changed as well as
erlang_wasm, so a difference is not the work of either alone.

## Inspect and load

| what | median (us) | p99 (us) |
| --- | --- | --- |
| inspect calculator (13 KB) | 122.3 to 124.9 (99.9) | 144.1 to 159.3 (136.8) |
| load and unload calculator | 6003.2 to 6153.5 (3092.3) | 38029.7 to 39901.4 (24375.8) |
| inspect data_transform (49 KB) | 273.2 to 278.8 (227.7) | 390.6 to 437.3 (311.5) |
| load and unload data_transform | 12200.3 to 12427.8 (8992.0) | 13167.5 to 13970.9 (30054.0) |
| inspect http_client (85 KB) | 554.0 to 572.8 (705.2) | 713.5 to 779.7 |
| load and unload http_client | 17642.7 to 18128.8 (14085.8) | 18817.0 to 20229.2 (26279.3) |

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
| calculator add: direct_inline | 94.0 to 96.3 (110.3) | 151.9 to 155.0 (235.7) |
| calculator add: direct_spawned | 241.3 to 243.5 (290.3) | 279.0 to 287.3 (421.3) |
| calculator add: wasm_tools:call/3 | 192.2 to 194.4 (227.4) | 217.0 to 221.1 (410.6) |
| calculator add: through a registry | 193.5 to 195.7 (230.8) | 217.4 to 223.4 (399.8) |
| data_transform normalize: direct_inline | 374.4 to 376.6 (463.9) | 589.3 to 593.5 (769.1) |
| data_transform normalize: wasm_tools:call/3 | 762.7 to 767.3 (1090.4) | 820.2 to 830.7 (1389.7) |

- `direct_inline` is erlang_wasm alone in the calling process: instantiate,
  call, destroy. It cannot be stopped by a deadline or a cancel. `direct_spawned`
  is the same in a fresh process, with no heap floor.
- A wasm_tools call adds a runner and a watchdog process, the argument check
  and the deadline, and still costs less than `direct_spawned`, because its
  runner starts with a heap floor (below).
- A registry adds one message to check the tool out: a few microseconds.

## Snapshots

What `snapshot => true` changes for one calculator per toolchain (the components
of [Features](features.md)): `multiply(6, 7)` under the default limits, in
milliseconds. Both loads stay side by side; each is called 200 times first,
since a call takes about that long after a load to reach its steady cost, then
20 rounds of 25 calls alternate between them, and a figure is the median of
the round means. Measured on the same machine with erlang_wasm 0.18.1 and OTP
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
(`floortp.erl`, one run, which measures 0, 16384 and 65536 twice):

| min_heap_words | median (us) | calls/s, 1 caller | 8 callers | 64 callers |
| --- | --- | --- | --- | --- |
| 0 | 250 to 257 (291 to 300) | 3,785 to 4,050 (3,383) | 19,171 to 20,075 | 35,198 to 35,611 (20,490 to 23,719) |
| 8192 | 198 (235) | 5,135 (4,284) | 24,127 (21,608) | 39,610 (24,439) |
| 16384 (default) | 195 to 200 (236 to 238) | 5,184 to 5,186 (4,252 to 4,352) | 24,688 to 24,732 (23,930 to 24,451) | 42,405 to 43,431 (24,125 to 24,666) |
| 32768 | 194 (228) | 5,266 (4,395) | 25,032 (18,646) | 40,043 (8,925) |
| 65536 | 194 to 197 (228 to 230) | 5,289 to 5,294 (4,321 to 4,478) | 24,523 to 24,744 (21,810 to 22,983) | 35,447 to 35,783 (16,197 to 17,021) |

data_transform normalize, a record in and out, spawned with erlang_wasm alone
(`heapfloor.erl`, two runs):

| min_heap_words | median (us) |
| --- | --- |
| 0 | 888.6 to 890.5 (1024) |
| 16384 | 774.4 to 784.0 (896) |
| 65536 | 537.0 to 539.4 (618) |
| 262144 | 441.0 to 441.8 (506) |

- The default gives most of the gain on small calls and the best throughput
  under many concurrent calls. A larger floor helps components that pass large
  values, at the cost of memory held by each running call, which lowers
  throughput when many run at once. Raise it per component with
  `limits => #{min_heap_words => W}`.

## Throughput

calculator add, 20,000 calls shared among the callers, each call waited for:

| callers | rate |
| --- | --- |
| 1 | 5,081 to 5,154 calls/s (4,409) |
| 8 | 23,145 to 24,539 calls/s |
| 64 | 41,807 to 42,127 calls/s (24,226) |

## Memory

A runner during a call of `custom_host`'s `run`, read from inside the call by a
host function: 365 KB of process memory (heap and stack), in each of the three
runs, as before. The component's linear memory and compiled code are not in that
figure; erlang_wasm accounts for linear memory per node (`wasm_engine:stats/0`).

## MCP adapter

| what | median (us) | p99 (us) |
| --- | --- | --- |
| native call through the registry | 193.0 to 194.3 (226.7) | 388.6 to 395.8 (357.0) |
| wasm_tools_mcp:handle/2 (JSON in and out) | 194.1 to 196.1 (231.3) | 219.5 to 225.3 (309.9) |

The handler is called as barrel_mcp calls it, without HTTP: it converts the
JSON arguments, makes the same call, and converts the result. The protocol and
the transport are barrel_mcp's and come on top.
