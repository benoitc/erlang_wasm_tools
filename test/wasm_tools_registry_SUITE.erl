-module(wasm_tools_registry_SUITE).
-moduledoc """
Registries (`wasm_tools_registry`): names, selection, independence, the bound on
concurrent calls, remove, shutdown and counters.

A blocking call is `custom_host`'s `run` with a host `kv.get` that reports its
runner to the test and waits for `{release, Value}`.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([add_and_call/1, names_and_namespace/1, conflicts/1, selection/1,
         independent_registries/1, registry_keeps_its_component/1,
         remove/1, remove_lets_calls_finish/1, remove_with_kill/1,
         max_concurrency/1, refused_calls_release_their_slot/1,
         caller_death_releases_its_slot/1, stop_stops_calls/1, stats/1,
         stats_count_refused_http/1,
         supervised/1, named_registry/1, observer/1]).

all() ->
    [add_and_call, names_and_namespace, conflicts, selection, independent_registries,
     registry_keeps_its_component, remove, remove_lets_calls_finish, remove_with_kill,
     max_concurrency, refused_calls_release_their_slot, caller_death_releases_its_slot,
     stop_stops_calls, stats, stats_count_refused_http, supervised, named_registry,
     observer].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

%%% ---------------------------------------------------------------- cases ---

add_and_call(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    Calc = load("calculator"),
    {ok, [<<"calc_add">>, <<"calc_multiply">>]} =
        wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}),
    {ok, 42} = wasm_tools:call(Reg, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    {ok, Defs} = wasm_tools:list(Reg),
    ?assertEqual([<<"calc_add">>, <<"calc_multiply">>], [N || #{name := N} <- Defs]),
    {ok, #{name := <<"calc_add">>, export := <<"add">>}} =
        wasm_tools:describe(Reg, <<"calc_add">>),
    {ok, #{input := _, output := _}} = wasm_tools:schema(Reg, <<"calc_add">>),
    ok = wasm_tools:check(Reg, <<"calc_add">>, #{<<"a">> => 1, <<"b">> => 2}),
    {error, #{class := argument}} = wasm_tools:check(Reg, <<"calc_add">>, #{<<"a">> => 1}),
    {error, #{class := link, kind := unknown_tool}} =
        wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    stop(Reg).

names_and_namespace(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, [<<"version">>, <<"math_add">>, <<"math_negate">>, <<"text_upper">>,
          <<"text_length">>]} = wasm_tools:add(Reg, load("multi_iface"), #{}),
    {ok, [<<"m2_version">> | _]} =
        wasm_tools:add(Reg, load("multi_iface"), #{namespace => <<"m2">>}),
    {error, #{kind := name_conflict}} =
        wasm_tools:add(Reg, load("calculator"), #{namespace => <<"not a name">>}),
    stop(Reg).

conflicts(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    %% Both `ops' interfaces at once: same name, refused whole.
    {error, #{class := invalid, kind := name_conflict, ctx := #{names := [<<"ops_run">>]}}} =
        wasm_tools:add(Reg, load("iface_conflict"), #{}),
    {ok, []} = wasm_tools:list(Reg),
    %% A name already there is never replaced.
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {error, #{kind := name_conflict, ctx := #{names := [<<"add">>, <<"multiply">>]}}} =
        wasm_tools:add(Reg, load("calculator"), #{}),
    stop(Reg).

selection(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    Conflict = load("iface_conflict"),
    {ok, [<<"ops_run">>]} =
        wasm_tools:add(Reg, Conflict, #{exports => [<<"example:alpha/ops@1.0.0#run">>]}),
    {ok, [<<"beta_ops_run">>]} =
        wasm_tools:add(Reg, Conflict, #{namespace => <<"beta">>,
                                        exports => [<<"example:beta/ops@1.0.0#run">>]}),
    {ok, 2} = wasm_tools:call(Reg, <<"ops_run">>, #{<<"x">> => 1}),
    {ok, 42} = wasm_tools:call(Reg, <<"beta_ops_run">>, #{<<"x">> => 21}),
    %% By tool name too.
    {ok, [<<"c_add">>]} = wasm_tools:add(Reg, load("calculator"),
                                         #{namespace => <<"c">>, exports => [<<"add">>]}),
    {error, #{kind := not_callable}} =
        wasm_tools:add(Reg, load("erlang_wasm/counter"),
                       #{exports => [<<"example:counter/counters#make-counter">>]}),
    {error, #{kind := unknown_tool}} =
        wasm_tools:add(Reg, load("calculator"), #{exports => [<<"sub">>]}),
    {error, #{kind := bad_option}} = wasm_tools:add(Reg, load("calculator"), #{exports => []}),
    stop(Reg).

independent_registries(_) ->
    {ok, A} = wasm_tools:start_link(#{}),
    {ok, B} = wasm_tools:start_link(#{}),
    Calc = load("calculator"),
    {ok, _} = wasm_tools:add(A, Calc, #{}),
    {ok, _} = wasm_tools:add(B, Calc, #{}),
    {ok, 3} = wasm_tools:call(A, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    ok = wasm_tools:remove(A, [<<"add">>]),
    {error, #{kind := unknown_tool}} = wasm_tools:call(A, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    {ok, 3} = wasm_tools:call(B, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    #{calls := 1} = wasm_tools:stats(A),
    #{calls := 1} = wasm_tools:stats(B),
    stop(A),
    {ok, 3} = wasm_tools:call(B, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    stop(B).

%% The registry holds the component itself: the loader can let go.
registry_keeps_its_component(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    Calc = load("calculator"),
    {ok, _} = wasm_tools:add(Reg, Calc, #{}),
    ok = wasm_tools:unload(Calc),
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    %% ... and an unloaded component cannot be added.
    {error, #{kind := unloaded}} = wasm_tools:add(Reg, Calc, #{namespace => <<"x">>}),
    stop(Reg).

remove(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    ok = wasm_tools:remove(Reg, [<<"add">>, <<"nope">>]),
    {error, #{kind := unknown_tool}} = wasm_tools:call(Reg, <<"add">>, #{}),
    {ok, 6} = wasm_tools:call(Reg, <<"multiply">>, #{<<"a">> => 2, <<"b">> => 3}),
    ok = wasm_tools:remove(Reg, [<<"multiply">>]),
    #{tools := 0} = wasm_tools:stats(Reg),
    stop(Reg).

remove_lets_calls_finish(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, [Run]} = wasm_tools:add(Reg, blocking_component(), #{}),
    {ok, Job} = wasm_tools:start_call(Reg, Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    ok = wasm_tools:remove(Reg, [Run]),
    {error, #{kind := unknown_tool}} = wasm_tools:call(Reg, Run, #{<<"key">> => <<"k">>}),
    Runner ! {release, <<"v">>},
    {ok, <<"k=v">>} = wasm_tools:await(Job, 5000),
    stop(Reg).

remove_with_kill(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, [Run]} = wasm_tools:add(Reg, blocking_component(), #{}),
    {ok, Job} = wasm_tools:start_call(Reg, Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    ok = wasm_tools:remove(Reg, [Run], #{kill => true}),
    {error, #{class := cancelled, kind := removed}} = wasm_tools:await(Job, 5000),
    ?assertNot(is_process_alive(Runner)),
    stop(Reg).

max_concurrency(_) ->
    {ok, Reg} = wasm_tools:start_link(#{max_concurrency => 1}),
    {ok, [Run]} = wasm_tools:add(Reg, blocking_component(), #{}),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {ok, Job} = wasm_tools:start_call(Reg, Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    #{active := 1} = wasm_tools:stats(Reg),
    {error, #{class := overloaded, kind := max_concurrency}} =
        wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    Runner ! {release, <<"v">>},
    {ok, _} = wasm_tools:await(Job, 5000),
    wait_idle(Reg),
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    #{rejected := 1} = wasm_tools:stats(Reg),
    stop(Reg).

refused_calls_release_their_slot(_) ->
    {ok, Reg} = wasm_tools:start_link(#{max_concurrency => 1}),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {error, #{class := argument}} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1}),
    {error, #{class := argument}} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => <<"x">>,
                                                                     <<"b">> => 1}),
    wait_idle(Reg),
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    stop(Reg).

caller_death_releases_its_slot(_) ->
    {ok, Reg} = wasm_tools:start_link(#{max_concurrency => 1}),
    {ok, [Run]} = wasm_tools:add(Reg, blocking_component(), #{}),
    Self = self(),
    Caller = spawn(fun() ->
                           {ok, _} = wasm_tools:start_call(Reg, Run, #{<<"key">> => <<"k">>},
                                                           #{}),
                           receive {runner, R} -> Self ! {runner, R} end,
                           receive never -> ok end
                   end),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    Mon = monitor(process, Runner),
    exit(Caller, kill),
    receive {'DOWN', Mon, process, Runner, _} -> ok after 2000 -> ct:fail(still_running) end,
    wait_idle(Reg),
    stop(Reg).

stop_stops_calls(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    unlink(Reg),
    {ok, [Run]} = wasm_tools:add(Reg, blocking_component(), #{}),
    {ok, Job} = wasm_tools:start_call(Reg, Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    ok = wasm_tools:stop(Reg),
    {error, #{class := cancelled, kind := registry_down}} = wasm_tools:await(Job, 5000),
    ?assertNot(is_process_alive(Runner)).

stats(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, load("limits", #{limits => #{fuel => 1000}}), #{}),
    {ok, 1} = wasm_tools:call(Reg, <<"bump">>, #{}),
    {error, _} = wasm_tools:call(Reg, <<"spin">>, #{<<"n">> => 1000000}),
    {error, _} = wasm_tools:call(Reg, <<"boom">>, #{}),
    wait_idle(Reg),
    #{active := 0, tools := 5, calls := 3, ok := 1, rejected := 0, http_denied := 0,
      errors := #{exhaustion := 1, trap := 1, timeout := 0}} = wasm_tools:stats(Reg),
    stop(Reg).

%% A request the component's capabilities refuse is counted when it is made,
%% from the call's own process: before the answer, and whether or not the
%% component then fails. Here it handles the refusal, so the call is `ok'.
stats_count_refused_http(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, load("http_client", #{}), #{}),
    Fetch = #{<<"url">> => <<"http://127.0.0.1:9/">>},
    {ok, {error, _}} = wasm_tools:call(Reg, <<"fetch">>, Fetch),
    {ok, {error, _}} = wasm_tools:call(Reg, <<"fetch">>, Fetch),
    #{calls := 2, ok := 2, http_denied := 2} = wasm_tools:stats(Reg),
    stop(Reg).

supervised(_) ->
    {ok, Sup} = supervisor:start_link(wasm_tools_test_sup, [wasm_tools:child_spec(#{name => sup_tools})]),
    unlink(Sup),
    {ok, _} = wasm_tools:add(sup_tools, load("calculator"), #{}),
    {ok, 3} = wasm_tools:call(sup_tools, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    exit(Sup, shutdown),
    wait_dead(Sup),
    undefined = whereis(sup_tools).

named_registry(_) ->
    {ok, Reg} = wasm_tools:start_link(#{name => named_tools}),
    {ok, _} = wasm_tools:add(named_tools, load("calculator"), #{}),
    {ok, 3} = wasm_tools:call(named_tools, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    stop(Reg).

observer(_) ->
    Test = self(),
    {ok, Reg} = wasm_tools:start_link(
                  #{observer => fun(E, _, Meta) -> Test ! {reg_event, E, Meta} end}),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    Own = fun(E, _, _) -> Test ! {own_event, E} end,
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2},
                              #{observer => Own}),
    receive {reg_event, [wasm_tools, call, start], #{registry := Reg}} -> ok
    after 1000 -> ct:fail(no_registry_event)
    end,
    receive {own_event, [wasm_tools, call, stop]} -> ok
    after 1000 -> ct:fail(no_own_event)
    end,
    %% The registry's counters still ran.
    wait_idle(Reg),
    #{calls := 1, ok := 1} = wasm_tools:stats(Reg),
    stop(Reg).

%%% -------------------------------------------------------------- helpers ---

load(Name) ->
    load(Name, #{}).

load(Name, Opts) ->
    {ok, C} = wasm_tools_test:load({file, wasm_tools_test:fixture(Name)}, Opts),
    C.

%% `custom_host' whose `kv.get' reports its runner and waits for a release.
blocking_component() ->
    Test = self(),
    Kv = fun(<<"get">>, [_K], _) ->
                 Test ! {runner, self()},
                 receive {release, V} -> {some, V} end;
            (<<"put">>, _, _) ->
                 undefined
         end,
    load("custom_host", #{host => #{<<"example:app/kv">> => Kv},
                          limits => #{timeout => 10000}}).

%% Slots are released asynchronously, by the watchdog's check-in.
wait_idle(Reg) ->
    wait_idle(Reg, 100).

wait_idle(Reg, 0) ->
    ct:fail({busy, wasm_tools:stats(Reg)});
wait_idle(Reg, N) ->
    case wasm_tools:stats(Reg) of
        #{active := 0} -> ok;
        _ -> timer:sleep(10), wait_idle(Reg, N - 1)
    end.

stop(Reg) ->
    unlink(Reg),
    ok = wasm_tools:stop(Reg).

wait_dead(Pid) ->
    Ref = monitor(process, Pid),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 5000 -> ct:fail({alive, Pid}) end.
