# Lifecycle

This page says who owns a component, a registry and a call, and what stops when
something goes away. Read it when you embed wasm_tools in an application that
loads, replaces or exposes components while it runs.

## A component belongs to the process that loaded it

`load/2` returns a value you can pass to any process. Its compiled code is kept
by a small *holder* process, which belongs to the process that loaded it, as an
ETS table does:

- `unload/1` stops the holder;
- the loading process exiting stops it too;
- `owner => Pid` at load gives it to another process.

After that, a call answers `#{class := link, kind := unloaded}`. Calls already
running finish: each has its own instance.

<!-- check: run -->
```erlang
{ok, _} = application:ensure_all_started(wasm_tools),
{ok, Calc} = wasm_tools:load({file, "test/fixtures/component/calculator.component.wasm"}),
ok = wasm_tools:unload(Calc),
wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}).
%% => {error, #{class := link, kind := unloaded}}
```

Load components when your application starts and keep them: erlang_wasm loads at
most 50 modules a second on a node, and a load past that answers
`#{class := overloaded, kind := load_rate_exceeded}`.

## A registry keeps its own copy

`wasm_tools:add/3` gives the registry a holder of its own, owned by the registry
process. The process that loaded the component can unload it; the registry's
tools keep working until they are removed or the registry stops.

## A call runs in two processes of its own

```text
caller ──> runner
   └─────> watchdog ──(monitors, then starts)──> runner
```

- The **runner** makes a fresh instance, calls the function, destroys the
  instance and answers the caller. The caller spawns it, and it waits for the
  watchdog before it starts; if the caller dies first, it goes away.
- The **watchdog** starts the runner and is the only process that kills it: at
  the deadline, on `cancel/1`, when the caller exits, or when the registry
  stops. It tells the caller why.
- The caller is never linked to either: a runner that dies is an error value,
  never an exit signal for the caller.
- The runner traps exits, so a process linked to it (an HTTP connection the
  server closed, say) cannot end the call.

| when | the call |
| --- | --- |
| it returns | answers `{ok, Value}` or `{error, Error}` |
| its deadline passes | is killed; `{error, #{class := timeout}}` |
| `cancel/1` | is killed; `cancel/1` returns once it is gone |
| its caller exits | is killed |
| its heap passes `max_heap_words` | is killed; `{error, #{class := exhaustion, kind := heap_limit}}` |
| its registry stops | is killed; `{error, #{class := cancelled, kind := registry_down}}` |
| its tool is removed | finishes, unless removed with `kill => true` |

## Replacing a component

To move a registry to a new version of a component, add the new one under new
names (or another namespace), switch your callers, then remove the old names.
Calls running on the old version finish on it.

## An installed component belongs to its registry

`wasm_tools:install/3` loads the component in your process, then hands it to
the registry, which keeps the only holder. Your process can exit: the component
stays until `uninstall/2` or until the registry stops. A grant, a revoke, a
reset, a replace and an uninstall each happen in one registry call, so a call
sees the component before or after the change, never half of it.

| when | calls already running | the next call |
| --- | --- | --- |
| `grant/3`, `revoke/3`, `reset/2` | keep the capabilities they started with | has the new ones |
| an install with `replace => true`, or `load-component` with the same id | finish on the old component | runs the new one, with the grants it was installed with |
| `uninstall/2` | finish | answers `#{class := link, kind := unknown_tool}` |
| the registry stops | are killed | |
| a registry starts with the same store | | finds every stored component, with its grants |

The MCP management tools belong to the registry too: they go when it stops,
with the tools it exposed.

## A snapshot image lives with its holder

A component loaded or installed with `snapshot => true` is instantiated once,
and its holder keeps the image each call restores.

- A grant, a revoke or a reset captures a new image, under the new capabilities,
  before the next call can check the component out.
- The image is released with the holder: on `unload/1`, when a registry removes
  or uninstalls the component, or when it stops.
- The store does not keep images. A registry that starts again captures each
  one again as it installs the component, which costs one instantiation each.

## Shutdown

Put registries in your supervision tree (`wasm_tools:child_spec/1`). When your
application stops, each registry stops its calls, releases its components, and
barrel_mcp drops the MCP tools the registry owned.
