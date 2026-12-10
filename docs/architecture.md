# Architecture

This page is for you if you change wasm_tools rather than use it: what each
module does, which processes exist, the path of one call, and where to start for
a given change. The reasons behind the choices are in [the design](design.md).

## Layers

```text
your code (Erlang, Elixir)        MCP clients
          |                            |
          |                        barrel_mcp
          |                            |
          |                     wasm_tools_mcp
          |                            |
          +--------- wasm_tools -------+
                         |
                    erlang_wasm
```

wasm_tools uses only erlang_wasm's supported API: `wasm_component` (`describe/1`,
`prepare/1`, `hold/1`, `check/2`, `instantiate/3`, `call/4`, `destroy/2`,
`import_fun/2`), `wasi_preview2` (`command/1`, `close_resource/1`) and
`wasm_limits`. Snapshots add `wasm_component:snapshot/2`, `restore/3`,
`acquire/1` and `release/1`, with `wasi_preview2:snapshot_hooks/0` and
`host_remake/1`. Decoding, the Canonical ABI, WASI, limits and images stay
there; a gap there is fixed there.

## Where things are

| module | what it does |
| --- | --- |
| `wasm_tools` | the public API: it checks nothing itself and dispatches to the modules below |
| `wasm_tools_component` | inspect and load, in a bounded process; the holder; naming and selection of exports |
| `wasm_tools_policy` | capabilities and limits, checked at load, turned into erlang_wasm's options at each call; the `http` host rules |
| `wasm_tools_host` | host interfaces: checking handlers, wrapping them with the component's own import types |
| `wasm_tools_call` | one call: argument check, the watchdog and the runner, deadline, cancel, observer events, error classes |
| `wasm_tools_registry` | a registry process and its tool table: names, holders, checkout and admission, counters, MCP ownership |
| `wasm_tools_installed` | the registry's installed components, in its state: committing an install, the store, grants swapped in, restoring at start |
| `wasm_tools_install` | an install in the caller's process: the bytes (a file, a binary, or the fetcher), the id, the load; provisioning |
| `wasm_tools_grant` | grants, revokes and the ceiling, on capabilities as you write them |
| `wasm_tools_store`, `wasm_tools_store_dir` | where installed components are kept (the behaviour), and a directory that keeps them |
| `wasm_tools_fetch` | the behaviour of a fetcher for URLs and OCI references |
| `wasm_tools_json` | JSON Schema, and JSON to native values and back |
| `wasm_tools_mcp` | the barrel_mcp adapter: registration, the handler, result mapping |
| `wasm_tools_manage` | the MCP management tools: their definitions, and each one mapped to an install, a grant or a read of the registry |

The supported API is `wasm_tools`, `wasm_tools_host`, `wasm_tools_json`,
`wasm_tools_mcp` and the store and fetch behaviours, their documented functions
only (the README, "Supported API"); `ex_doc` groups them as API and the others
as internals. When users
need a function of an internal module, add one to `wasm_tools` that delegates to
it, as `authorize/2` does, and give helpers that modules share `-doc false`.

| test suite | covers |
| --- | --- |
| `wasm_tools_SUITE` | the public API on one component |
| `wasm_tools_call_SUITE` | calls: deadline, cancel, heap limit, caller and registry death, observer |
| `wasm_tools_policy_SUITE` | capabilities and limits, enforced on real components |
| `wasm_tools_host_SUITE` | host interfaces |
| `wasm_tools_registry_SUITE` | registries |
| `wasm_tools_install_SUITE` | installed components: ids, the store, grants and revokes, the ceiling, a fetcher, provisioning |
| `wasm_tools_snapshot_SUITE` | components loaded with a snapshot: the same answers, isolation and limits, an image taken again after a grant |
| `wasm_tools_json_SUITE`, `wasm_tools_json_prop_SUITE` | the JSON mapping, by example and by property |
| `wasm_tools_mcp_SUITE` | MCP, through barrel_mcp's server and client |
| `wasm_tools_manage_SUITE` | the management tools through the same client: Wassette's definitions, sources, grants within the ceiling |
| `wasm_tools_docs_SUITE` | every Erlang block of these pages |
| `wasm_tools_examples_SUITE` | every example in `examples/` runs as written; the Elixir one through `mix deps.get` and `mix test`, skipped without `mix` |
| `wasm_tools_interop_SUITE` | the same calls in wasmtime, answers compared; skipped without `wasmtime` |
| `wasm_tools_bench_SUITE` | measurements, in a `bench` group not run by default |

`test/wasm_tools_test.erl` holds what the suites share: where the test
components are, a load that retries while the node refuses it for its load
rate, and a one-response HTTP server.

The test components are in `test/fixtures/component/`, with their sources and
WIT: `scripts/build-fixtures.sh` builds the Rust ones, and
`scripts/build-tinygo-fixture.sh` the one in Go. Whole programs are in
`examples/erlang/` (the calculator, data transform, HTTP client, custom host, MCP
server, and a host in the manner of Wassette; each module says how to run it) and `examples/elixir/` (a Mix
project).

