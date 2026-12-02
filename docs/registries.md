# Registries

A registry holds tools from several components under names you choose, in a
process you supervise. You need one when an application manages more than one
component, wants a bound on concurrent calls or counters, or exposes tools
through MCP. For a single component, call it directly
([Call a component](call-a-component.md)).

## Start one in your supervision tree

```erlang
init([]) ->
    Children = [wasm_tools:child_spec(#{name => my_tools, max_concurrency => 64})],
    {ok, {#{strategy => one_for_one}, Children}}.
```

Or from a shell:

<!-- check: run -->
```erlang
{ok, _} = application:ensure_all_started(wasm_tools),
{ok, Reg} = wasm_tools:start_link(#{max_concurrency => 64}),
unlink(Reg).
```

| option | what it does |
| --- | --- |
| `name` | registers the registry locally, so calls can name it |
| `max_concurrency` | calls running at once; past it a call is refused with `overloaded` (`infinity` by default) |
| `observer` | a fun told about every call ([Observability](observability.md)) |

There is no global registry: each one has its own tools, counters and bound.

## Add components

To install components that come back after a restart and whose grants you
change while they run, see [Install components](install.md).

<!-- check: run -->
```erlang
Fixture = fun(N) -> {file, "test/fixtures/component/" ++ N ++ ".component.wasm"} end,
{ok, Calc} = wasm_tools:load(Fixture("calculator")),
wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}).
%% => {ok, [<<"calc_add">>, <<"calc_multiply">>]}
```

- `namespace` prefixes every name with `Namespace_`.
- `exports` picks the functions to add, by export or tool name; every callable
  one by default.
- The registry keeps the component itself: you can unload yours.

Names are computed among the functions you pick. A component that exports two
interfaces named `ops` cannot be added whole, but each can be added on its own:

<!-- check: run -->
```erlang
{ok, Conflict} = wasm_tools:load(Fixture("iface_conflict")),
{error, #{kind := name_conflict}} = wasm_tools:add(Reg, Conflict, #{}),
{ok, [<<"alpha_ops_run">>]} =
    wasm_tools:add(Reg, Conflict, #{namespace => <<"alpha">>,
                                    exports => [<<"example:alpha/ops@1.0.0#run">>]}),
wasm_tools:add(Reg, Conflict, #{namespace => <<"beta">>,
                                exports => [<<"example:beta/ops@1.0.0#run">>]}).
%% => {ok, [<<"beta_ops_run">>]}
```

A name already in the registry is never replaced: the `add` is refused.

## Call

<!-- check: run -->
```erlang
wasm_tools:call(Reg, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}).
%% => {ok, 42}
```

`describe/2`, `list/1`, `schema/2`, `check/3` and `start_call/4` take a registry
as they take a component.

## Count

<!-- check: run -->
```erlang
maps:with([calls, ok, tools], wasm_tools:stats(Reg)).
%% => #{calls := 1, ok := 1, tools := 4}
```

`stats/1` also has `active`, the calls whose process still runs, `rejected`
(calls refused past `max_concurrency`), `http_denied` (HTTP requests the
components' capabilities refused) and `errors`, a count per error class. A
call is counted in `calls` and `ok` before its answer reaches you, but it leaves
`active` a moment after: its watchdog gives its slot back once the runner has
exited.

## Remove

<!-- check: run -->
```erlang
ok = wasm_tools:remove(Reg, [<<"calc_multiply">>]),
wasm_tools:call(Reg, <<"calc_multiply">>, #{<<"a">> => 1, <<"b">> => 2}).
%% => {error, #{class := link, kind := unknown_tool}}
```

- No call starts on a tool once `remove/2` has returned. Calls already running
  finish; `remove(Reg, Names, #{kill => true})` stops them.
- When the last tool of a component is removed, the registry releases it.
- Tools exposed through MCP are taken out of MCP first.

## Stop

<!-- check: run -->
```erlang
ok = wasm_tools:stop(Reg),
ok = wasm_tools:unload(Calc),
ok = wasm_tools:unload(Conflict).
```

When a registry stops, the calls it started stop, the components it kept are
released, and its MCP tools are dropped.
