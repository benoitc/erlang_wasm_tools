-module(wasm_tools_mcp).
-moduledoc """
Expose tools to MCP clients through barrel_mcp.

The same tools you call from Erlang can be called by an MCP client, with no MCP
code in the component and no second execution path: an MCP call runs exactly as
`wasm_tools:start_call/4` does, in a runner of its own, with the component's
limits and capabilities.

```erlang
{ok, Reg} = wasm_tools:start_link(#{}),
{ok, _} = wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}),
{ok, Exposed} = wasm_tools_mcp:register(Reg, #{tools => [<<"calc_add">>]}),
...
ok = wasm_tools_mcp:unregister(Exposed).
```

barrel_mcp (4.9 or later) must be in your release and started; wasm_tools does
not depend on it otherwise.

- **Who owns a tool.** Tools registered from a registry belong to the registry
  process: `wasm_tools:remove/2` takes them out of MCP before it returns, and
  when the registry stops barrel_mcp drops them. Tools registered from a
  component belong to the process that registers them and need a `namespace`.
- **Names.** A registry's tools keep their names. A component's are named as a
  registry names them (`Namespace_Name`). A name barrel_mcp already has, a
  native tool of your application for instance, is refused, never replaced.
  `scope` registers the tools for that barrel_mcp listener scope only.
- **Definitions.** Input and output schemas come from the component's types
  (`wasm_tools_json`). `title`, `description` and `annotations` (`read_only`,
  `destructive`, `idempotent`, `open_world`) come from the `meta` you gave at
  load, never from the component; `openWorldHint` is set when the component
  may reach the network. barrel_mcp's own timeout is set past the tool's
  deadline, so the tool's deadline answers first.
- **Results.** A value is `structuredContent` `{"result": V}`, with the same
  JSON as text. A WIT `err`, an argument that does not fit, a trap, an
  exhausted limit, a deadline or a cancel is a tool error (`isError: true`).
- **Cancel.** A client's cancel stops the call at once: the handler watches for
  barrel_mcp's `{cancel, RequestId}` while it waits.
- **Who may call.** barrel_mcp checks an auth provider's `visible/4` on
  `tools/call` too (its default since 4.9.0).
""".

-export([register/2, register_management/2, unregister/1]).
-export([handle/2]).
-export([register_owned/2, unregister_owned/2, reg_entries/1, reg_name/2]).

%% barrel_mcp is an optional application: these are its functions, absent when
%% a project does not use MCP.
-ignore_xref([{barrel_mcp, reg_tools, 1}, {barrel_mcp, unreg_tools, 2},
              {barrel_mcp, version, 0}]).

-export_type([exposed/0]).

-type exposed() :: #{names := [binary()], owner := pid(),
                     registry := wasm_tools:registry() | undefined,
                     scope := atom() | binary() | undefined}.

-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

%% The oldest barrel_mcp with owners, tool data and batches.
-define(MIN_VERSION, {4, 9, 0}).
%% How often a waiting handler looks for a cancel, in milliseconds.
-define(SLICE, 25).

%%% ------------------------------------------------------------------ api ---

-doc """
Register tools with barrel_mcp.

For a registry: `#{tools => [Name] | all}` (all by default), `scope`.
For a component: `#{namespace := Namespace}`, `exports` (as for
`wasm_tools:add/3`), `scope`.
""".
-spec register(wasm_tools:target(), map()) -> {ok, exposed()} | {error, error()}.
register(Target, Opts) when is_map(Opts) ->
    case available() of
        ok ->
            case wasm_tools_component:is_component(Target) of
                true -> register_component(Target, Opts);
                false -> wasm_tools_registry:mcp_register(Target, maps:get(tools, Opts, all),
                                                          maps:get(scope, Opts, undefined))
            end;
        {error, _} = E ->
            E
    end;
