# erlang_wasm_tools

Load WebAssembly components and call their exports as tools from Erlang, Elixir
and MCP.

You write a function once, in any language that builds a WebAssembly
component, and call it from your application with native Erlang values: no
type declarations, no server to run, no glue code. The same tools can be
exposed to MCP clients, such as AI agents, through
[barrel_mcp](https://github.com/barrel-platform/barrel_mcp).

The repository is `erlang_wasm_tools`, the OTP application `wasm_tools`, and the
Hex package `erlang_wasm_tools`, so it is not mistaken for the Bytecode Alliance
`wasm-tools` CLI. It runs on [erlang_wasm](https://github.com/benoitc/erlang_wasm),
a WebAssembly runtime written in Erlang: no native runtime, no ports.

<!-- check: run -->
```erlang
{ok, Calc} = wasm_tools:load({file, "test/fixtures/component/calculator.component.wasm"}),
{ok, 42} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 20, <<"b">> => 22}),
{ok, #{input := _InputSchema}} = wasm_tools:schema(Calc, <<"add">>),
ok = wasm_tools:unload(Calc).
```

## When to use it

Use `wasm_tools` when you want to:

- call a component's functions without writing their types: it reads them from
  the component;
- run each call in a fresh instance with a deadline, a cancel and limits on
  fuel, memory and heap;
- grant a component a directory, some variables or some hosts by name, and
  nothing else;
- give a component functions of your application (host interfaces);
- manage many components together, bound how many calls run at once, and count
  them;
- expose components to MCP clients.

Use erlang_wasm's `wasm_component` directly when you need the instance itself:
resources that live across calls, streams, or control over instantiation.

## Install

rebar3:

```erlang
{deps, [{wasm_tools, "~> 0.1", {pkg, erlang_wasm_tools}}]}.
```

Mix:

```elixir
{:wasm_tools, "~> 0.1", hex: :erlang_wasm_tools}
```

Add `barrel_mcp` (4.9 or later) as well if you expose tools through MCP.
wasm_tools needs Erlang/OTP 29 or later.

## Supported API

You call four modules. Their documented functions, types and callbacks are the
supported API:

| module | use it to |
| --- | --- |
| `wasm_tools` | inspect, load and call components, manage registries, get schemas, check arguments, and ask what an `http` grant decides (`authorize/2`) |
| `wasm_tools_host` | implement a host interface (the behaviour) |
| `wasm_tools_json` | get JSON Schemas, and convert JSON to native values and back |
| `wasm_tools_mcp` | expose tools to MCP clients (`register/2`, `unregister/1`) |

`wasm_tools_component`, `wasm_tools_call`, `wasm_tools_policy` and
`wasm_tools_registry` are internal, and so is any function without
documentation. Their pages explain options the API takes, such as the
capabilities and limits in `wasm_tools_policy`, but do not call them: they can
change in any release.

## Read next

| to | read |
| --- | --- |
| call a component in five minutes | [Quick start](docs/quick-start.md) |
| build a component | [Write your first component](docs/first-component.md) |
| call one component | [Call a component](docs/call-a-component.md) |
| manage many, in your supervision tree | [Registries](docs/registries.md) |
| decide what a component may reach | [Capabilities and security](docs/capabilities.md) |
| give it functions of your application | [Host interfaces](docs/host-interfaces.md) |
| know who owns what, and what stops when | [Lifecycle](docs/lifecycle.md) |
| expose tools to AI agents | [MCP](docs/mcp.md) |
| use it from Elixir | [Elixir](docs/elixir.md) |
| watch it in production | [Observability](docs/observability.md) |
| send and receive JSON | [JSON mapping](docs/json.md) |
| know what is supported | [Features](docs/features.md) |
| know what a call costs | [Benchmarks](docs/benchmarks.md) |
| change the library | [Architecture](docs/architecture.md), [Contributing](CONTRIBUTING.md) |

## License

Apache-2.0.
