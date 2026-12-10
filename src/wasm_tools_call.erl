-module(wasm_tools_call).
-moduledoc """
One call of a component function: a fresh instance in a process that can be
killed, with a deadline, a cancel and an observer.

This module is internal: you reach it through `wasm_tools`, and it can change
in any release. The README lists the supported API.

An instance belongs to the process that made it, and a call that runs inline
can only be stopped by killing that process. So every call runs in a *runner*
process of its own, under a *watchdog*:

```
caller ──spawn──────────────────────────────────> runner (waits)
   │                                                 ^
   ├──spawn──> watchdog ──monitor, then start────────┤
   │              │ monitors the caller              │
   │              │ and the registry; kills the      │
   │              │ runner at the deadline, on       │
   │              │ cancel, or when the caller or    │
   │              │ the registry is gone             │
   ├── monitor ───┼──────────────────────────────────┤
   └───────────── reply, by alias ───────────────────┘
```

- The caller spawns the runner, so the tool and the arguments are copied once,
  into the runner's heap; a snapshot image can be a hundred thousand words.
  The runner does nothing until the watchdog has monitored it and started it,
  and until then it watches the caller, so a caller that dies first leaves no
  process behind.
- The watchdog is the only process that kills a runner (`cancel/1` asks it
  to), so it always knows why a runner died: its own kill, or, when it did not
  kill, the runner's heap limit. It gets the tool without its image or the
  arguments, which it never reads.
- The runner instantiates the prepared component with the policy's WASI imports
  and limits, calls the function, destroys the instance and replies to the
  caller's alias. A reply that comes after a cancel or a timeout finds the
  alias gone and is dropped.
- The runner traps exits, so a process linked to it, such as an HTTP connection
  the server closed, cannot kill the call. The watchdog uses `kill`, which no
  process can trap.
- The runner is spawned with `max_heap_size`, so a call that builds a huge term
  dies alone. The caller monitors it and is never linked to it: a runner that
  dies is an error for the caller, never an exit signal.

A call is described by a `tool()`: the prepared component, the export's name
and its definition (parameters and result), and its policy. Arguments are a map
keyed by parameter name; a missing `option` parameter is `none`. Errors use
the classes of `docs/design.md`, section 3.

An `observer` in the options receives `[wasm_tools, call, start]` when the call
starts, `[wasm_tools, call, stop]` when the function returned (a value or an
error value), and `[wasm_tools, call, exception]` when the call was stopped
(deadline, cancel, heap limit, caller or registry gone). Measurements hold
`duration` in native time units; metadata holds `tool`, `export`, `registry`,
and for `stop` and `exception` the `class` and `kind` of the outcome (`ok` for a
value). Arguments and results are never in it. A wasi:http request the
capabilities refuse is `[wasm_tools, http, denied]`, from the runner, with the
call's metadata and the request's `scheme`, `host` and `port`, and its `address`
when an address was refused (`wasm_tools_policy:wasi_imports/2`). The observer
runs in the caller, the runner or the watchdog, so it must be quick; an
exception in it is caught and logged once.
""".

-export([call/3, start/3, await/2, cancel/1, check/2]).
-export([observe/4]).

-export_type([tool/0, job/0, opts/0, observer/0, error/0]).

