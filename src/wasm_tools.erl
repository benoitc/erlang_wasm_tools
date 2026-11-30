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
  `overloaded`.

The design is in `docs/design.md`.
""".

-export([inspect/1, load/1, load/2, unload/1]).
-export([call/3, call/4, start_call/4, await/2, cancel/1]).
-export([describe/2, list/1, schema/2, check/3]).

-export_type([component/0, error/0]).

-type component() :: wasm_tools_component:component().
-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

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
  call events (`wasm_tools_call`);
- `sha256`: the digest the bytes must have, in hex;
- `max_bytes`: the largest component accepted, 64 MiB by default.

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

%%% ---------------------------------------------------------------- calls ---

-doc "Call a tool with no options.".
-spec call(component(), binary(), map()) -> {ok, term()} | {error, error()}.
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
-spec call(component(), binary(), map(), map()) -> {ok, term()} | {error, error()}.
call(Target, Name, Args, Opts) ->
    case resolve(Target, Name) of
        {ok, Tool, CallOpts} -> wasm_tools_call:call(Tool, Args, maps:merge(CallOpts, Opts));
        {error, _} = E -> E
    end.

-doc """
Start a call and return at once, with a job to `await/2` or `cancel/1` from
the same process. The call stops if that process exits.
""".
-spec start_call(component(), binary(), map(), map()) ->
          {ok, wasm_tools_call:job()} | {error, error()}.
start_call(Target, Name, Args, Opts) ->
    case resolve(Target, Name) of
        {ok, Tool, CallOpts} -> wasm_tools_call:start(Tool, Args, maps:merge(CallOpts, Opts));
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
-spec describe(component(), binary()) -> {ok, map()} | {error, error()}.
describe(Target, Name) ->
    wasm_tools_component:def(Target, Name).

-doc "Every export of a component, as `describe/2` gives them.".
-spec list(component()) -> {ok, [map()]}.
list(Component) ->
    {ok, wasm_tools_component:defs(Component)}.

-doc """
The JSON Schemas of a tool: `#{input := Schema, output := Schema | undefined}`.
See `wasm_tools_json` for the mapping. A type with no JSON form, such as an
option of an option, is an error.
""".
-spec schema(component(), binary()) ->
          {ok, #{input := map(), output := map() | undefined}} | {error, error()}.
schema(Target, Name) ->
    case wasm_tools_component:def(Target, Name) of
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
-spec check(component(), binary(), map()) -> ok | {error, error()}.
check(Target, Name, Args) ->
    case resolve(Target, Name) of
        {ok, Tool, _} -> wasm_tools_call:check(Tool, Args);
        {error, _} = E -> E
    end.

%%% -------------------------------------------------------------- helpers ---

resolve(Component, Name) ->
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
