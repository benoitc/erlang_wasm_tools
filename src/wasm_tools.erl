-module(wasm_tools).
-moduledoc """
Load WebAssembly components and call their exports as tools.

You give `wasm_tools` a component, the `.wasm` file a Component Model toolchain
builds (`cargo build --target wasm32-wasip2`, `wasm-tools component new`, and
others). It reads the component's own types, so you never write a signature:
each exported function becomes a tool you call with native Erlang values, and
that you can describe with a JSON Schema or expose through MCP.

```erlang
{ok, Calc} = wasm_tools:load({file, "calculator.wasm"}),
{ok, 42} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 20, <<"b">> => 22}),
ok = wasm_tools:unload(Calc).
```

Use it instead of erlang_wasm's `wasm_component` directly when you want the
types read for you, a fresh instance per call with a deadline and a cancel,
capabilities granted by name, or several components managed together. Use
`wasm_component` when you need the instance itself: resources across calls,
streams, or control over instantiation.

- A loaded component is a value you can pass to any process. Its compiled code
  is kept by a small holder process that belongs to the process that loaded
  it; `unload/1`, or that process exiting, releases it.
- Every call gets a fresh instance, in a process of its own, with the limits of
  the component (`wasm_tools_policy`). Nothing a call does is seen by the next.
- Arguments are a map keyed by parameter name. Values are erlang_wasm's:
  records are maps with binary keys, variants `{Case, Payload}`, enums and
  flags binaries, options `none | {some, V}`, results `{ok, V} | {error, E}`,
  `list<u8>` a binary, a char an integer.
- Errors are maps `#{class, kind, msg, ctx}`. `class` is one of `invalid`,
  `link`, `argument`, `trap`, `exhaustion`, `timeout`, `cancelled`,
  `overloaded`, and `store` for a registry's store.

This module is the one you call. With `wasm_tools_host`, `wasm_tools_json`,
`wasm_tools_mcp`, the store and fetcher behaviours (`wasm_tools_store`,
`wasm_tools_fetch`) and `wasm_tools_store_dir` it is the supported API; the
other modules are internal.
The design is in `docs/design.md`.
""".

-export([inspect/1, load/1, load/2, unload/1]).
-export([start_link/1, child_spec/1, stop/1, add/3, remove/2, remove/3, stats/1]).
-export([call/3, call/4, start_call/4, await/2, cancel/1]).
-export([describe/2, list/1, schema/2, check/3]).
-export([authorize/2]).
-export([install/3, uninstall/2, components/1, component/2, grant/3, revoke/3, reset/2,
         policy/2, provision/3]).

-export_type([component/0, registry/0, target/0, error/0, http_request/0]).

-type component() :: wasm_tools_component:component().
-type registry() :: wasm_tools_registry:registry().
-doc "What a call names a tool in: one component, or a registry.".
-type target() :: component() | registry().
-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.
-doc """
An outbound HTTP request as the `http` capability sees it: before the host
name is resolved, and again with the `address` it resolved to.
""".
-type http_request() :: #{scheme := binary(), host := binary(),
                          port := inet:port_number(), address => inet:ip_address()}.

%%% ----------------------------------------------------------- components ---

-doc """
What a component exports and imports, read without running it: each export
with its tool name, parameters, result and whether it can be called; each
import with what would provide it. See `wasm_tools_component:inspect/1`.
""".
-spec inspect(wasm_tools_component:source()) -> {ok, map()} | {error, error()}.
inspect(Source) ->
    wasm_tools_component:inspect(Source).

