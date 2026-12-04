-module(wasm_tools_installed).
-moduledoc """
Installed components: the half of a registry that keeps them, in the
registry's own state.

This module is internal: you reach it through `wasm_tools:install/3`,
`uninstall/2`, `components/1`, `component/2`, `grant/3`, `revoke/3` and
`reset/2`, and it can change in any release.

A registry has two concerns. Its tool table (names, holders, checkout,
counters, MCP) is `wasm_tools_registry`'s. Installed components are this
module's: what each was installed with, its store, and the changes to its
grants. Every function here takes the registry's state and gives a new one,
and runs in the registry process, called from its `init/1` and
`handle_call/3`. It changes the tool table only through the registry's
`add_tools/3`, `remove_tools/3` and `swap/4`.

- **Install** commits what `wasm_tools_install` loaded in the caller's
  process: the ceiling checked, the component stored, then its tools added
  under its id. A store that fails leaves nothing installed.
- **A change** (a grant, a revoke, a reset) builds a new policy on the same
  holder, checks it against the ceiling, stores it, then swaps it into every
  tool of the component at once.
- **At start**, every stored component is loaded and added again, within the
  ceiling as it is now. One that fails is reported to the observer and left
  out, unless `strict`.
""".

-export([restore/2, install/6, uninstall/2, change/3, infos/1, info/2]).

-type state() :: map().
-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

%%% ------------------------------------------------------------------ api ---

-doc """
Every stored component, loaded and added again: the registry's `init/1`. One
that fails is reported to the observer and left out, unless `Strict`.
""".
-spec restore(state(), boolean()) -> {ok, state()} | {stop, term()}.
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
            wasm_tools_registry:event(State1, [wasm_tools, component, restore], Id, #{class => ok}),
            restore(Rest, State1, Strict);
        {error, #{class := Class, kind := Kind} = E} ->
            wasm_tools_registry:event(State, [wasm_tools, component, restore], Id, #{class => Class, kind => Kind}),
            case Strict of
                true -> {stop, {restore_failed, Id, E}};
                false -> restore(Rest, State, Strict)
            end
    end.

-doc "Commit an install, and tell the observer.".
-spec install(binary(), wasm_tools_component:component(), binary(), map(), boolean(),
              state()) -> {ok, {ok, map()}, state()} | {error, error()}.
install(Id, Component, Bytes, Meta, Replace, State) ->
    case install_component(Id, Component, Bytes, Meta, Replace, State) of
        {ok, Names, State1} ->
            wasm_tools_registry:event(State1, [wasm_tools, component, install], Id,
                                      #{class => ok}),
            {ok, {ok, #{id => Id, tools => Names}}, State1};
        {error, #{class := Class, kind := Kind}} = E ->
            wasm_tools_registry:event(State, [wasm_tools, component, install], Id,
                                      #{class => Class, kind => Kind}),
            E
    end.

-doc "Take a component out of the store, then its tools out of the registry.".
-spec uninstall(binary(), state()) -> {ok, ok, state()} | {error, error()}.
uninstall(Id, #{comps := Comps} = State) ->
    maybe
        {ok, #{names := Names}} ?= maps:find(Id, Comps),
        ok ?= store_call(State, delete, [Id]),
        State1 = wasm_tools_registry:remove_tools(Names, #{}, State),
        wasm_tools_registry:event(State1, [wasm_tools, component, uninstall], Id,
                                  #{class => ok}),
        {ok, ok, State1#{comps := maps:remove(Id, Comps)}}
    else
        error -> {error, unknown_component(Id)};
        {error, _} = E -> E
    end.

-doc "A grant, a revoke or a reset, and its event.".
-spec change(binary(), {grant, term()} | {revoke, term()} | reset, state()) ->
          {ok, {ok, map()}, state()} | {error, error()}.
change(Id, Change, State) ->
    case change_policy(Id, Change, State) of
        {ok, Policy, State1} ->
            wasm_tools_registry:event(State1, [wasm_tools, policy, changed], Id,
                                      #{change => case Change of
                                                      reset -> reset;
                                                      {Kind, _} -> Kind
                                                  end}),
            {ok, {ok, Policy}, State1};
        {error, _} = E ->
            E
    end.

-doc "Every installed component, by id.".
-spec infos(state()) -> [map()].
infos(#{comps := Comps}) ->
    [info(C) || {_, C} <- lists:keysort(1, maps:to_list(Comps))].

-doc "One installed component.".
-spec info(binary(), state()) -> {ok, map()} | {error, error()}.
info(Id, #{comps := Comps}) ->
    case maps:find(Id, Comps) of
        {ok, C} -> {ok, info(C)};
        error -> {error, unknown_component(Id)}
    end.

%%% ------------------------------------------------------------ internals ---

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
        Added = wasm_tools_registry:add_tools(C, #{namespace => Id, exports => Exports}, State),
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
                     _ -> wasm_tools_registry:remove_tools(Old, #{}, State)
                 end,
        case wasm_tools_registry:add_tools(Component, #{namespace => Id, exports => Exports}, State1) of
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
change_policy(Id, Change, #{comps := Comps, holders := Holders, ceiling := Ceiling} = State) ->
    case maps:find(Id, Comps) of
        {ok, #{meta := Meta, names := Names, holder := Key} = Comp} ->
            #{capabilities := Caps0, limits := Limits0} = Meta,
            #{Key := #{component := Held}} = Holders,
            maybe
                {ok, {Caps, Limits}} ?= changed(Change, {Caps0, Limits0}),
                ok ?= wasm_tools_grant:within(Caps, Limits, Ceiling),
                {ok, New} ?= wasm_tools_component:with_policy(Held, Caps, Limits),
                Meta1 = Meta#{capabilities := Caps, limits := Limits},
                ok ?= store_call(State, put, [Id, #{meta => Meta1}]),
                State1 = wasm_tools_registry:swap(Key, Names, New, State),
                {ok, #{capabilities => Caps, limits => Limits},
                 State1#{comps := Comps#{Id := Comp#{meta := Meta1}}}}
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

unknown_component(Id) ->
    #{class => link, kind => unknown_component,
      msg => <<"the registry has no such component">>, ctx => #{id => Id}}.

