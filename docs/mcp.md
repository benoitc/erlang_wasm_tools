# MCP

This page exposes your tools to MCP clients, such as AI agents and editors,
through [barrel_mcp](https://github.com/barrel-platform/barrel_mcp). The
component needs no MCP code: an MCP call runs exactly as a native call does, in
a fresh instance with the component's limits and capabilities. You need this page
when a model should be able to call your components.

## Add barrel_mcp

wasm_tools does not depend on barrel_mcp: add it yourself, 4.9 or later, and
start it with your application.

```erlang
{deps, [{wasm_tools, "~> 0.2.0", {pkg, erlang_wasm_tools}},
        {barrel_mcp, "~> 4.9"}]}.
```

```erlang
{ok, _} = application:ensure_all_started(barrel_mcp),
{ok, _} = barrel_mcp:start_http_stream(#{port => 9090}).
```

## Expose a registry's tools

```erlang
{ok, Reg} = wasm_tools:start_link(#{name => my_tools}),
Meta = #{<<"add">> => #{title => <<"Add">>,
                        description => <<"Add two integers">>,
                        annotations => #{read_only => true, idempotent => true}}},
{ok, Calc} = wasm_tools:load({file, "calculator.component.wasm"}, #{meta => Meta}),
{ok, _} = wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}),
{ok, Exposed} = wasm_tools_mcp:register(Reg, #{tools => [<<"calc_add">>]}).
```

- The tools belong to the registry: `wasm_tools:remove/2` takes them out of MCP
  before it returns, and when the registry stops barrel_mcp drops them.
- `wasm_tools_mcp:unregister(Exposed)` takes them out of MCP and leaves them in
  the registry.
- `tools` is `all` by default. `scope` registers them for the barrel_mcp
  listeners started with that scope only.

## Expose one component

```erlang
{ok, Exposed} = wasm_tools_mcp:register(Calc, #{namespace => <<"calc">>}).
```

A component registered directly needs a namespace, and its tools belong to the
process that registers them.

## Let clients load components and grant them

Register the management tools when an MCP client should load components and
change what they may reach, as a Wassette client does. They are Wassette's
twelve built-in tools, with the same names, input schemas and JSON answers, so
a client written for Wassette works unchanged. They are off until you register
them, and they need a registry with a ceiling and a list of sources.

```erlang
{ok, Reg} = wasm_tools:start_link(#{name => my_host,
                                    store => {wasm_tools_store_dir, #{dir => "/var/lib/my_host"}},
                                    ceiling => #{env => [<<"API_KEY">>],
                                                 http => [<<"*.example.org">>],
                                                 filesystem => [{"/srv/data", read_only}]}}),
{ok, _} = wasm_tools_mcp:register(Reg, #{}),
Secrets = #{<<"API_KEY">> => <<"...">>},
{ok, Mgmt} = wasm_tools_mcp:register_management(
               Reg, #{sources => [<<"file:///srv/components/*">>,
                                  <<"oci://ghcr.io/microsoft/*">>],
                      env => fun(_Id, Name) -> maps:find(Name, Secrets) end}).
```

| tool | what it does here |
| --- | --- |
| `load-component` | installs the component at `path` (`file://`, `oci://` or `https://`, matching one of `sources`), replacing one with the same id, and exposes its tools |
| `unload-component` | uninstalls it and takes its tools out of MCP |
| `list-components` | the installed components, with their tools' schemas |
| `search-components` | your `catalog`, ranked by the query |
| `get-policy` | where a component came from and what it may reach, without the values of its variables |
| `grant-storage-permission`, `grant-network-permission`, `grant-environment-variable-permission` | a mount, an `http` host, a variable, each within the ceiling |
| the three `revoke-` tools, `reset-permission` | take them back |

- **The ceiling bounds every grant.** A grant past it is a tool error with
  `"kind": "beyond_ceiling"`, and nothing changes.
- **Sources.** `load-component` refuses a path no pattern matches, and a path
  with a `.` or `..` segment, `%` or `\`. A pattern is one URI, or a prefix
  ending with `/*`. An `oci://` or `https://` path needs the registry's
  [fetcher](install.md#install-from-a-url-or-an-oci-registry).
- **Variables.** A client names a variable; its value comes from your `env`
  fun, only for a name the ceiling allows. Without `env`, such a grant is
  refused with `no_value`. Wassette reads the value from the process
  environment.
- **Tools of loaded components** are exposed in the same `scope`. Components
  that come back from the store when the registry starts are exposed by
  `register/2`, as above.
- `tools` registers some of the twelve only; `catalog`, `load_opts` (options
  for every install, such as `limits` or `snapshot`) and `timeout` are
  optional. `wasm_tools_mcp:unregister(Mgmt)` takes them out of MCP.

`examples/erlang/example_host.erl` puts such a host together and acts as its
client.

## What clients see

| MCP | comes from |
| --- | --- |
| `name` | the tool's name in the registry, or `Namespace_Name` |
| `inputSchema`, `outputSchema` | the component's types ([JSON mapping](json.md)) |
| `title`, `description` | the `meta` you gave at load; never the component itself |
| `annotations` | `meta`'s `read_only`, `destructive`, `idempotent`, `open_world`; `openWorldHint` is `true` when the component may reach the network |

A name barrel_mcp already has, a native tool of your application for instance,
is never replaced: `register/2` answers
`{error, #{kind := name_conflict}}` and registers nothing.

## What a call answers

| the call | MCP result |
| --- | --- |
| returns a value | `structuredContent` `{"result": V}`, and the same JSON as text |
| returns a WIT `err` | `isError: true`, the error value as JSON text |
| has an argument that does not fit | `isError: true`, the reason |
| traps, runs out of a limit, passes its deadline | `isError: true`, a short reason |
| is cancelled by the client | stopped at once |

barrel_mcp's own timeout is set past the tool's deadline, so the tool answers
with its own timeout error first.

## Who may call

barrel_mcp's auth providers decide who sees and who may call each tool
(`visible/4`, applied to `tools/call` too since 4.9.0). A tool that one listener
should serve and another not goes in a `scope`.

## Notes

- barrel_mcp must be started before `register/2`; without it the answer is
  `{error, #{kind := barrel_mcp_not_started}}`, and without barrel_mcp in the
  release `{error, #{kind := barrel_mcp_unavailable}}`.
- A type with no JSON form (an option of an option) cannot be exposed:
  `register/2` refuses the whole batch and names the export.