register(_Target, Opts) ->
    {error, err(invalid, bad_option, <<"MCP options are a map">>, #{got => Opts})}.

-doc """
Register the management tools of a registry: Wassette's built-in tools, under
the same names and input schemas, so an MCP client can load components and
change what they may reach.

The registry must have a `ceiling`: no grant made through these tools goes
past it. Options:

- `sources` (required): the sources `load-component` accepts, as URIs:
  `file:///srv/components/*`, `oci://ghcr.io/microsoft/*`,
  `https://example.com/c/*`, or one exact URI. A `*` comes last, after a `/`.
- `tools`: `all` (the default) or a list of the tool names.
- `scope`: the barrel_mcp listener scope, as for `register/2`.
- `env`: `fun((Id, Name) -> {ok, Value} | error)`, where a variable granted
  through `grant-environment-variable-permission` gets its value. Without it
  such a grant is refused: a value never comes from the client.
- `catalog`: what `search-components` lists, `[#{name, description, uri}]`.
- `load_opts`: options given to every install, such as `limits` or `snapshot`.
- `timeout`: how long a management call may take, 120000 ms by default.

See `wasm_tools_manage` for each tool.
""".
-spec register_management(wasm_tools:registry(), map()) -> {ok, exposed()} | {error, error()}.
register_management(Registry, Opts) when is_map(Opts) ->
    maybe
        ok ?= available(),
        {ok, Names} ?= wasm_tools_manage:names(maps:get(tools, Opts, all)),
        {ok, Checked} ?= wasm_tools_manage:check_opts(Opts),
        wasm_tools_registry:mcp_management(Registry, Names, Checked)
    end;
register_management(_Registry, Opts) ->
    {error, err(invalid, bad_option, <<"MCP options are a map">>, #{got => Opts})}.

-doc "Take tools out of MCP. Only the tools the owner registered are removed.".
-spec unregister(exposed()) -> ok.
unregister(#{names := Names, owner := Owner, registry := Registry, scope := Scope}) ->
    case Registry of
        undefined -> unregister_owned([{N, Scope} || N <- Names], Owner);
        _ -> wasm_tools_registry:mcp_unregister(Registry, Names)
    end.

%%% ----------------------------------------------------------- registering ---

register_component(Component, Opts) ->
    case maps:find(namespace, Opts) of
        {ok, NS} when is_binary(NS) ->
            case wasm_tools_component:select(Component, maps:get(exports, Opts, all), NS) of
                {ok, Named} ->
                    Policy = wasm_tools_component:policy(Component),
                    Holder = wasm_tools_component:holder(Component),
                    Scope = maps:get(scope, Opts, undefined),
                    Infos = [{Name, Def, Policy, {component, Holder, Export}}
                             || {Name, #{export := Export} = Def} <- Named],
                    case register_owned(Infos, Scope) of
                        {ok, Names} ->
                            {ok, #{names => Names, owner => self(), registry => undefined,
                                   scope => Scope}};
                        {error, _} = E ->
                            E
                    end;
                {error, _} = E ->
                    E
            end;
        _ ->
            {error, err(invalid, bad_option,
                        <<"a component registered directly needs a namespace">>, #{})}
    end.

-doc false.
%% Register `{Name, Def, Policy, Data}' tools, owned by the calling process,
%% in one barrel_mcp batch: all of them or none.
-spec register_owned([{binary(), map(), wasm_tools_policy:policy(), term()}],
                     atom() | binary() | undefined) ->
          {ok, [binary()]} | {error, error()}.
register_owned(Infos, Scope) ->
    try
        Entries = [{reg_name(Scope, Name), ?MODULE, handle, tool_opts(Def, Policy, Data)}
                   || {Name, Def, Policy, Data} <- Infos],
        case reg_entries(Entries) of
            ok -> {ok, [Name || {Name, _, _, _} <- Infos]};
            {error, _} = E -> E
        end
    catch
        throw:{json, E1} -> {error, E1}
    end.

-doc false.
%% barrel_mcp's `reg_tools/1', its refusals made error values.
-spec reg_entries([{term(), module(), atom(), map()}]) -> ok | {error, error()}.
reg_entries(Entries) ->
    try barrel_mcp:reg_tools(Entries) of
        ok ->
            ok;
        {error, {RegName, {name_taken, _}}} ->
            {error, err(invalid, name_conflict,
                        <<"barrel_mcp already has a tool of that name">>,
                        #{name => RegName})};
        {error, Why} ->
            {error, err(invalid, mcp_refused, <<"barrel_mcp refused the tools">>,
                        #{reason => Why})}
    catch
        exit:{noproc, _} -> {error, not_started()}
    end.

-doc false.
-spec unregister_owned([{binary(), atom() | binary() | undefined}], pid()) -> ok.
unregister_owned(Names, Owner) ->
    try barrel_mcp:unreg_tools([reg_name(S, N) || {N, S} <- Names], Owner)
    catch exit:{noproc, _} -> ok
    end.

-doc false.
-spec reg_name(atom() | binary() | undefined, binary()) -> term().
reg_name(undefined, Name) -> Name;
reg_name(Scope, Name) -> {Scope, Name}.

tool_opts(#{export := Export} = Def, Policy, Data) ->
    Schemas = case wasm_tools_json:schema(Def) of
                  {ok, S} -> S;
                  {error, E} -> throw({json, E#{ctx := maps:put(export, Export,
                                                               maps:get(ctx, E))}})
              end,
    Meta = maps:get(meta, Def, #{}),
    Base = #{description => maps:get(description, Meta,
                                     <<"Calls ", Export/binary,
                                       " of a WebAssembly component">>),
             input_schema => maps:get(input, Schemas),
             annotations => annotations(Meta, wasm_tools_policy:open_world(Policy)),
             timeout => mcp_timeout(wasm_tools_policy:timeout(Policy)),
             validate_input => false,
             owner => self(),
             data => Data},
    WithOut = case maps:get(output, Schemas) of
                  undefined -> Base;
                  Out -> Base#{output_schema => Out}
              end,
    case maps:find(title, Meta) of
        {ok, Title} -> WithOut#{title => Title};
        error -> WithOut
    end.

annotations(Meta, OpenWorld) ->
    Given = maps:get(annotations, Meta, #{}),
    Hints = [{read_only, <<"readOnlyHint">>}, {destructive, <<"destructiveHint">>},
             {idempotent, <<"idempotentHint">>}, {open_world, <<"openWorldHint">>}],
    maps:merge(#{<<"openWorldHint">> => OpenWorld},
               maps:from_list([{Key, V} || {K, Key} <- Hints,
                                           {ok, V} <- [maps:find(K, Given)],
                                           is_boolean(V)])).

%% Past the tool's own deadline, so the tool answers with its own timeout error.
mcp_timeout(infinity) -> infinity;
mcp_timeout(Ms) -> Ms + 1000.

%%% -------------------------------------------------------------- handler ---

-doc false.
%% barrel_mcp's handler for every wasm_tools tool: arity 2, so it gets the
%% tool's data and a cancel message.
-spec handle(map(), map()) -> term().
handle(Args, #{tool_data := Data} = Ctx) ->
    RequestId = maps:get(request_id, Ctx, undefined),
    case target(Data) of
        {ok, Target, Name} ->
            case wasm_tools:describe(Target, Name) of
                {ok, Def} -> call(Target, Name, Def, Args, RequestId);
                {error, E} -> tool_error(E)
            end;
        {error, E} ->
            tool_error(E)
    end;
handle(_Args, _Ctx) ->
    tool_error(err(link, unknown_tool, <<"this tool has no wasm_tools data">>, #{})).

target({registry, Registry, Name}) ->
    case is_process_alive(Registry) of
        true -> {ok, Registry, Name};
        false -> {error, err(link, unknown_tool, <<"the tool's registry stopped">>, #{})}
    end;
target({component, Holder, Export}) ->
    case wasm_tools_component:from_holder(Holder) of
        {ok, C} -> {ok, C, Export};
        {error, _} = E -> E
    end.

call(Target, Name, Def, Args, RequestId) ->
    case wasm_tools_json:args(Def, Args) of
        {ok, Native} ->
            case wasm_tools:start_call(Target, Name, Native, #{}) of
                {ok, Job} -> reply(wait(Job, RequestId), Def);
                {error, E} -> tool_error(E)
            end;
        {error, E} ->
            tool_error(E)
    end.

%% Wait for the call, and stop it as soon as barrel_mcp says the client
%% cancelled.
wait(Job, RequestId) ->
    case wasm_tools:await(Job, ?SLICE) of
        {error, #{class := timeout, kind := await}} ->
            receive
                {cancel, RequestId} ->
                    ok = wasm_tools:cancel(Job),
                    {error, err(cancelled, cancel, <<"the client cancelled the call">>, #{})}
            after 0 ->
                wait(Job, RequestId)
            end;
        Result ->
            Result
    end.

reply({ok, Native}, Def) ->
    case wasm_tools_json:output(Def, Native) of
        {ok, undefined} -> [];
        {ok, Obj} -> {structured, Obj, [text(json(Obj))]};
        {guest_error, Json} -> {tool_error, [text(json(Json))]};
        {error, E} -> tool_error(E)
    end;
reply({error, E}, _Def) ->
    tool_error(E).

tool_error(#{class := Class, msg := Msg}) ->
    {tool_error, [text(<<(atom_to_binary(Class))/binary, ": ", Msg/binary>>)]}.

text(B) ->
    #{<<"type">> => <<"text">>, <<"text">> => B}.

json(Term) ->
    iolist_to_binary(json:encode(Term)).

%%% ------------------------------------------------------------ barrel_mcp ---

available() ->
    case code:ensure_loaded(barrel_mcp) of
        {module, barrel_mcp} ->
            case version_ok(barrel_mcp:version()) of
                true ->
                    case whereis(barrel_mcp_registry) of
                        undefined -> {error, not_started()};
                        _ -> ok
                    end;
                false ->
                    {error, err(link, barrel_mcp_too_old,
                                <<"wasm_tools needs barrel_mcp 4.9 or later">>,
                                #{version => barrel_mcp:version()})}
            end;
        _ ->
            {error, err(link, barrel_mcp_unavailable,
                        <<"barrel_mcp is not in this release">>, #{})}
    end.

version_ok(Vsn) ->
    try
        [Maj, Min, Patch | _] = [binary_to_integer(P)
                                 || P <- binary:split(hd(binary:split(Vsn, <<"-">>)),
                                                      <<".">>, [global])],
        {Maj, Min, Patch} >= ?MIN_VERSION
    catch
        _:_ -> false
    end.

not_started() ->
    err(link, barrel_mcp_not_started, <<"barrel_mcp is not started">>, #{}).

err(Class, Kind, Msg, Ctx) ->
    #{class => Class, kind => Kind, msg => Msg, ctx => Ctx}.
