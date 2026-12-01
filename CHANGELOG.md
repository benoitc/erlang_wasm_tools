# Changelog

## 0.2.0

wasm_tools now runs on erlang_wasm 0.17, which lets it run components built
with Go and components that read their settings through wasi:config. A project
that stays on erlang_wasm 0.16 stays on wasm_tools 0.1.1.

- **Components built with Go now work.** A component built by TinyGo, or with
  Go's own toolchain, failed on every call, because the runtime never ran the
  set-up Go needs before its first call. With erlang_wasm 0.17 it does, and such
  a component answers as it does in wasmtime. With TinyGo, building without its
  goroutine scheduler makes a call take under a millisecond instead of about
  ten.
- **New: configuration values for a component.** A component that reads its
  settings through wasi:config, as several of Wassette's examples do, could not
  load. A new capability, `config`, gives it the keys and values it may read.
  Without it, such a component is still refused when you load it.
- **New: refused HTTP requests are counted.** A registry's counters now
  include the HTTP requests its components made that their capabilities
  refused. Before, only an observer heard of them.
- **Toolchain costs measured again on erlang_wasm 0.17**, with Go, TinyGo and
  two of Wassette's examples added. The costs already listed did not move.
- **The README's warning reads as a warning on HexDocs** instead of starting
  with a literal marker.

Requires Erlang/OTP 29 and erlang_wasm 0.17.

## 0.1.1

wasm_tools now runs on erlang_wasm 0.16, so an application on erlang_wasm 0.16
can use it. Nothing changes in your code.

- **erlang_wasm 0.16.** 0.1.0 accepted only erlang_wasm 0.15, so Mix refused a
  project that also used erlang_wasm 0.16, and rebar3 picked 0.15 without
  saying so. 0.1.1 requires 0.16. If your application stays on erlang_wasm
  0.15, stay on wasm_tools 0.1.0; erlang_wasm 0.16 changes nothing in its API.
- **Costs measured again on erlang_wasm 0.16.** The benchmarks and the cost of
  each checked toolchain are measured again, on another machine; the pages give
  the earlier figures where they moved.
- **Two guide examples fixed.** They read the number of calls in progress right
  after a call returned, which can still count that call for a moment.

Requires Erlang/OTP 29 and erlang_wasm 0.16.

## 0.1.0

The first release: load WebAssembly components and call their functions from
Erlang and Elixir, and expose them to MCP clients.

- **Call a component without writing its types.** wasm_tools reads a
  component's functions, their parameter names and their types from the
  component itself. You call a function with ordinary Erlang values, and a value
  that does not fit its type is refused, by name, before the component runs.
- **Every call is isolated and bounded.** Each call gets a fresh instance in a
  process of its own, with a deadline, limits on work, memory and heap, and a
  cancel. Nothing a call does is seen by the next, and nothing keeps running
  after a deadline, a cancel, or the caller going away.
- **Nothing is granted unless you name it.** A component gets no directory, no
  environment variable and no network by default. You grant directories,
  variables, and HTTP access to host names; a host name that resolves to a
  private or local address is refused.
- **Give a component functions of your application.** A component that imports
  an interface of yours, such as a store or a business rule, gets it from an
  Erlang module or function, typed by the component's own declaration.
- **Manage many components.** Registries hold tools from several components
  under names you choose, in your supervision tree, with a bound on concurrent
  calls, counters, and a hook for your monitoring, which also hears of each
  HTTP request a component was refused.
- **JSON Schema for every function**, and conversion between JSON and native
  values, with large integers and bytes handled without loss.
- **Expose tools to MCP clients** through barrel_mcp 4.9 or later, with schemas,
  descriptions you choose, cancel and deadlines. The tools belong to their
  registry, so they leave MCP when the registry removes them or stops, and they
  never replace a tool your application registered.
- **Components from Rust, Python and JavaScript.** Components built with Rust,
  componentize-py and componentize-js were checked; the features page lists the
  versions and what each call costs.

Requires Erlang/OTP 29 and erlang_wasm 0.15.1.