The figures of [Benchmarks](benchmarks.md) and the toolchain rows of
[Features](features.md) come from `bench/`: its `README.md` says how they were
taken, `bench/scripts/` holds the measurements no suite runs, and
`bench/results/` the raw output of each run, one folder per date and machine.

## Processes

| process | started by | lives |
| --- | --- | --- |
| holder | `load/2`, `add/3`, `install/3` | until `unload/1`, its owner's exit, or the registry removing the component; it also keeps the snapshot image, when there is one |
| registry | `start_link/1` | as long as you supervise it |
| watchdog | each call | the call |
| runner | each call; the watchdog starts it once it monitors it | the call |

Nothing starts with the application: `wasm_tools.app.src` has no `mod`.

## The path of one call

1. `wasm_tools:call/4` finds the export: in the component value, or by a
   checkout message to the registry, which counts the call against
   `max_concurrency`.
2. `wasm_tools_call:start/3` lowers the limits to what the call asks, orders the
   arguments by parameter, and checks them with `wasm_component:check/2`. A bad
   one is answered here; nothing is spawned.
3. The caller spawns the runner, with `min_heap_size` and `max_heap_size`,
   so the tool and the arguments are copied once, into its heap. The runner
   waits. The caller then spawns the watchdog, which monitors the runner and
   starts it.
4. The runner builds the WASI imports and the host wrappers for this call,
   instantiates the prepared component (or restores its image, when it was
   loaded with `snapshot => true`, and instantiates if the restore fails:
   `instance/4` in `wasm_tools_call`), calls, destroys, and replies to the
   caller's alias.
5. The watchdog waits for the runner, the deadline, a cancel, the caller's or
   the registry's death; it kills the runner when it must, says why, and checks
   the call back in to its registry.

An MCP call is the same, started by the handler of `wasm_tools_mcp` in
barrel_mcp's process for the request, which converts JSON on both sides and watches for
barrel_mcp's cancel.

## The path of an install, and of a grant

An install has a slow half and a quick one, so that a download or a compile
never holds the registry up:

```text
caller (wasm_tools_install)                 registry (wasm_tools_installed)
  id, bytes (file, binary, or the fetcher)
  load: decode, compile, hold, capture  ──>  ceiling, store put, add the tools
                                             under the id, observer event
```

A grant, a revoke or a reset happens in the registry alone: the new
capabilities are checked against the ceiling, a new policy is made on the same
holder (and a new image captured, with a snapshot), the store keeps it, and
`swap/4` puts the new component into every tool at once. Nothing is decoded or
compiled again, and a call already checked out keeps the component it has.

At start, a registry with a store does the same for each stored component in
`init/1` (`restore/2` in `wasm_tools_installed`).

## If you want to...

| change | start in | prove it in |
| --- | --- | --- |
| a capability | `wasi_opts` in `wasm_tools_policy`; for one that serves an interface, `provider` in `wasm_tools_component` too, so that `inspect/1` names it; and its grant, revoke and ceiling in `wasm_tools_grant` | `wasm_tools_policy_SUITE`, with a real component, `wasm_tools_SUITE` for `inspect/1`, `wasm_tools_install_SUITE` for grants |
| what an install keeps, or where | `meta` in `wasm_tools_install`, `restore_one` in `wasm_tools_installed`, a `wasm_tools_store` module | `wasm_tools_install_SUITE` |
| a limit | `limits_of` and `clamp` in `wasm_tools_policy` | `wasm_tools_policy_SUITE`, `wasm_tools_call_SUITE` |
| how a call starts and ends | `spawn_call`, `await_start` and `watch` in `wasm_tools_call` | `wasm_tools_call_SUITE` |
| an error class | `normalize` in `wasm_tools_call`, `invalid` in `wasm_tools_component` | the suite that produces it |
| a JSON form | `s`, `n` and `j` in `wasm_tools_json` | both JSON suites |
| tool naming | `tool_name` and `select` in `wasm_tools_component` | `wasm_tools_SUITE`, `wasm_tools_registry_SUITE` |
| what MCP clients see | `tool_opts` and `reply` in `wasm_tools_mcp` | `wasm_tools_mcp_SUITE` |
| a management tool | `definition` and `run` in `wasm_tools_manage` | `wasm_tools_manage_SUITE`, which also checks Wassette's schemas |
| where installed components are kept | a module implementing `wasm_tools_store`, with `wasm_tools_store_dir` as the model | a copy of `store_brings_them_back` in `wasm_tools_install_SUITE` with your store |
| where components come from | a module implementing `wasm_tools_fetch`; the library ships none | `fetcher` in `wasm_tools_install_SUITE`, whose suite is a fake fetcher |
| how a grant is applied | `change_policy` in `wasm_tools_installed`, `with_policy` in `wasm_tools_component` | `wasm_tools_install_SUITE`, `wasm_tools_snapshot_SUITE` for images |
| a test component | `test/fixtures/component/<name>/`, then `scripts/build-fixtures.sh` | the suite using it |

Then update the page that describes it; `wasm_tools_docs_SUITE` checks the Erlang
in it.
