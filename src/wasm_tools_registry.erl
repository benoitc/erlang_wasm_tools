-module(wasm_tools_registry).
-moduledoc """
A registry: named tools from several components, in one process you supervise.

This module is internal: you reach it through `wasm_tools`, and it can change
in any release. The README lists the supported API.

You need one when an application manages several components, or wants a
bound on concurrent calls, or counters, or to expose tools through MCP. For a
single component, call it directly (`wasm_tools:call/3`).

```erlang
{ok, Reg} = wasm_tools:start_link(#{max_concurrency => 64}),
{ok, Calc} = wasm_tools:load({file, "calculator.wasm"}),
{ok, [<<"calc_add">>, <<"calc_multiply">>]} =
    wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}),
{ok, 42} = wasm_tools:call(Reg, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}).
```

- Registries are independent: each has its own names, components, counters
  and bound. There is no global registry.
- `add/3` keeps a holder of its own for the component, so the registry does
  not depend on the process that loaded it. `namespace` prefixes each name
  with `Namespace_`; `exports` picks which exports become tools (export names
  or tool names; every callable export by default). Names are computed among
  the exports picked, so two `ops` interfaces can be added one at a time. A
  name that collides, inside the selection or with a tool already there,
  refuses the whole `add`: nothing is renamed or replaced.
- A call checks the tool out of the registry (one message), which refuses it
  with `#{class := overloaded}` past `max_concurrency`, then runs in processes
  of its own, as any call. Its watchdog checks it back in when it ends.
- `remove/2` returns once the names are gone: no call starts on them after it.
  Calls already running finish, unless `remove/3` is given `kill => true`.
- When the registry stops, every call it started is stopped, and the holders
  it kept are released.
- `stats/1` reads counters kept with OTP `counters`: `active`, `calls`, `ok`,
  `errors` by class, `rejected`, and `http_denied`, the HTTP requests its
  components made that their capabilities refused.
""".

-behaviour(gen_server).

-export([start_link/1, child_spec/1, stop/1]).
-export([add/3, remove/2, remove/3, list/1, describe/2, checkout/2, stats/1]).
-export([mcp_register/3, mcp_unregister/2, mcp_management/3]).
-export([config/1, install/6, uninstall/2, components/1, component/2, change/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-export_type([registry/0, opts/0]).

-type registry() :: pid() | atom().
-type opts() :: #{name => atom(), max_concurrency => pos_integer() | infinity,
                  observer => wasm_tools_call:observer(),
                  store => {module(), term()}, fetch => module(),
                  ceiling => wasm_tools_grant:ceiling(), strict => boolean()}.

%% Counter indices.
-define(CALLS, 1).
-define(OK, 2).
-define(REJECTED, 3).
-define(HTTP_DENIED, 4).
%% The error classes take the slots after those four, in this order.
-define(CLASSES, [argument, trap, exhaustion, timeout, cancelled, invalid, link]).
-define(FIRST_CLASS, 5).

%%% ------------------------------------------------------------------ api ---

-doc "Start a registry linked to the caller. `name` registers it locally.".
-spec start_link(opts()) -> {ok, pid()} | {error, term()}.
start_link(Opts) when is_map(Opts) ->
    case maps:find(name, Opts) of
        {ok, Name} when is_atom(Name) ->
            gen_server:start_link({local, Name}, ?MODULE, Opts, []);
        error ->
            gen_server:start_link(?MODULE, Opts, [])
    end.

-doc "A child spec for your supervisor.".
-spec child_spec(opts()) -> supervisor:child_spec().
child_spec(Opts) ->
    #{id => maps:get(name, Opts, ?MODULE),
      start => {?MODULE, start_link, [Opts]},
      type => worker, shutdown => 5000}.

-spec stop(registry()) -> ok.
stop(Registry) ->
    gen_server:stop(Registry).

-doc "Add a component's exports as tools. Returns the names given.".
-spec add(registry(), wasm_tools_component:component(), map()) ->
          {ok, [binary()]} | {error, map()}.
add(Registry, Component, Opts) when is_map(Opts) ->
    gen_server:call(Registry, {add, Component, Opts}, infinity).