-type tool() :: #{prepared := wasm_component:prepared(),
                  export := binary(),
                  params := [{binary(), term()}],
                  result := term(),
                  policy := wasm_tools_policy:policy(),
                  imports => fun((map()) -> map()),
                  name => binary(),
                  %% A component loaded with `snapshot => true': each call
                  %% restores this image instead of instantiating.
                  image => wasm_component:image(),
                  snapshot_key => binary()}.

-type observer() :: fun(([atom()], map(), map()) -> term()).

-type opts() :: #{timeout => timeout(),
                  limits => map(),
                  context => term(),
                  registry => pid(),
                  slot => term(),
                  observer => observer()}.

-opaque job() :: #{runner := pid(), mref := reference(), watchdog := pid(),
                   alias := reference(), owner := pid()}.

-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

%%% ------------------------------------------------------------------ api ---

-doc """
Run one call and wait for its result.

`Args` should be a map keyed by parameter name; anything else is an argument
error, not a crash.
""".
-spec call(tool(), #{binary() => term()} | term(), opts()) ->
          {ok, term()} | {error, error()}.
call(Tool, Args, Opts) ->
    case start(Tool, Args, Opts) of
        {ok, Job} -> await(Job, infinity);
        {error, _} = E -> E
    end.

-doc """
Start one call and return at once.

The process that starts a call owns it: only that process can `await/2` or
`cancel/1` it. If it dies, the call is stopped.
""".
-spec start(tool(), #{binary() => term()} | term(), opts()) ->
          {ok, job()} | {error, error()}.
start(#{policy := Policy0} = Tool, Args, Opts) ->
    Limits = case maps:find(timeout, Opts) of
                 {ok, T} -> maps:put(timeout, T, maps:get(limits, Opts, #{}));
                 error -> maps:get(limits, Opts, #{})
             end,
    Result = case wasm_tools_policy:clamp(Policy0, Limits) of
                 {ok, Policy} ->
                     case checked_args(Tool, Args) of
                         {ok, Ordered} -> spawn_call(Tool#{policy := Policy}, Ordered, Opts);
                         {error, _} = E -> E
                     end;
                 {error, _} = E ->
                     E
             end,
    case Result of
        {error, _} -> checkin(Opts);
        {ok, _} -> ok
    end,
    Result.

%% A registry counts a call from its checkout to its checkin; a call refused
%% before it started is checked in here, one that started by its watchdog.
checkin(#{registry := Registry, slot := Slot}) ->
    Registry ! {wasm_tools_checkin, Slot},
    ok;
checkin(_Opts) ->
    ok.

-doc """
Wait for a call started with `start/3`.

`Timeout` bounds this wait only: when it runs out, the call keeps running and
you can wait again; the call's own deadline is the watchdog's.
""".
-spec await(job(), timeout()) -> {ok, term()} | {error, error()}.
await(#{owner := Owner} = Job, _Timeout) when Owner =/= self() ->
    {error, err(link, not_owner, <<"only the process that started a call can wait for it">>,
                #{job => Job})};
await(#{runner := Runner, mref := MRef, alias := Alias}, Timeout) ->
    receive
        {Alias, result, Result} ->
            finish(MRef, Alias),
            Result;
        {'DOWN', MRef, process, Runner, _Reason} ->
            %% The watchdog sends its verdict before it kills, and also for a
            %% runner it did not kill, so one is on its way.
            Verdict = receive {Alias, verdict, Why} -> Why
                      after 5000 -> {crashed, no_verdict}
                      end,
            unalias(Alias),
            {error, verdict(Verdict)}
    after Timeout ->
        {error, err(timeout, await, <<"the call is still running">>, #{})}
    end.

-doc """
Stop a call and discard its outcome.

Returns once the runner is gone, so nothing of the call runs afterwards, and
leaves no message behind. The call is then finished: do not `await/2` it. If it
had already returned, its result is dropped.
""".
-spec cancel(job()) -> ok | {error, error()}.
cancel(#{owner := Owner} = Job) when Owner =/= self() ->
    {error, err(link, not_owner, <<"only the process that started a call can cancel it">>,
                #{job => Job})};
cancel(#{runner := Runner, mref := MRef, watchdog := Watchdog, alias := Alias}) ->
    unalias(Alias),
    Watchdog ! {cancel, Alias},
    receive {'DOWN', MRef, process, Runner, _} -> ok end,
    flush(Alias).

%% What the runner or the watchdog sent before the alias went.
flush(Alias) ->
    receive {Alias, _, _} -> flush(Alias)
    after 0 -> ok
    end.

%%% --------------------------------------------------------------- caller ---

-doc """
Check arguments as `start/3` does, without starting the call. Only the
`params` and `result` of the tool are needed.
""".
-spec check(#{params := [{binary(), term()}], result := term(), atom() => term()},
            #{binary() => term()} | term()) -> ok | {error, error()}.
check(Tool, Args) ->
    case checked_args(Tool, Args) of
        {ok, _} -> ok;
        {error, _} = E -> E
    end.

%% The arguments in order, each checked against its type as erlang_wasm will
%% check it before lowering it, so a bad one is refused before anything is
%% spawned and the guest never runs.
checked_args(#{params := Params, result := Result}, Args) ->
    case ordered_args(Params, Args) of
        {ok, Ordered} ->
            case wasm_component:check({[D || {_, D} <- Params], Result}, Ordered) of
                ok -> {ok, Ordered};
                {error, E} -> {error, normalize(E, Params)}
            end;
        {error, _} = E ->
            E
    end.

%% The arguments in parameter order, from a map keyed by parameter name.
ordered_args(Params, Args) when is_map(Args) ->
    Names = [N || {N, _} <- Params],
    case [K || K <- maps:keys(Args), not lists:member(K, Names)] of
        [] ->
            try
                {ok, [case maps:find(N, Args) of
                          {ok, V} -> V;
                          error when element(1, D) =:= option -> none;
                          error -> throw({missing, N, D})
                      end || {N, D} <- Params]}
            catch
                throw:{missing, N, D} ->
                    {error, err(argument, bad_argument, <<"missing argument ", N/binary>>,
                                #{path => [N], expected => D, got => missing})}
            end;
        [Extra | _] ->
            {error, err(argument, bad_argument, <<"no such parameter">>,
                        #{path => [Extra], expected => none, got => present})}
    end;
ordered_args(_Params, Args) ->
    {error, err(argument, bad_argument,
                <<"arguments are a map keyed by parameter name">>,
                #{path => [], expected => map, got => Args})}.

spawn_call(#{policy := Policy, export := Export} = Tool, Args, Opts) ->
    Caller = self(),
    Alias = alias(),
    T0 = erlang:monotonic_time(),
    Deadline = deadline(wasm_tools_policy:timeout(Policy)),
    Registry = maps:get(registry, Opts, undefined),
    Observer = maps:get(observer, Opts, undefined),
    Meta = #{tool => maps:get(name, Tool, Export), export => Export,
             registry => Registry},
    notify(Observer, start, #{system_time => erlang:system_time(),
                              monotonic_time => T0}, Meta),
    Call = #{tool => Tool, args => Args, caller => Caller, alias => Alias,
             deadline => Deadline, registry => Registry,
             slot => maps:get(slot, Opts, undefined),
             context => maps:get(context, Opts, undefined), observer => Observer,
             meta => Meta, t0 => T0},
    Ref = make_ref(),
    %% The runner is spawned here, so the tool and the arguments are copied
    %% once, into its heap; a component's snapshot image can be a hundred
    %% thousand words. It waits for the watchdog, which monitors it before
    %% letting it run and stays the only process that kills it, and it goes
    %% away by itself if this process dies before the watchdog starts.
    Runner = spawn_opt(fun() -> await_start(Call, Ref) end, heap_opts(Policy)),
    Light = Call#{tool := maps:remove(image, Tool), args := undefined},
    {Watchdog, WRef} = spawn_monitor(fun() -> watchdog(Light, Ref, Runner) end),
    receive
        {Ref, runner, Runner} ->
            erlang:demonitor(WRef, [flush]),
            MRef = monitor(process, Runner),
            {ok, #{runner => Runner, mref => MRef, watchdog => Watchdog,
                   alias => Alias, owner => Caller}};
        {'DOWN', WRef, process, Watchdog, Reason} ->
            exit(Runner, kill),
            unalias(Alias),
            {error, err(trap, crashed, <<"the call could not start">>, #{reason => Reason})}
    end.

%% A runner's heap: its floor, and the ceiling that kills it.
heap_opts(Policy) ->
    case wasm_tools_policy:heap_words(Policy) of
        infinity -> [];
        Words -> [{max_heap_size, #{size => Words, kill => true, error_logger => false}}]
    end ++ case wasm_tools_policy:min_heap_words(Policy) of
               0 -> [];
               Floor -> [{min_heap_size, Floor}]
           end.

finish(MRef, Alias) ->
    erlang:demonitor(MRef, [flush]),
    unalias(Alias).

verdict(deadline) ->
    err(timeout, deadline, <<"the call ran past its deadline">>, #{});
verdict(cancel) ->
    err(cancelled, cancel, <<"the call was cancelled">>, #{});
verdict(registry_down) ->
    err(cancelled, registry_down, <<"the registry of this tool stopped">>, #{});
verdict(removed) ->
    err(cancelled, removed, <<"the tool was removed from its registry">>, #{});
verdict(heap_limit) ->
    err(exhaustion, heap_limit, <<"the call used more memory than its heap limit">>, #{});
verdict({crashed, Reason}) ->
    err(trap, crashed, <<"the call's process stopped">>, #{reason => Reason}).

deadline(infinity) -> infinity;
deadline(Ms) -> erlang:monotonic_time(millisecond) + Ms.

%%% ------------------------------------------------------------- watchdog ---

watchdog(#{registry := Registry, slot := Slot} = Call, Ref, Runner) ->
    case Slot of
        undefined -> watch(Call, Ref, Runner);
        _ ->
            Registry ! {wasm_tools_attach, Slot, self()},
            try watch(Call, Ref, Runner)
            after Registry ! {wasm_tools_checkin, Slot}
            end
    end.

watch(#{caller := Caller, alias := Alias, deadline := Deadline,
        registry := Registry} = Call, Ref, Runner) ->
    CallerRef = monitor(process, Caller),
    RegistryRef = case Registry of
                      undefined -> make_ref();
                      _ -> monitor(process, Registry)
                  end,
    RunnerRef = monitor(process, Runner),
    Runner ! {Ref, start},
    Caller ! {Ref, runner, Runner},
    Wait = case Deadline of
               infinity -> infinity;
               _ -> max(0, Deadline - erlang:monotonic_time(millisecond))
           end,
    receive
        {'DOWN', RunnerRef, process, Runner, normal} ->
            ok;
        {'DOWN', RunnerRef, process, Runner, killed} ->
            %% Not ours: the heap limit is the only other way to be killed.
            stopped(Call, heap_limit);
        {'DOWN', RunnerRef, process, Runner, Reason} ->
            stopped(Call, {crashed, Reason});
        {cancel, Alias} ->
            kill(Runner, RunnerRef),
            report(Call, cancel);
        {kill, removed} ->
            Alias ! {Alias, verdict, removed},
            kill(Runner, RunnerRef),
            report(Call, removed);
        {'DOWN', CallerRef, process, Caller, _} ->
            kill(Runner, RunnerRef),
            report(Call, caller_down);
        {'DOWN', RegistryRef, process, _, _} ->
            Alias ! {Alias, verdict, registry_down},
            kill(Runner, RunnerRef),
            report(Call, registry_down)
    after Wait ->
        Alias ! {Alias, verdict, deadline},
        kill(Runner, RunnerRef),
        report(Call, deadline)
    end.

kill(Runner, RunnerRef) ->
    exit(Runner, kill),
    receive {'DOWN', RunnerRef, process, Runner, _} -> ok end.

stopped(#{alias := Alias} = Call, Why) ->
    Alias ! {Alias, verdict, Why},
    report(Call, Why).

report(#{observer := Observer, meta := Meta, t0 := T0}, Why) ->
    #{class := Class, kind := Kind} = case Why of
                                          caller_down -> err(cancelled, caller_down, <<>>, #{});
                                          _ -> verdict(Why)
                                      end,
    notify(Observer, exception, #{duration => erlang:monotonic_time() - T0},
           Meta#{class => Class, kind => Kind}).

%%% --------------------------------------------------------------- runner ---

%% A runner waits for its watchdog's start. Until then it watches the caller,
%% which spawned it: a caller that dies before starting a watchdog leaves no
%% process behind.
await_start(#{caller := Caller} = Call, Ref) ->
    CallerRef = monitor(process, Caller),
    receive
        {Ref, start} ->
            erlang:demonitor(CallerRef, [flush]),
            runner(Call);
        {'DOWN', CallerRef, process, Caller, _} ->
            ok
    end.

runner(#{tool := Tool, args := Args, alias := Alias, deadline := Deadline,
         context := Context, observer := Observer, meta := Meta, t0 := T0}) ->
    process_flag(trap_exit, true),
    OnDeny = case Observer of
                 undefined -> undefined;
                 _ -> fun(Request) -> http_denied(Observer, Meta, Request) end
             end,
    Result = try execute(Tool, Args, Deadline, Context, OnDeny)
             catch Class:Reason:Stack ->
                     {error, err(trap, crashed, <<"the call raised">>,
                                 #{class => Class, reason => Reason, stack => Stack})}
             end,
    {OutClass, OutKind} = case Result of
                              {ok, _} -> {ok, ok};
                              {error, #{class := C, kind := K}} -> {C, K}
                          end,
    notify(Observer, stop, #{duration => erlang:monotonic_time() - T0},
           Meta#{class => OutClass, kind => OutKind}),
    Alias ! {Alias, result, Result},
    ok.

execute(#{prepared := Prepared, export := Export, params := Params, result := Result,
          policy := Policy} = Tool, Args, Deadline, Context, OnDeny) ->
    HostImports = case maps:find(imports, Tool) of
                      {ok, Fun} -> Fun(#{context => Context, deadline => Deadline,
                                         tool => maps:get(name, Tool, Export)});
                      error -> #{}
                  end,
    Imports = maps:merge(wasm_tools_policy:wasi_imports(Policy, OnDeny), HostImports),
    case instance(Tool, Prepared, Imports, Policy) of
        {ok, Inst} ->
            Sig = {[D || {_, D} <- Params], Result},
            try wasm_component:call(Inst, Export, Sig, Args) of
                {ok, Value} -> {ok, Value};
                {error, E} -> {error, normalize(E, Params)}
            after
                wasm_component:destroy(Inst, fun wasi_preview2:close_resource/1)
            end;
        {error, E} ->
            {error, normalize(E, Params)}
    end.

%% A fresh instance: restored from the component's image when it has one,
%% otherwise instantiated. A restore that fails, for example because the
%% component was unloaded since the call checked it out, falls back to an
%% instantiate, which answers as a call without an image would.
instance(#{image := Image, snapshot_key := Key}, Prepared, Imports, Policy) ->
    Opts = wasm_tools_policy:instance_opts(Policy),
    case wasm_component:restore(Image, Imports,
                                Opts#{compatibility_key => Key,
                                      host_remake => wasm_tools_policy:host_remake(Policy)}) of
        {ok, _} = Ok -> Ok;
        {error, _} -> wasm_component:instantiate(Prepared, Imports, Opts)
    end;
instance(_Tool, Prepared, Imports, Policy) ->
    wasm_component:instantiate(Prepared, Imports, wasm_tools_policy:instance_opts(Policy)).

%%% ------------------------------------------------------------- observer ---

notify(Observer, Event, Measurements, Meta) ->
    observe(Observer, [wasm_tools, call, Event], Measurements, Meta).

%% A wasi:http request the policy refused, in the runner: the call's metadata
%% and where the request went (scheme, host, port, and the address when that is
%% what was refused), which the guest's arguments never are.
http_denied(Observer, Meta, Request) ->
    observe(Observer, [wasm_tools, http, denied], #{system_time => erlang:system_time()},
            maps:merge(Meta, maps:with([scheme, host, port, address], Request))).

-doc """
Give one event to an observer: a call's, a refused HTTP request's, or
`[wasm_tools, load, stop]` from a load. An exception in the observer is caught, and logged the first time that
observer fails: a broken observer neither stops the work it watches nor fills
the log.
""".
-spec observe(observer() | undefined, [atom()], map(), map()) -> ok.
observe(undefined, _Event, _Measurements, _Meta) ->
    ok;
observe(Observer, Event, Measurements, Meta) ->
    try Observer(Event, Measurements, Meta) of
        _ -> ok
    catch
        Class:Reason ->
            Key = {?MODULE, observer_failed, erlang:phash2(Observer)},
            case persistent_term:get(Key, false) of
                true ->
                    ok;
                false ->
                    persistent_term:put(Key, true),
                    logger:warning("wasm_tools observer ~p failed on ~p: ~p:~p",
                                   [Observer, Event, Class, Reason],
                                   #{domain => [wasm_tools]})
            end
    end.

%%% --------------------------------------------------------------- errors ---

%% erlang_wasm's errors in wasm_tools' classes: its `wasm_error' maps as they
%% are, its bare tuples and atoms as maps.
normalize(#{class := invalid, kind := bad_argument, ctx := #{path := [I | Rest]} = Ctx} = E,
          Params) when is_integer(I), I >= 0, I < length(Params) ->
    {Name, _} = lists:nth(I + 1, Params),
    E#{class := argument, ctx := Ctx#{path := [Name | Rest]}};
%% A trap that followed a memory.grow refused by the limit: the limit is what
%% stopped the call, the trap only how the guest reacted to it.
normalize(#{class := trap, kind := Trap, ctx := #{memory_limit := _} = Ctx} = E, _Params) ->
    E#{class := exhaustion, kind := memory_limit,
       msg := <<"the call reached its memory limit">>, ctx := Ctx#{trap => Trap}};
normalize(#{class := _, kind := _} = E, _Params) ->
    E;
normalize({unresolved_import, {Iface, Func}}, _Params) ->
    err(link, missing_import, <<"the component imports something nobody provides">>,
        #{interface => Iface, function => Func});
normalize({unknown_export, Name}, _Params) ->
    err(link, unknown_export, <<"the component has no such export">>, #{export => Name});
normalize(Other, _Params) when is_atom(Other) ->
    err(invalid, Other, <<"the component cannot be used">>, #{});
normalize(Other, _Params) ->
    err(invalid, malformed, <<"the component cannot be used">>, #{reason => Other}).

err(Class, Kind, Msg, Ctx) ->
    #{class => Class, kind => Kind, msg => Msg, ctx => Ctx}.
