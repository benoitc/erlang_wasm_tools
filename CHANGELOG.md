# Changelog

## 0.3.0

wasm_tools can now be the core of a host like Wassette. Components you install
stay installed across restarts, you can change what each one may reach while
it runs, and MCP clients can load and grant components with Wassette's own
tools, never past the limits you set.

- **New: install components into a registry.** An installed component has an
  id that prefixes its tools, so two components never clash. A store keeps it
  with what it was granted, and the registry installs it again when it starts.
  A store that keeps them in a directory comes with the library, and you can
  write your own. A component can come from a file, from bytes, or from a URL
  or an OCI registry through a fetcher you provide.
- **New: change what a component may reach while it runs.** Grant or take back
  a directory, a variable, a configuration value, a host or its limits. The
  next call has the change; a call already running keeps what it started with.
- **New: a ceiling for grants.** Give a registry the most any grant may reach,
  and a grant past it is refused. A directory path that climbs out of an
  allowed directory is never inside it.
- **New: install a list of components at once**, as a host does from its own
  list at start.
- **New: snapshots.** A component can be started once, and each call reuses
  that started state instead of starting it again. Calls become six to eight
  times faster for Go and TinyGo components, faster for JavaScript, and a sixth
  faster for Python. It changes little for components that already answer in
  under a millisecond, and it is off by default.
- **New: Wassette's management tools over MCP.** An MCP client can load
  components, list them, read their policy, and grant or revoke permissions,
  with the same twelve tools Wassette offers, so a client written for Wassette
  works unchanged. They are off until you turn them on, and they need a ceiling
  and a list of the sources a client may load from. A variable's value comes
  from your application, never from the client or from the server's own
  environment.
- **New: an example host** that puts these together and acts as its own MCP
  client.
- **Changed: a call's process starts with a larger heap**, 256 KiB instead of
  128 KiB. A call that passes a small record had become about 20% slower with
  erlang_wasm 0.17 and is now faster than before it, at the price of a few percent
  of throughput when many calls run at once. You can set the old value for a
  component.
- **Benchmarks measured again on erlang_wasm 0.18.1.**

Requires Erlang/OTP 29 and erlang_wasm 0.18.1, which fixes restoring a snapshot
of a Python component. A project that stays on erlang_wasm 0.17 stays on
wasm_tools 0.2.0.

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