-spec remove(registry(), [binary()]) -> ok.
remove(Registry, Names) ->
    remove(Registry, Names, #{}).

-doc "Remove tools. With `kill => true`, calls running on them are stopped.".
-spec remove(registry(), [binary()], map()) -> ok.
remove(Registry, Names, Opts) when is_list(Names) ->
    gen_server:call(Registry, {remove, Names, Opts}, infinity).

-spec list(registry()) -> {ok, [map()]}.
list(Registry) ->
    gen_server:call(Registry, list).

-spec describe(registry(), binary()) -> {ok, map()} | {error, map()}.
describe(Registry, Name) ->
    gen_server:call(Registry, {describe, Name}).

-doc false.
%% A call's slot: the tool, and the options that tie the call to this registry.
-spec checkout(registry(), binary()) ->
          {ok, wasm_tools_call:tool(), map()} | {error, map()}.
checkout(Registry, Name) ->
    gen_server:call(Registry, {checkout, Name}).

-spec stats(registry()) -> map().
stats(Registry) ->
    gen_server:call(Registry, stats).

-doc false.
%% What an install needs before it loads, the fetcher, and what the MCP
%% management tools need: the ceiling and their own options.
-spec config(registry()) -> #{fetch := module() | undefined,
                              ceiling := wasm_tools_grant:ceiling() | undefined,
                              management := map() | undefined}.
config(Registry) ->
    gen_server:call(Registry, config).

