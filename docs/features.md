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
| `wasi:config/store` 0.2.0-rc.1 | supported, with the `config` capability (erlang_wasm 0.17); without it a component that imports it does not load |
| a fresh instance per call | always; no instance is reused or kept between calls |
| snapshots of an initialized instance | supported with `snapshot => true`: each call restores an image taken once the component has started ([Benchmarks](benchmarks.md) says what it changes); not for a component that imports a host interface |

## Capabilities and limits

| feature | status |
| --- | --- |
| directories, read-only or writable | supported |
| environment variables, given explicitly | supported |
| configuration values for `wasi:config/store`, given explicitly | supported (erlang_wasm 0.17) |
| HTTP by host name, wildcard or literal address, non-public addresses refused | supported (erlang_wasm 0.16) |
| sockets to addresses and ports | supported, through an erlang_wasm network grant |
| sockets without a grant | the interfaces link, every operation is refused |
| stdout and stderr | discarded |
| fuel, deadline, memory, call depth, host calls, heap, heap floor | supported, lowered per call |
| a refused memory grow reported as `memory_limit` | supported (erlang_wasm 0.16) |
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
| managing components over MCP: Wassette's twelve tools (load, list, policy, grant, revoke) | supported, off unless registered; bounded by the registry's ceiling and a list of sources |

## Installed components

| feature | status |
| --- | --- |
| install and uninstall, with an id that names the tools | supported ([Install components](install.md)) |
| a store that brings components back at start: a directory, or your own | supported |
| grants and revokes while a component is loaded, from its next call | supported |
| a ceiling on what installs and grants may give | supported |
| installing from a URL or an OCI registry | through a fetcher you write; wasm_tools makes no network request |
| provisioning a list of components | supported |

## Toolchains checked

Each was checked on 2026-12-01 by building the calculator WIT
(`test/fixtures/component/calculator/wit/calculator.wit`; for TinyGo, with
`include wasi:cli/imports@0.2.0`, which its runtime needs) or by running the
component as published, then inspecting, loading and calling it with
wasm_tools under the default limits. The times were measured twice on
2026-12-10 with erlang_wasm 0.23.0, on the machine of
[Benchmarks](benchmarks.md), for one caller; "the next ten" are the ten calls
after the first, and a range covers both runs. A value in parentheses is the
one measured on erlang_wasm 0.17.0, where it moved: loads are three to six
times faster, and Rust and TinyGo calls about twice as fast. The raw output is in
`bench/results/2026-12-10-mini01/` (and `2026-12-01-mini01/` for 0.17.0), and
the probes in `bench/scripts/`.

| toolchain | result |
| --- | --- |
| Rust, `cargo build --target wasm32-wasip2`, wit-bindgen 0.62 | works; a call of the calculator takes 0.10 ms (0.20 to 0.21), median of 200 |
| Rust, `wasm32-unknown-unknown` and `wasm-tools component new` (wasm-tools 1.256.0) | works; a call of `multi_iface`'s `math_add` takes 0.11 to 0.12 ms (0.26 to 0.27), median of 200 |
| JavaScript, jco 1.42.0 with componentize-js 0.24.0 | works: the 12.0 MB component loads in 0.32 to 0.33 s (1.9 to 2.2 s); its first call takes 44 ms, the next ten 18 to 19 ms |
| Python, componentize-py 0.25.1 | works: the 18.3 MB component loads in 0.37 s (1.1 to 1.3 s); its first call takes 99 ms, the next ten 76 to 78 ms |
| Go, TinyGo 0.44.0 (`-target=wasip2`) with wit-bindgen-go 0.7.0 | works: the 134 KB component loads in 10 to 11 ms; its first call takes 12 to 13 ms, the next ten 4 ms each (9 to 11), most of it TinyGo's goroutine scheduler, which runs on every call |
| Go, TinyGo 0.44.0 with `-scheduler=none` | works: the 101 KB component loads in 8 to 9 ms; its first call takes 8 ms, the next ten under 1 ms each. Build this way unless your component starts goroutines |
| Go 1.27.3, `GOOS=wasip1 -buildmode=c-shared`, made a component with wasmtime 48.0.1's preview 1 reactor adapter | works: the 1.9 MB component, Go's whole runtime, loads in 60 to 62 ms (185 to 186 ms); its first call takes 76 to 78 ms, the next ten 47 to 53 ms, as every call starts Go's runtime |
| Wassette's `fetch-rs`, as published (18.1 MB debug build) | works unchanged with an `http` grant: it fetches and converts HTML in 75 to 79 ms the first time and 37 to 38 ms after; a host not granted is refused in 8 ms |
| Wassette's `get-weather-js`, as published (11.6 MB) | does not load without `config`. Given the key it reads, `OPENWEATHER_API_KEY`, it loads in 0.32 to 0.45 s (1.7 s), and a call reads the key and reaches its request, which is refused without an `http` grant: 80 to 109 ms the first time, 45 to 62 ms after. Its weather API was not called |
| Wassette's `github-js`, as published (13.3 MB) | the same with `GITHUB_TOKEN`: it loads in 0.34 to 0.47 s (1.9 to 2.0 s), and `get-repository` reaches its request in 78 to 80 ms the first time, 44 to 63 ms after (93 to 98). GitHub's API was not called |

The TinyGo and Go components set up their runtime in `_initialize`, and every
export traps until that has run. Before 0.17.0, erlang_wasm did not run it,
so every call of such a component failed. Before 0.15.1, it took minutes to
link a component that embeds an interpreter: on 0.15.0 the Python calculator
never finished its first call and the JavaScript one took about 19 s per call.
This version of wasm_tools requires erlang_wasm 0.23.0; 0.3.0 requires 0.18.1,
0.2.0 requires 0.17, and 0.1.1 requires 0.16. The figures on this page and on
[Benchmarks](benchmarks.md) were taken on 0.23.0, on OTP 29.1.3. On OTP 29.2,
erlang_wasm says reading guest memory into a binary is a fifth to a quarter
slower, and decoding a snapshot's function tables about a quarter slower;
that was not measured here.

Same answers whichever toolchain built the component: `go_matches_rust` in
`wasm_tools_SUITE` calls every export of `data_transform` built by TinyGo
(bindings from wit-bindgen-go, `-scheduler=none`) and by Rust, and expects the
same values but one, the languages' own: Go's empty sum is 0.0, Rust's -0.0.

Same answers as another runtime: `wasm_tools_interop_SUITE` calls the test
components in wasmtime 50.0.1 (`wasmtime run --invoke`) and compares, integers
past 2^53, bytes, strings and records included.
