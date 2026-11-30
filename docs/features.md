# Features

This page says what wasm_tools supports today, what it does not, and which
toolchains were checked, with versions. Read it before you choose a language for
your components or rely on a feature. Everything marked supported is covered by
the test suites.

## Components

| feature | status |
| --- | --- |
| WIT value types: bool, integers, floats, char, string, list, record, tuple, variant, enum, flags, option, result | supported, natively and in JSON (`option<option<T>>` has no JSON form) |
| functions of the world | supported |
| functions of exported interfaces, versioned or not | supported, named `interface_function` |
| two interfaces with the same name | supported: each by its export name, or picked one at a time into a registry |
| imports of WASI 0.2: cli, clocks, random, io, filesystem, sockets, http | supported, under the capabilities granted |
| imports of an interface of your application | supported ([Host interfaces](host-interfaces.md)) |
| resources (`own`, `borrow`), across calls | not supported: a handle dies with the instance of its call. Use erlang_wasm's `wasm_component` |
| async functions, streams, futures | not supported |
| WASI 0.3 components | not supported (erlang_wasm runs them; wasm_tools gives 0.2 imports only) |
| `wasi:config` | not supported: erlang_wasm has no host for it, so a component that imports it does not load |
| a fresh instance per call | always; no instance is reused or kept between calls |
| snapshots of an initialized instance | not yet: a component that embeds an interpreter starts it on every call |

## Capabilities and limits

| feature | status |
| --- | --- |
| directories, read-only or writable | supported |
| environment variables, given explicitly | supported |
| HTTP by host name, wildcard or literal address, non-public addresses refused | supported (erlang_wasm 0.15) |
| sockets to addresses and ports | supported, through an erlang_wasm network grant |
| sockets without a grant | the interfaces link, every operation is refused |
| stdout and stderr | discarded |
| fuel, deadline, memory, call depth, host calls, heap, heap floor | supported, lowered per call |
| a deadline or cancel during one step of erlang_wasm that does not yield | takes effect when that step ends: see the Python row below |
| a refused memory grow reported as `memory_limit` | supported (erlang_wasm 0.15) |
| the compiled tier | not used: finite fuel keeps the interpreter |

## Registries and MCP

| feature | status |
| --- | --- |
| several independent registries in one node | supported |
| bounded concurrency | supported; a call past the bound is refused, not queued |
| counters and an observer | supported |
| MCP tools, with input and output schemas, titles, descriptions, annotations | supported (barrel_mcp 4.9) |
| MCP cancel and deadline | supported |
| MCP scopes per listener | supported (barrel_mcp's `scope`) |
| MCP resources or prompts from a component | not supported |
| MCP progress from a component | not supported |
| managing components over MCP (load, grant) | not supported, on purpose |

## Toolchains checked

Each was checked on 2026-11-30 by building the calculator WIT
(`test/fixtures/component/calculator/wit/calculator.wit`) or by running the
component as published, then inspecting, loading and calling it with
wasm_tools 0.1.0 on erlang_wasm 0.15.0.

| toolchain | result |
| --- | --- |
| Rust, `cargo build --target wasm32-wasip2`, wit-bindgen 0.62 | works; a call takes about 0.2 ms ([Benchmarks](benchmarks.md)) |
| Rust, `wasm32-unknown-unknown` and `wasm-tools component new` (wasm-tools 1.256.0) | works; same cost |
| JavaScript, jco 1.42.0 with componentize-js 0.24.0 | works, correct answers, but about 19 s per call on erlang_wasm 0.15.0, spent linking the 11.4 MB component (the erlang_wasm bug of the Python row). With that bug fixed, a call takes 30 to 70 ms |
| Python, componentize-py 0.25.1 | does not run on erlang_wasm 0.15.0: the 18 MB component loads in about 2 s, but its first call does not get past linking the component, for more than 30 minutes (an erlang_wasm bug, reported). With that bug fixed, a call takes about 0.1 s, under the default limits |
| Wassette's `fetch-rs`, as published (18 MB debug build) | works unchanged with an `http` grant: fetches and converts HTML, a host not granted is refused; about 5 s per call |
| Wassette's `get-weather-js`, `github-js` | do not load: they import `wasi:config/store` |

Same answers as another runtime: `wasm_tools_interop_SUITE` calls the test
components in wasmtime 50.0.1 (`wasmtime run --invoke`) and compares, integers
past 2^53, bytes, strings and records included.