-doc false.
%% Commit an install that `wasm_tools_install' loaded: store it, then add its
%% tools under its id.
-spec install(registry(), binary(), wasm_tools_component:component(), binary(), map(),
              boolean()) -> {ok, map()} | {error, map()}.
install(Registry, Id, Component, Bytes, Meta, Replace) ->
    gen_server:call(Registry, {install, Id, Component, Bytes, Meta, Replace}, infinity).

-spec uninstall(registry(), binary()) -> ok | {error, map()}.
uninstall(Registry, Id) ->
    gen_server:call(Registry, {uninstall, Id}, infinity).

-spec components(registry()) -> {ok, [map()]}.
components(Registry) ->
    gen_server:call(Registry, components).

-spec component(registry(), binary()) -> {ok, map()} | {error, map()}.
component(Registry, Id) ->
    gen_server:call(Registry, {component, Id}).

-doc false.
%% A grant, a revoke or a reset of an installed component.
-spec change(registry(), binary(), {grant, term()} | {revoke, term()} | reset) ->
          {ok, map()} | {error, map()}.
change(Registry, Id, Change) ->
    gen_server:call(Registry, {change, Id, Change}, infinity).

-doc false.
%% Register tools with barrel_mcp from inside the registry, so it owns them.
-spec mcp_register(registry(), all | [binary()], atom() | binary() | undefined) ->
          {ok, wasm_tools_mcp:exposed()} | {error, map()}.
mcp_register(Registry, Which, Scope) ->
    gen_server:call(Registry, {mcp_register, Which, Scope}, infinity).

-doc false.
%% Register the management tools from inside the registry, so it owns them.
%% The registry must have a ceiling.
-spec mcp_management(registry(), [binary()], map()) ->
          {ok, wasm_tools_mcp:exposed()} | {error, map()}.
mcp_management(Registry, Names, Opts) ->
    gen_server:call(Registry, {mcp_management, Names, Opts}, infinity).

-doc false.
-spec mcp_unregister(registry(), [binary()]) -> ok.
mcp_unregister(Registry, Names) ->
    gen_server:call(Registry, {mcp_unregister, Names}, infinity).

%%% ------------------------------------------------------------ gen_server ---

init(Opts) ->
    process_flag(trap_exit, true),
    Counters = counters:new(?FIRST_CLASS - 1 + length(?CLASSES), [write_concurrency]),
    State = #{tools => #{}, holders => #{}, slots => #{},
              max => maps:get(max_concurrency, Opts, infinity),
              user_observer => maps:get(observer, Opts, undefined),
              counters => Counters, mcp => #{}, comps => #{},
              store => maps:get(store, Opts, undefined),
              fetch => maps:get(fetch, Opts, undefined),
              ceiling => maps:get(ceiling, Opts, undefined),
              management => undefined},
    restore(State, maps:get(strict, Opts, false)).

handle_call({add, Component, Opts}, _From, State) ->
    case add_tools(Component, Opts, State) of
        {ok, Names, _Key, State1} -> {reply, {ok, Names}, State1};
        {error, _} = E -> {reply, E, State}
    end;
handle_call({remove, Names, Opts}, _From, State) ->
    {reply, ok, remove_tools(Names, Opts, State)};
handle_call(list, _From, #{tools := Tools} = State) ->
    {reply, {ok, [Def || {_, #{def := Def}} <- lists:keysort(1, maps:to_list(Tools))]},
     State};
handle_call({describe, Name}, _From, #{tools := Tools} = State) ->
    case maps:find(Name, Tools) of
        {ok, #{def := Def}} -> {reply, {ok, Def}, State};
        error -> {reply, {error, unknown_tool(Name)}, State}
    end;
handle_call({checkout, Name}, {Caller, _}, State) ->
    checkout_tool(Name, Caller, State);
handle_call(stats, _From, State) ->
    {reply, stats_of(State), State};
handle_call({mcp_register, Which, Scope}, _From, #{tools := Tools, mcp := Mcp} = State) ->
    Names = case Which of
                all -> lists:sort(maps:keys(Tools));
                _ -> Which
            end,
    case [N || N <- Names, not maps:is_key(N, Tools)] of
        [] ->
            Infos = [{N, Def, wasm_tools_component:policy(C), {registry, self(), N}}
                     || N <- Names, #{def := Def, component := C} <- [maps:get(N, Tools)]],
            case wasm_tools_mcp:register_owned(Infos, Scope) of
                {ok, Registered} ->
                    Exposed = #{names => Registered, owner => self(), registry => self(),
                                scope => Scope},
                    {reply, {ok, Exposed},
                     State#{mcp := maps:merge(Mcp, maps:from_keys(Registered, Scope))}};
                {error, _} = E ->
                    {reply, E, State}
            end;
        [Unknown | _] ->
            {reply, {error, unknown_tool(Unknown)}, State}
    end;
handle_call({mcp_management, _Names, _Opts}, _From, #{ceiling := undefined} = State) ->
    {reply, {error, #{class => invalid, kind => no_ceiling,
                      msg => <<"the management tools need a registry with a ceiling">>,
                      ctx => #{}}}, State};
handle_call({mcp_management, Names, Opts}, _From, #{mcp := Mcp} = State) ->
    Scope = maps:get(scope, Opts, undefined),
    case wasm_tools_manage:register_owned(Names, Scope, Opts) of
        {ok, Registered} ->
            Exposed = #{names => Registered, owner => self(), registry => self(),
                        scope => Scope},
            {reply, {ok, Exposed},
             State#{mcp := maps:merge(Mcp, maps:from_keys(Registered, Scope)),
                    management := Opts}};
        {error, _} = E ->
            {reply, E, State}
    end;
handle_call({mcp_unregister, Names}, _From, State) ->
    {reply, ok, mcp_drop(Names, State)};
handle_call(config, _From, #{fetch := Fetch, ceiling := Ceiling,
                             management := Management} = State) ->
    {reply, #{fetch => Fetch, ceiling => Ceiling, management => Management}, State};
handle_call({install, Id, Component, Bytes, Meta, Replace}, _From, State) ->
    case install_component(Id, Component, Bytes, Meta, Replace, State) of
        {ok, Names, State1} ->
            event(State1, [wasm_tools, component, install], Id, #{class => ok}),
            {reply, {ok, #{id => Id, tools => Names}}, State1};
        {error, #{class := Class, kind := Kind}} = E ->
            event(State, [wasm_tools, component, install], Id, #{class => Class, kind => Kind}),
            {reply, E, State}
    end;
handle_call({uninstall, Id}, _From, #{comps := Comps} = State) ->
    case maps:find(Id, Comps) of
        {ok, #{names := Names}} ->
            case store_call(State, delete, [Id]) of
                ok ->
                    State1 = remove_tools(Names, #{}, State),
                    event(State1, [wasm_tools, component, uninstall], Id, #{class => ok}),
                    {reply, ok, State1#{comps := maps:remove(Id, Comps)}};
                {error, _} = E ->
                    {reply, E, State}
            end;
        error ->
            {reply, {error, unknown_component(Id)}, State}
    end;
handle_call(components, _From, #{comps := Comps} = State) ->
    {reply, {ok, [info(C) || {_, C} <- lists:keysort(1, maps:to_list(Comps))]}, State};
handle_call({component, Id}, _From, #{comps := Comps} = State) ->
    case maps:find(Id, Comps) of
        {ok, C} -> {reply, {ok, info(C)}, State};
        error -> {reply, {error, unknown_component(Id)}, State}
    end;
handle_call({change, Id, Change}, _From, State) ->
    case change_policy(Id, Change, State) of
        {ok, Policy, State1} ->
            event(State1, [wasm_tools, policy, changed], Id,
                  #{change => case Change of reset -> reset; {Kind, _} -> Kind end}),
            {reply, {ok, Policy}, State1};
        {error, _} = E ->
            {reply, E, State}
    end;
handle_call(_Other, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({wasm_tools_attach, Slot, Watchdog}, #{slots := Slots} = State) ->
    case maps:find(Slot, Slots) of
        {ok, S} -> {noreply, State#{slots := Slots#{Slot := S#{watchdog => Watchdog}}}};
        error -> {noreply, State}
    end;
handle_info({wasm_tools_checkin, Slot}, State) ->
    {noreply, release(Slot, State)};
handle_info({'DOWN', Ref, process, _, _}, #{slots := Slots} = State) ->
    %% The caller of a slot died before its watchdog checked it in.
    case [S || {S, #{caller_ref := R}} <- maps:to_list(Slots), R =:= Ref] of
        [Slot] -> {noreply, release(Slot, State)};
        [] -> {noreply, State}
    end;
handle_info({'EXIT', _Pid, _Reason}, State) ->
    {noreply, State};
handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, #{holders := Holders}) ->
    _ = [wasm_tools_component:unload(C) || {_, #{component := C}} <- maps:to_list(Holders)],
    ok.

%%% ------------------------------------------------------------------ add ---

add_tools(Component, Opts, #{tools := Tools, holders := Holders} = State) ->
    NS = maps:get(namespace, Opts, undefined),
    case wasm_tools_component:select(Component, maps:get(exports, Opts, all), NS) of
        {ok, Named} ->
            case [N || {N, _} <- Named, maps:is_key(N, Tools)] of
                [] ->
                    case wasm_tools_component:rehold(Component, self()) of
                        {ok, Held} ->
                            Key = wasm_tools_component:holder(Held),
                            New = maps:from_list(
                                    [{N, #{def => Def#{name := N}, holder => Key,
                                           component => Held}}
                                     || {N, Def} <- Named]),
                            Names = [N || {N, _} <- Named],
                            {ok, Names, Key,
                             State#{tools := maps:merge(Tools, New),
                                    holders := Holders#{Key => #{component => Held,
                                                                 names => Names}}}};
                        {error, _} = E ->
                            E
                    end;
                Taken ->
                    {error, #{class => invalid, kind => name_conflict,
                              msg => <<"a tool of that name is already in the registry">>,
                              ctx => #{names => Taken}}}
            end;
        {error, _} = E ->
            E
    end.

%%% ------------------------------------------------- installed components ---

%% The components in the store, loaded and added again at start. One that
%% fails is reported to the observer and left out, unless `strict'.
restore(#{store := undefined} = State, _Strict) ->
    {ok, State};
restore(State, Strict) ->
    case store_call(State, list, []) of
        {ok, Ids} -> restore(Ids, State, Strict);
        {error, E} -> {stop, E}
    end.

restore([], State, _Strict) ->
    {ok, State};
restore([Id | Rest], State, Strict) ->
    case restore_one(Id, State) of
        {ok, State1} ->
            event(State1, [wasm_tools, component, restore], Id, #{class => ok}),
            restore(Rest, State1, Strict);
        {error, #{class := Class, kind := Kind} = E} ->
            event(State, [wasm_tools, component, restore], Id, #{class => Class, kind => Kind}),
            case Strict of
                true -> {stop, {restore_failed, Id, E}};
                false -> restore(Rest, State, Strict)
            end
    end.

restore_one(Id, #{ceiling := Ceiling} = State) ->
    maybe
        {ok, #{meta := Meta, bytes := Bytes}} ?= store_call(State, get, [Id]),
        #{capabilities := Caps, limits := Limits, exports := Exports} = Meta,
        %% A ceiling lowered since the install applies to what comes back.
        ok ?= wasm_tools_grant:within(Caps, Limits, Ceiling),
        {ok, C} ?= load_retrying(Bytes, #{capabilities => Caps, limits => Limits,
                                          meta => maps:get(meta, Meta, #{}),
                                          sha256 => maps:get(digest, Meta),
                                          snapshot => maps:get(snapshot, Meta, false)}, 50),
        Added = add_tools(C, #{namespace => Id, exports => Exports}, State),
        ok = wasm_tools_component:unload(C),
        {ok, Names, Key, State1} ?= Added,
        {ok, State1#{comps := (maps:get(comps, State1))#{Id => comp(Id, Meta, Names, Key)}}}
    end.

%% erlang_wasm loads at most so many modules a second on a node: a registry
%% restoring many components waits for the window rather than drop one.
load_retrying(Bytes, Opts, Tries) ->
    case wasm_tools_component:load({binary, Bytes}, Opts) of
        {error, #{class := overloaded, kind := load_rate_exceeded}} when Tries > 1 ->
            timer:sleep(100),
            load_retrying(Bytes, Opts, Tries - 1);
        Result ->
            Result
    end.

install_component(Id, Component, Bytes, Meta, Replace,
                  #{comps := Comps, tools := Tools, ceiling := Ceiling} = State) ->
    #{capabilities := Caps, limits := Limits, exports := Exports} = Meta,
    Old = case maps:find(Id, Comps) of
              {ok, #{names := Ns}} -> Ns;
              error -> undefined
          end,
    maybe
        ok ?= wasm_tools_grant:within(Caps, Limits, Ceiling),
        ok ?= replaceable(Id, Old, Replace),
        {ok, Named} ?= wasm_tools_component:select(Component, Exports, Id),
        ok ?= has_tools(Id, Named),
        ok ?= names_free([N || {N, _} <- Named], Tools, case Old of undefined -> []; _ -> Old end),
        ok ?= store_call(State, put, [Id, #{meta => Meta, bytes => Bytes}]),
        State1 = case Old of
                     undefined -> State;
                     _ -> remove_tools(Old, #{}, State)
                 end,
        case add_tools(Component, #{namespace => Id, exports => Exports}, State1) of
            {ok, Names, Key, State2} ->
                {ok, Names, State2#{comps := (maps:get(comps, State2))#{
                                                 Id => comp(Id, Meta, Names, Key)}}};
            {error, _} = E when Old =:= undefined ->
                _ = store_call(State, delete, [Id]),
                E;
            {error, _} = E ->
                E
        end
    end.

replaceable(_Id, undefined, _Replace) -> ok;
replaceable(_Id, _Old, true) -> ok;
replaceable(Id, _Old, _Replace) ->
    {error, #{class => invalid, kind => name_conflict,
              msg => <<"a component with that id is installed; replace => true replaces it">>,
              ctx => #{id => Id}}}.

has_tools(_Id, [_ | _]) -> ok;
has_tools(Id, []) ->
    {error, #{class => invalid, kind => no_tools,
              msg => <<"the component has no export that can be a tool">>,
              ctx => #{id => Id}}}.

%% The names an install gives, against the tools already here, but for those
%% of the component it replaces.
names_free(Names, Tools, Replaced) ->
    case [N || N <- Names, maps:is_key(N, Tools), not lists:member(N, Replaced)] of
        [] -> ok;
        Taken -> {error, #{class => invalid, kind => name_conflict,
                           msg => <<"a tool of that name is already in the registry">>,
                           ctx => #{names => Taken}}}
    end.

%% A grant, a revoke or a reset: the new capabilities and limits, checked
%% against the ceiling, made a policy on the same holder, stored, then swapped
%% into every tool of the component at once. A call already running keeps the
%% component it checked out.
change_policy(Id, Change, #{comps := Comps, holders := Holders, tools := Tools,
                            ceiling := Ceiling} = State) ->
    case maps:find(Id, Comps) of
        {ok, #{meta := Meta, names := Names, holder := Key} = Comp} ->
            #{capabilities := Caps0, limits := Limits0} = Meta,
            #{Key := #{component := Held} = Holder} = Holders,
            maybe
                {ok, {Caps, Limits}} ?= changed(Change, {Caps0, Limits0}),
                ok ?= wasm_tools_grant:within(Caps, Limits, Ceiling),
                {ok, New} ?= wasm_tools_component:with_policy(Held, Caps, Limits),
                Meta1 = Meta#{capabilities := Caps, limits := Limits},
                ok ?= store_call(State, put, [Id, #{meta => Meta1}]),
                Tools1 = maps:map(fun(N, T) ->
                                          case lists:member(N, Names) of
                                              true -> T#{component := New};
                                              false -> T
                                          end
                                  end, Tools),
                {ok, #{capabilities => Caps, limits => Limits},
                 State#{tools := Tools1, holders := Holders#{Key := Holder#{component := New}},
                        comps := Comps#{Id := Comp#{meta := Meta1}}}}
            end;
        error ->
            {error, unknown_component(Id)}
    end.

changed(reset, _Policy) -> {ok, {#{}, untrusted}};
changed({grant, Grant}, Policy) -> wasm_tools_grant:grant(Grant, Policy);
changed({revoke, What}, Policy) -> wasm_tools_grant:revoke(What, Policy);
changed(Other, _Policy) ->
    {error, #{class => invalid, kind => bad_grant, msg => <<"not a change">>,
              ctx => #{got => Other}}}.

comp(Id, Meta, Names, Key) ->
    #{id => Id, meta => Meta, names => Names, holder => Key}.

info(#{id := Id, meta := Meta, names := Names}) ->
    (maps:with([source, digest, size, installed_at, capabilities, limits, exports,
                snapshot, publisher_policy], Meta))#{id => Id, tools => Names}.

%% A store callback, its failure made an error value. Without a store, the
%% registry keeps components for its own life only.
store_call(#{store := undefined}, list, []) ->
    {ok, []};
store_call(#{store := undefined}, _Fun, _Args) ->
    ok;
store_call(#{store := {Mod, Opts}}, Fun, Args) ->
    try erlang:apply(Mod, Fun, Args ++ [Opts]) of
        ok -> ok;
        {ok, _} = Ok -> Ok;
        {error, Reason} -> {error, store_failed(Fun, Reason)};
        Other -> {error, store_failed(Fun, {bad_return, Other})}
    catch
        Class:Reason -> {error, store_failed(Fun, {Class, Reason})}
    end.

store_failed(Fun, Reason) ->
    #{class => store, kind => store_failed, msg => <<"the store failed">>,
      ctx => #{call => Fun, reason => Reason}}.

event(#{user_observer := Observer}, Event, Id, Meta) ->
    wasm_tools_call:observe(Observer, Event, #{system_time => erlang:system_time()},
                            Meta#{registry => self(), id => Id}).

unknown_component(Id) ->
    #{class => link, kind => unknown_component,
      msg => <<"the registry has no such component">>, ctx => #{id => Id}}.

%%% --------------------------------------------------------------- remove ---

remove_tools(Names, Opts, State0) ->
    #{tools := Tools} = State0,
    Gone = [N || N <- Names, maps:is_key(N, Tools)],
    %% Out of MCP first, so a client never lists a tool that is no longer here.
    #{holders := Holders, slots := Slots} = State = mcp_drop(Gone, State0),
    case maps:get(kill, Opts, false) of
        true ->
            _ = [W ! {kill, removed}
                 || {_, #{name := N, watchdog := W}} <- maps:to_list(Slots),
                    lists:member(N, Gone)];
        false ->
            ok
    end,
    Tools1 = maps:without(Gone, Tools),
    Holders1 = maps:filtermap(
                 fun(_Key, #{names := Ns, component := C} = H) ->
                         case Ns -- Gone of
                             [] -> wasm_tools_component:unload(C), false;
                             Left -> {true, H#{names := Left}}
                         end
                 end, Holders),
    State#{tools := Tools1, holders := Holders1}.

mcp_drop(Names, #{mcp := Mcp} = State) ->
    case [{N, maps:get(N, Mcp)} || N <- Names, maps:is_key(N, Mcp)] of
        [] -> State;
        Registered ->
            ok = wasm_tools_mcp:unregister_owned(Registered, self()),
            State#{mcp := maps:without([N || {N, _} <- Registered], Mcp)}
    end.

%%% ------------------------------------------------------------- checkout ---

checkout_tool(Name, Caller, #{tools := Tools, slots := Slots, max := Max,
                              counters := C} = State) ->
    case maps:find(Name, Tools) of
        {ok, #{def := Def, component := Component}} ->
            case Max =/= infinity andalso map_size(Slots) >= Max of
                true ->
                    counters:add(C, ?REJECTED, 1),
                    {reply, {error, #{class => overloaded, kind => max_concurrency,
                                      msg => <<"the registry runs as many calls as it may">>,
                                      ctx => #{max_concurrency => Max}}}, State};
                false ->
                    case wasm_tools_component:tool(Component, Def, Name) of
                        {ok, Tool} ->
                            Slot = make_ref(),
                            Ref = monitor(process, Caller),
                            Opts = #{registry => self(), slot => Slot,
                                     observer => observer(State)},
                            {reply, {ok, Tool, Opts},
                             State#{slots := Slots#{Slot => #{name => Name,
                                                              caller_ref => Ref}}}};
                        {error, _} = E ->
                            {reply, E, State}
                    end
            end;
        error ->
            {reply, {error, unknown_tool(Name)}, State}
    end.

release(Slot, #{slots := Slots} = State) ->
    case maps:take(Slot, Slots) of
        {#{caller_ref := Ref}, Rest} ->
            erlang:demonitor(Ref, [flush]),
            State#{slots := Rest};
        error ->
            State
    end.

%% The registry's observer: its counters, then the observer it was started with.
observer(#{counters := C, user_observer := User}) ->
    fun(Event, Measurements, Meta) ->
            count(C, Event, Meta),
            case User of
                undefined -> ok;
                _ -> User(Event, Measurements, Meta)
            end
    end.

count(C, [wasm_tools, call, start], _Meta) ->
    counters:add(C, ?CALLS, 1);
count(C, [wasm_tools, call, _], #{class := ok}) ->
    counters:add(C, ?OK, 1);
count(C, [wasm_tools, call, _], #{class := Class}) ->
    case index(Class, ?CLASSES, ?FIRST_CLASS) of
        undefined -> ok;
        I -> counters:add(C, I, 1)
    end;
%% Sent from the call's own process while it runs, so it is counted before the
%% call's answer reaches its caller.
count(C, [wasm_tools, http, denied], _Meta) ->
    counters:add(C, ?HTTP_DENIED, 1);
count(_C, _Event, _Meta) ->
    ok.

index(_Class, [], _I) -> undefined;
index(Class, [Class | _], I) -> I;
index(Class, [_ | Rest], I) -> index(Class, Rest, I + 1).

stats_of(#{counters := C, slots := Slots, tools := Tools}) ->
    #{active => map_size(Slots), tools => map_size(Tools),
      calls => counters:get(C, ?CALLS), ok => counters:get(C, ?OK),
      rejected => counters:get(C, ?REJECTED),
      http_denied => counters:get(C, ?HTTP_DENIED),
      errors => maps:from_list([{Class, counters:get(C, index(Class, ?CLASSES, ?FIRST_CLASS))}
                                || Class <- ?CLASSES])}.

unknown_tool(Name) ->
    #{class => link, kind => unknown_tool, msg => <<"the registry has no such tool">>,
      ctx => #{tool => Name}}.