-doc "Load a component with no capability and the untrusted limits.".
-spec load(wasm_tools_component:source()) -> {ok, component()} | {error, error()}.
load(Source) ->
    load(Source, #{}).

-doc """
Load a component.

Options:
- `capabilities`: what it may reach, nothing by default (`wasm_tools_policy`);
- `limits`: `untrusted` (the default), `trusted`, or a map over `untrusted`;
- `host`: `#{Interface => Handler}`, the host interfaces it imports
  (`wasm_tools_host`);
- `meta`: `#{ToolName => #{title, description, annotations}}`, what you say
  about each tool, for MCP;
- `owner`: the process its holder belongs to, the caller by default;
- `observer`: called with `[wasm_tools, load, stop]` and, for its calls, the
  call events and `[wasm_tools, http, denied]` (`wasm_tools_call`);
- `sha256`: the digest the bytes must have, in hex;
- `max_bytes`: the largest component accepted, 64 MiB by default;
- `snapshot`: `true` to take an image of the component once it has started,
  which each call then restores instead of instantiating; `false` by default.
  It pays for a component whose start is costly, such as one built by TinyGo or
  Go; a component that imports a host interface is refused with
  `kind := not_snapshottable`.

A component whose imports are not all provided does not load.
""".
-spec load(wasm_tools_component:source(), map()) -> {ok, component()} | {error, error()}.
load(Source, Opts) ->
    wasm_tools_component:load(Source, Opts).

-doc """
Release a component's compiled code. A call to it afterwards answers
`#{class := link, kind := unloaded}`; calls already running finish.
""".
-spec unload(component()) -> ok.
unload(Component) ->
    wasm_tools_component:unload(Component).

%%% ----------------------------------------------------------- registries ---

-doc """
Start a registry, linked to the caller. Options: `name` (registered locally),
`max_concurrency` (calls at once, `infinity` by default), `observer`; and for
installed components, `store` (`{Module, Opts}`, `wasm_tools_store`), whose
components come back when the registry starts, `strict` (a component that does
not come back stops the start), `fetch` (a `wasm_tools_fetch` module) and
`ceiling` (the most a grant may give, `wasm_tools_grant`). See
`wasm_tools_registry`.
""".
-spec start_link(wasm_tools_registry:opts()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    wasm_tools_registry:start_link(Opts).

-doc "A child spec for a registry in your supervision tree.".
-spec child_spec(wasm_tools_registry:opts()) -> supervisor:child_spec().
child_spec(Opts) ->
    wasm_tools_registry:child_spec(Opts).

-doc "Stop a registry: its calls stop and the components it kept are released.".
-spec stop(registry()) -> ok.
stop(Registry) ->
    wasm_tools_registry:stop(Registry).

-doc """
Add a component's exports to a registry as tools, and return their names.

Options: `namespace` (each name becomes `Namespace_Name`), `exports` (the
exports to add, by export or tool name; every callable one by default). A name
that collides refuses the whole `add` with `kind := name_conflict`.
""".
-spec add(registry(), component(), map()) -> {ok, [binary()]} | {error, error()}.
add(Registry, Component, Opts) ->
    wasm_tools_registry:add(Registry, Component, Opts).

-doc "Remove tools from a registry. Calls running on them finish.".
-spec remove(registry(), [binary()]) -> ok.
remove(Registry, Names) ->
    wasm_tools_registry:remove(Registry, Names).

-doc "Remove tools; with `#{kill => true}`, calls running on them are stopped.".
-spec remove(registry(), [binary()], map()) -> ok.
remove(Registry, Names, Opts) ->
    wasm_tools_registry:remove(Registry, Names, Opts).

-doc """
A registry's counters: `active`, `tools`, `calls`, `ok`, `rejected`,
`http_denied` (HTTP requests its components made that their capabilities
refused), and `errors` by class.
""".
-spec stats(registry()) -> map().
stats(Registry) ->
    wasm_tools_registry:stats(Registry).

%%% -------------------------------------------------- installed components ---

-doc """
Install a component into a registry: its exports become tools named
`Id_tool`, and with a store it comes back when the registry starts again.

`Source` is `{file, Path}`, `{binary, Bytes}`, or `{url, URL}` and
`{oci, Reference}` through the registry's fetcher. Options: `id` (made from
the source when left out), `capabilities`, `limits` and `meta` as for
`load/2`, `exports` as for `add/3`, `sha256`, `max_bytes`, `replace` and
`fetch_opts`. Capabilities beyond the registry's ceiling are refused with
`kind := beyond_ceiling`; an id already installed, without `replace => true`,
with `kind := name_conflict`.
""".
-spec install(registry(), wasm_tools_component:source() | wasm_tools_fetch:source(), map()) ->
          {ok, #{id := binary(), tools := [binary()]}} | {error, error()}.
install(Registry, Source, Opts) ->
    wasm_tools_install:install(Registry, Source, Opts).

-doc "Uninstall a component: its tools go, and so does its entry in the store.".
-spec uninstall(registry(), binary()) -> ok | {error, error()}.
uninstall(Registry, Id) ->
    wasm_tools_registry:uninstall(Registry, Id).

-doc """
The installed components, each as `#{id, tools, source, digest, size,
installed_at, capabilities, limits, exports}`.
""".
-spec components(registry()) -> {ok, [map()]}.
components(Registry) ->
    wasm_tools_registry:components(Registry).

-doc "One installed component, as `components/1` gives it.".
-spec component(registry(), binary()) -> {ok, map()} | {error, error()}.
component(Registry, Id) ->
    wasm_tools_registry:component(Registry, Id).

-doc """
Grant an installed component something more: a mount, a variable, a
configuration value, a host, a network grant or limits
(`wasm_tools_grant`). The next call has it; a call already running keeps what
it started with. Answers the component's capabilities and limits after the
grant. Beyond the ceiling is `kind := beyond_ceiling`.
""".
-spec grant(registry(), binary(), wasm_tools_grant:grant() | term()) ->
          {ok, map()} | {error, error()}.
grant(Registry, Id, Grant) ->
    wasm_tools_registry:change(Registry, Id, {grant, Grant}).

-doc """
Take something back from an installed component, from its next call on. A
revoke that leaves the component without an import it needs is refused with
`kind := missing_import`.
""".
-spec revoke(registry(), binary(), wasm_tools_grant:revoke() | term()) ->
          {ok, map()} | {error, error()}.
revoke(Registry, Id, What) ->
    wasm_tools_registry:change(Registry, Id, {revoke, What}).

-doc "Take everything back: no capability, and the `untrusted` limits.".
-spec reset(registry(), binary()) -> {ok, map()} | {error, error()}.
reset(Registry, Id) ->
    wasm_tools_registry:change(Registry, Id, reset).

-doc "An installed component's capabilities and limits.".
-spec policy(registry(), binary()) -> {ok, map()} | {error, error()}.
policy(Registry, Id) ->
    case wasm_tools_registry:component(Registry, Id) of
        {ok, Info} -> {ok, maps:with([capabilities, limits], Info)};
        {error, _} = E -> E
    end.

-doc """
Install a list of components, replacing those already there: what a host
does at start from its own manifest. Each entry is a map with `source` and
the options of `install/3`. `on_error => stop` (the default) ends at the
first failure; `continue` tries them all. See `wasm_tools_install`.
""".
-spec provision(registry(), [map()], map()) -> {ok, map()} | {error, error()}.
provision(Registry, Entries, Opts) ->
    wasm_tools_install:provision(Registry, Entries, Opts).

%%% ---------------------------------------------------------------- calls ---

-doc "Call a tool with no options.".
-spec call(target(), binary(), map()) -> {ok, term()} | {error, error()}.
call(Target, Name, Args) ->
    call(Target, Name, Args, #{}).

-doc """
Call a tool and wait for its result.

`Name` is the tool's name, or for a component the export's full name.
Options: `timeout` and `limits` (each can only lower the component's own),
`context` (handed to host interfaces), `observer`.

A function returning `result<T, E>` answers `{ok, {ok, T}}` or
`{ok, {error, E}}`: the call worked, and the function said which.
""".
-spec call(target(), binary(), map(), map()) -> {ok, term()} | {error, error()}.
call(Target, Name, Args, Opts) ->
    case resolve(Target, Name) of
        {ok, Tool, CallOpts} -> wasm_tools_call:call(Tool, Args, merge(CallOpts, Opts));
        {error, _} = E -> E
    end.

-doc """
Start a call and return at once, with a job to `await/2` or `cancel/1` from
the same process. The call stops if that process exits.
""".
-spec start_call(target(), binary(), map(), map()) ->
          {ok, wasm_tools_call:job()} | {error, error()}.
start_call(Target, Name, Args, Opts) ->
    case resolve(Target, Name) of
        {ok, Tool, CallOpts} -> wasm_tools_call:start(Tool, Args, merge(CallOpts, Opts));
        {error, _} = E -> E
    end.

-doc """
Wait for a call started with `start_call/4`. When `Timeout` runs out, the call
keeps running: wait again or cancel it.
""".
-spec await(wasm_tools_call:job(), timeout()) -> {ok, term()} | {error, error()}.
await(Job, Timeout) ->
    wasm_tools_call:await(Job, Timeout).

-doc """
Stop a call. Returns once its process is gone and leaves no message behind; a
cancelled call is not awaited.
""".
-spec cancel(wasm_tools_call:job()) -> ok | {error, error()}.
cancel(Job) ->
    wasm_tools_call:cancel(Job).

%%% ---------------------------------------------------------- definitions ---

-doc """
One tool's definition: `name`, `export`, `interface`, `func`, `params`,
`result`, `callable` and `meta`.
""".
-spec describe(target(), binary()) -> {ok, map()} | {error, error()}.
describe(Target, Name) ->
    case wasm_tools_component:is_component(Target) of
        true -> wasm_tools_component:def(Target, Name);
        false -> wasm_tools_registry:describe(Target, Name)
    end.

-doc """
Every export of a component, or every tool of a registry, as `describe/2`
gives them.
""".
-spec list(target()) -> {ok, [map()]}.
list(Target) ->
    case wasm_tools_component:is_component(Target) of
        true -> {ok, wasm_tools_component:defs(Target)};
        false -> wasm_tools_registry:list(Target)
    end.

-doc """
The JSON Schemas of a tool: `#{input := Schema, output := Schema | undefined}`.
See `wasm_tools_json` for the mapping. A type with no JSON form, such as an
option of an option, is an error.
""".
-spec schema(target(), binary()) ->
          {ok, #{input := map(), output := map() | undefined}} | {error, error()}.
schema(Target, Name) ->
    case describe(Target, Name) of
        {ok, #{callable := true} = Def} -> wasm_tools_json:schema(Def);
        {ok, #{callable := {false, Why}, export := Export}} ->
            {error, #{class => invalid, kind => not_callable,
                      msg => <<"this export cannot be called as a tool">>,
                      ctx => #{export => Export, reason => Why}}};
        {error, _} = E -> E
    end.

-doc """
Check arguments as a call would, without calling: `ok`, or the argument error
the call would answer.
""".
-spec check(target(), binary(), map()) -> ok | {error, error()}.
check(Target, Name, Args) ->
    case describe(Target, Name) of
        {ok, #{callable := true} = Def} -> wasm_tools_call:check(Def, Args);
        {ok, #{export := Export, callable := {false, Why}}} ->
            {error, #{class => invalid, kind => not_callable,
                      msg => <<"this export cannot be called as a tool">>,
                      ctx => #{export => Export, reason => Why}}};
        {error, _} = E -> E
    end.

%%% --------------------------------------------------------- capabilities ---

-doc """
What a component's `http` capability decides for one request: `allow` or
`deny`. Nothing runs: use it to check a grant, or to explain a request the
component saw refused.

These are two checks, as the component's request meets them: ask with
`#{scheme, host, port}` for the request before its name is resolved, and with
`address` added for the address the name resolved to. The request goes out
only when both answer `allow`. A name passes when it matches a host you
granted, on that host's port (the scheme's default, 80 or 443, when you gave
none); an address passes when it is public, or when you granted it as a
literal address. A component loaded without `http` denies every request.
""".
-spec authorize(component(), http_request()) -> allow | deny.
authorize(Component, Request) ->
    wasm_tools_policy:authorize(wasm_tools_component:policy(Component), Request).

%%% -------------------------------------------------------------- helpers ---

resolve(Target, Name) ->
    case wasm_tools_component:is_component(Target) of
        true -> resolve_component(Target, Name);
        false -> wasm_tools_registry:checkout(Target, Name)
    end.

resolve_component(Component, Name) ->
    case wasm_tools_component:def(Component, Name) of
        {ok, #{name := ToolName} = Def} ->
            Label = case ToolName of undefined -> Name; _ -> ToolName end,
            case wasm_tools_component:tool(Component, Def, Label) of
                {ok, Tool} ->
                    Opts = case wasm_tools_component:observer(Component) of
                               undefined -> #{};
                               Observer -> #{observer => Observer}
                           end,
                    {ok, Tool, Opts};
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

%% The call's own options over the target's, except the observer: the
%% target's (a registry's keeps its counters) runs first, then the call's.
merge(TargetOpts, CallOpts) ->
    Merged = maps:merge(TargetOpts, CallOpts),
    case {maps:find(observer, TargetOpts), maps:find(observer, CallOpts)} of
        {{ok, A}, {ok, B}} when A =/= B ->
            Merged#{observer := fun(E, M, Meta) -> A(E, M, Meta), B(E, M, Meta) end};
        _ ->
            Merged
    end.
