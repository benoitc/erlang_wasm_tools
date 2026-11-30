-module(wasm_tools_call_SUITE).
-moduledoc """
One call in a runner process (`wasm_tools_call`): results, arguments, limits,
the deadline, cancel, and what happens when the caller, the registry or the
runner goes away.

The tools are written by hand here, from each fixture's WIT, so the cases
drive `wasm_tools_call` alone, without loading a component through
`wasm_tools_component`. `custom_host` lets a
test reach into a running call: its `run` export calls the host's `kv.get`,
which runs in the runner, so the host function can report the runner's pid
and then block, as a slow call would.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([calls_an_export/1, complex_types/1, missing_option_is_none/1,
         argument_errors/1, fuel/1, deadline/1, timeout_option_only_lowers/1,
         cancel_stops_the_runner/1, await_timeout_keeps_running/1,
         caller_death_stops_the_runner/1, registry_death_stops_the_runner/1,
         heap_limit/1, fresh_instance_per_call/1, concurrent_calls/1,
         host_error_is_a_trap/1, missing_import/1, trap/1,
         http_peer_close_does_not_kill_the_call/1, only_the_owner/1,
         observer_sees_each_outcome/1, observer_failure_does_not_fail_the_call/1,
         observer_sees_http_denied/1, bad_values_never_reach_the_guest/1,
         memory_limit/1]).

all() ->
    [calls_an_export, complex_types, missing_option_is_none, argument_errors, fuel,
     deadline, timeout_option_only_lowers, cancel_stops_the_runner,
     await_timeout_keeps_running, caller_death_stops_the_runner,
     registry_death_stops_the_runner, heap_limit, fresh_instance_per_call,
     concurrent_calls, host_error_is_a_trap, missing_import, trap,
     http_peer_close_does_not_kill_the_call, only_the_owner,
     observer_sees_each_outcome, observer_failure_does_not_fail_the_call,
     observer_sees_http_denied, bad_values_never_reach_the_guest, memory_limit].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    Config.

end_per_suite(_Config) ->
    ok.

%%% ---------------------------------------------------------------- cases ---

calls_an_export(_) ->
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    ?assertEqual({ok, 42}, wasm_tools_call:call(Add, #{<<"a">> => 20, <<"b">> => 22}, #{})),
    ?assertEqual({ok, -2147483648},
                 wasm_tools_call:call(Add, #{<<"a">> => 2147483647, <<"b">> => 1}, #{})).

complex_types(_) ->
    Person = {record, [{<<"name">>, string}, {<<"age">>, u8},
                       {<<"email">>, {option, string}}, {<<"tags">>, {list, string}}]},
    VErr = {variant, [{<<"empty-name">>, none}, {<<"too-old">>, u8},
                      {<<"bad-email">>, string}]},
    Normalize = tool("data_transform", <<"normalize">>, [{<<"p">>, Person}],
                     {result, Person, VErr}),
    {ok, {ok, #{<<"name">> := <<"Ada">>, <<"tags">> := [<<"a">>]}}} =
        wasm_tools_call:call(Normalize,
                             #{<<"p">> => #{<<"name">> => <<" Ada">>, <<"age">> => 3,
                                            <<"email">> => none,
                                            <<"tags">> => [<<"A">>]}}, #{}),
    %% A WIT `err' is a value, not an error of the call.
    {ok, {error, {<<"too-old">>, 200}}} =
        wasm_tools_call:call(Normalize,
                             #{<<"p">> => #{<<"name">> => <<"Old">>, <<"age">> => 200,
                                            <<"email">> => none, <<"tags">> => []}}, #{}).

missing_option_is_none(_) ->
    Echo = tool("erlang_wasm/vectors", <<"echo-option">>, [{<<"v">>, {option, u32}}],
                {option, u32}),
    ?assertEqual({ok, none}, wasm_tools_call:call(Echo, #{}, #{})),
    ?assertEqual({ok, {some, 7}}, wasm_tools_call:call(Echo, #{<<"v">> => {some, 7}}, #{})).

argument_errors(_) ->
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    {error, #{class := argument, kind := bad_argument, ctx := #{path := [<<"b">>]}}} =
        wasm_tools_call:call(Add, #{<<"a">> => 1}, #{}),
    {error, #{class := argument, ctx := #{path := [<<"c">>]}}} =
        wasm_tools_call:call(Add, #{<<"a">> => 1, <<"b">> => 2, <<"c">> => 3}, #{}),
    {error, #{class := argument, ctx := #{path := []}}} =
        wasm_tools_call:call(Add, [1, 2], #{}).

fuel(_) ->
    Spin = tool("limits", <<"spin">>, [{<<"n">>, u64}], u64, #{fuel => 100000}),
    {error, #{class := exhaustion, kind := out_of_fuel}} =
        wasm_tools_call:call(Spin, #{<<"n">> => 100000000}, #{}),
    {ok, _} = wasm_tools_call:call(Spin, #{<<"n">> => 10}, #{}),
    %% A call may lower its fuel, never raise it.
    {error, #{kind := out_of_fuel}} =
        wasm_tools_call:call(Spin, #{<<"n">> => 10000}, #{limits => #{fuel => 1000}}),
    {error, #{kind := out_of_fuel}} =
        wasm_tools_call:call(Spin, #{<<"n">> => 100000000},
                             #{limits => #{fuel => 1000000000}}).

deadline(_) ->
    Forever = tool("limits", <<"forever">>, [], none, #{fuel => infinity, timeout => 100}),
    T0 = erlang:monotonic_time(millisecond),
    {error, #{class := timeout, kind := deadline}} = wasm_tools_call:call(Forever, #{}, #{}),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed >= 100 andalso Elapsed < 2000).

timeout_option_only_lowers(_) ->
    Forever = tool("limits", <<"forever">>, [], none, #{fuel => infinity, timeout => 100}),
    T0 = erlang:monotonic_time(millisecond),
    {error, #{class := timeout}} = wasm_tools_call:call(Forever, #{}, #{timeout => 10000}),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 2000),
    {error, #{class := timeout}} = wasm_tools_call:call(Forever, #{}, #{timeout => 20}).

cancel_stops_the_runner(_) ->
    Run = blocking_host_tool(),
    {ok, Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    ok = wasm_tools_call:cancel(Job),
    %% Gone when cancel returns, and nothing left in the mailbox.
    ?assertNot(is_process_alive(Runner)),
    no_stray_messages(),
    %% Cancelling a call that already returned drops its result.
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    {ok, Done} = wasm_tools_call:start(Add, #{<<"a">> => 1, <<"b">> => 2}, #{}),
    timer:sleep(200),
    ok = wasm_tools_call:cancel(Done),
    no_stray_messages().

await_timeout_keeps_running(_) ->
    Run = blocking_host_tool(),
    {ok, Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    {error, #{class := timeout, kind := await}} = wasm_tools_call:await(Job, 20),
    ?assert(is_process_alive(Runner)),
    Runner ! {release, <<"v">>},
    {ok, <<"k=v">>} = wasm_tools_call:await(Job, 5000),
    no_stray_messages().

caller_death_stops_the_runner(_) ->
    Run = blocking_host_tool(),
    Self = self(),
    Caller = spawn(fun() ->
                           {ok, _Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, #{}),
                           receive {runner, R} -> Self ! {runner, R} end,
                           receive never -> ok end
                   end),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    Mon = monitor(process, Runner),
    exit(Caller, kill),
    receive {'DOWN', Mon, process, Runner, killed} -> ok after 2000 -> ct:fail(still_running) end.

registry_death_stops_the_runner(_) ->
    Run = blocking_host_tool(),
    Registry = spawn(fun() -> receive never -> ok end end),
    {ok, Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, #{registry => Registry}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    Mon = monitor(process, Runner),
    exit(Registry, kill),
    receive {'DOWN', Mon, process, Runner, killed} -> ok after 2000 -> ct:fail(still_running) end,
    {error, #{class := cancelled, kind := registry_down}} = wasm_tools_call:await(Job, 1000).

heap_limit(_) ->
    Split = tool("data_transform", <<"split">>, [{<<"input">>, string}, {<<"sep">>, char}],
                 {list, string}, #{fuel => infinity, max_heap_words => 1000000,
                                   max_memory_pages => 2048, timeout => 20000}),
    %% Instantiating a component already takes part of the runner's heap, so the
    %% bound sits between a small call and a result of 100,000 strings: the
    %% limit is reached from about 10,000. A larger input only makes the guest
    %% split for longer before it is reached, and a slow machine then meets the
    %% deadline first.
    Big = binary:copy(<<"a,">>, 100000),
    {error, #{class := exhaustion, kind := heap_limit}} =
        wasm_tools_call:call(Split, #{<<"input">> => Big, <<"sep">> => $,}, #{}),
    {ok, [<<"a">>, <<"b">>]} =
        wasm_tools_call:call(Split, #{<<"input">> => <<"a,b">>, <<"sep">> => $,}, #{}).

fresh_instance_per_call(_) ->
    Bump = tool("limits", <<"bump">>, [], u32),
    ?assertEqual({ok, 1}, wasm_tools_call:call(Bump, #{}, #{})),
    ?assertEqual({ok, 1}, wasm_tools_call:call(Bump, #{}, #{})).

concurrent_calls(_) ->
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    Bump = tool("limits", <<"bump">>, [], u32),
    Jobs = [begin
                {ok, J1} = wasm_tools_call:start(Add, #{<<"a">> => I, <<"b">> => I}, #{}),
                {ok, J2} = wasm_tools_call:start(Bump, #{}, #{}),
                {I, J1, J2}
            end || I <- lists:seq(1, 50)],
    lists:foreach(fun({I, J1, J2}) ->
                          ?assertEqual({ok, 2 * I}, wasm_tools_call:await(J1, 5000)),
                          ?assertEqual({ok, 1}, wasm_tools_call:await(J2, 5000))
                  end, Jobs).

%% The host function raises on purpose.
-dialyzer({nowarn_function, host_error_is_a_trap/1}).
host_error_is_a_trap(_) ->
    Run = host_tool(fun([_Key]) -> error(broken) end),
    {error, #{class := trap, kind := host_error}} =
        wasm_tools_call:call(Run, #{<<"key">> => <<"k">>}, #{}).

missing_import(_) ->
    Run = tool("custom_host", <<"run">>, [{<<"key">>, string}], string),
    {error, #{class := link, kind := missing_import,
              ctx := #{interface := <<"example:app/kv">>}}} =
        wasm_tools_call:call(Run, #{<<"key">> => <<"k">>}, #{}).

trap(_) ->
    Boom = tool("limits", <<"boom">>, [], none),
    {error, #{class := trap, kind := unreachable}} = wasm_tools_call:call(Boom, #{}, #{}).

%% erlang_wasm 0.14.0 links the HTTP connection to the guest's process, and the
%% connection exits `{shutdown, peer_closed}' when the server closes it. The
%% runner traps exits, so the call still returns its answer.
http_peer_close_does_not_kill_the_call(_) ->
    {Port, Server} = wasm_tools_test:http_server(),
    Resp = {record, [{<<"status">>, u16}, {<<"body">>, string}]},
    Fetch = tool("http_client", <<"fetch">>, [{<<"url">>, string}], {result, Resp, string},
                 #{timeout => 5000},
                 #{network => #{connect => [{tcp, <<"127.0.0.1">>, Port}]}}),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/">>,
    lists:foreach(
      fun(_) ->
              {ok, {ok, #{<<"status">> := 200, <<"body">> := <<"hello">>}}} =
                  wasm_tools_call:call(Fetch, #{<<"url">> => Url}, #{})
      end, lists:seq(1, 5)),
    wasm_tools_test:stop_http_server(Server),
    no_stray_messages().

only_the_owner(_) ->
    Run = blocking_host_tool(),
    {ok, Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, #{}),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    Self = self(),
    spawn(fun() -> Self ! {other, wasm_tools_call:await(Job, 10),
                           wasm_tools_call:cancel(Job)} end),
    {other, {error, #{kind := not_owner}}, {error, #{kind := not_owner}}} =
        receive {other, _, _} = M -> M after 2000 -> ct:fail(no_answer) end,
    ?assert(is_process_alive(Runner)),
    ok = wasm_tools_call:cancel(Job).

observer_sees_each_outcome(_) ->
    Test = self(),
    Obs = #{observer => fun(Event, Measurements, Meta) ->
                                Test ! {event, Event, Measurements, Meta}
                        end},
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    {ok, 3} = wasm_tools_call:call(Add, #{<<"a">> => 1, <<"b">> => 2}, Obs),
    {start, #{system_time := _}, #{export := <<"add">>}} = event(),
    {stop, #{duration := D}, #{class := ok, kind := ok} = Meta} = event(),
    ?assert(D > 0),
    %% What the observer gets never holds arguments or results.
    ?assertEqual([class, export, kind, registry, tool], lists:sort(maps:keys(Meta))),
    Spin = tool("limits", <<"spin">>, [{<<"n">>, u64}], u64, #{fuel => 1000}),
    {error, _} = wasm_tools_call:call(Spin, #{<<"n">> => 1000000}, Obs),
    {start, _, _} = event(),
    {stop, _, #{class := exhaustion, kind := out_of_fuel}} = event(),
    Forever = tool("limits", <<"forever">>, [], none, #{fuel => infinity, timeout => 50}),
    {error, _} = wasm_tools_call:call(Forever, #{}, Obs),
    {start, _, _} = event(),
    {exception, _, #{class := timeout, kind := deadline}} = event(),
    Run = blocking_host_tool(),
    {ok, Job} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, Obs),
    {start, _, _} = event(),
    receive {runner, _} -> ok end,
    ok = wasm_tools_call:cancel(Job),
    {exception, _, #{class := cancelled, kind := cancel}} = event(),
    Caller = spawn(fun() ->
                           {ok, _} = wasm_tools_call:start(Run, #{<<"key">> => <<"k">>}, Obs),
                           receive never -> ok end
                   end),
    {start, _, _} = event(),
    receive {runner, _} -> ok end,
    exit(Caller, kill),
    {exception, _, #{class := cancelled, kind := caller_down}} = event(),
    Split = tool("data_transform", <<"split">>, [{<<"input">>, string}, {<<"sep">>, char}],
                 {list, string}, #{fuel => infinity, max_heap_words => 1000000,
                                   max_memory_pages => 2048, timeout => 20000}),
    {error, _} = wasm_tools_call:call(Split, #{<<"input">> => binary:copy(<<"a,">>, 100000),
                                               <<"sep">> => $,}, Obs),
    {start, _, _} = event(),
    {exception, _, #{class := exhaustion, kind := heap_limit}} = event(),
    no_stray_messages().

%% The observer raises on purpose.
-dialyzer({nowarn_function, observer_failure_does_not_fail_the_call/1}).
observer_failure_does_not_fail_the_call(_) ->
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    Broken = fun(_, _, _) -> error(observer_bug) end,
    {ok, 3} = wasm_tools_call:call(Add, #{<<"a">> => 1, <<"b">> => 2}, #{observer => Broken}).

%% A wasi:http request the policy refuses is an event of its own, sent from the
%% runner: refused by host name before any lookup, by address when a name
%% resolves to one that is not public, and every request when nothing is
%% granted. It names the request's scheme, host and port, never the call's
%% arguments or results. A request that is allowed sends none, and neither does
%% one a `network' grant refuses on its own.
observer_sees_http_denied(_) ->
    Test = self(),
    Obs = #{observer => fun(Event, Measurements, Meta) ->
                                Test ! {event, Event, Measurements, Meta, self()}
                        end},
    Resp = {record, [{<<"status">>, u16}, {<<"body">>, string}]},
    Fetch = fun(Caps, Url) ->
                    Tool = tool("http_client", <<"fetch">>, [{<<"url">>, string}],
                                {result, Resp, string}, #{timeout => 5000}, Caps),
                    wasm_tools_call:call(Tool, #{<<"url">> => Url}, Obs),
                    call_events()
            end,
    {Port, Server} = wasm_tools_test:http_server(),
    P = integer_to_binary(Port),
    %% A host the list does not name: refused before it is looked up.
    [{start, _, _}, {denied, #{system_time := _}, ByName, Runner}, {stop, _, _, Runner}] =
        Fetch(#{http => [<<"api.example.com">>]}, <<"http://other.example.com/">>),
    ?assertEqual(#{tool => <<"fetch">>, export => <<"fetch">>, registry => undefined,
                   scheme => <<"http">>, host => <<"other.example.com">>, port => 80},
                 ByName),
    %% A listed name that resolves to a loopback address: refused by address.
    [{start, _, _}, {denied, _, #{host := <<"localhost">>, port := Port,
                                  address := Address}, _}, {stop, _, _, _}] =
        Fetch(#{http => [{<<"localhost">>, Port}]}, <<"http://localhost:", P/binary, "/">>),
    ?assert(is_tuple(Address)),
    %% Nothing granted: every request is refused, and each one is reported.
    [{start, _, _}, {denied, _, #{host := <<"127.0.0.1">>, port := 9}, _}, {stop, _, _, _}] =
        Fetch(#{}, <<"http://127.0.0.1:9/">>),
    %% Allowed: no event.
    [{start, _, _}, {stop, _, #{class := ok}, _}] =
        Fetch(#{http => [{<<"127.0.0.1">>, Port}]}, <<"http://127.0.0.1:", P/binary, "/">>),
    %% A network grant decides on its own, and its refusals are not reported.
    [{start, _, _}, {stop, _, #{class := ok}, _}] =
        Fetch(#{network => #{connect => [{tcp, <<"10.0.0.1">>, 80}]}},
              <<"http://127.0.0.1:", P/binary, "/">>),
    wasm_tools_test:stop_http_server(Server),
    no_stray_messages().

%% The events of one call, start to stop or exception.
call_events() ->
    receive
        {event, [wasm_tools, call, start], M, Meta, _} -> [{start, M, Meta} | call_events()];
        {event, [wasm_tools, http, denied], M, Meta, From} -> [{denied, M, Meta, From} | call_events()];
        {event, [wasm_tools, call, E], M, Meta, From} -> [{E, M, Meta, From}]
    after 5000 -> ct:fail(no_event)
    end.

%% A value that does not fit its type is refused by name, before any process
%% is spawned: no runner, no start event.
bad_values_never_reach_the_guest(_) ->
    Test = self(),
    Obs = #{observer => fun(E, _, _) -> Test ! {event, E} end},
    Add = tool("calculator", <<"add">>, [{<<"a">>, s32}, {<<"b">>, s32}], s32),
    {error, #{class := argument, kind := bad_argument,
              ctx := #{path := [<<"b">>], got := 4294967296}}} =
        wasm_tools_call:call(Add, #{<<"a">> => 1, <<"b">> => 4294967296}, Obs),
    Person = {record, [{<<"name">>, string}, {<<"age">>, u8},
                       {<<"email">>, {option, string}}, {<<"tags">>, {list, string}}]},
    VErr = {variant, [{<<"empty-name">>, none}, {<<"too-old">>, u8},
                      {<<"bad-email">>, string}]},
    Normalize = tool("data_transform", <<"normalize">>, [{<<"p">>, Person}],
                     {result, Person, VErr}),
    {error, #{class := argument, ctx := #{path := [<<"p">>, <<"age">>]}}} =
        wasm_tools_call:call(Normalize,
                             #{<<"p">> => #{<<"name">> => <<"A">>, <<"age">> => 256,
                                            <<"email">> => none, <<"tags">> => []}}, Obs),
    {error, #{class := argument}} =
        wasm_tools_call:call(Normalize,
                             #{<<"p">> => #{<<"name">> => <<16#FF>>, <<"age">> => 1,
                                            <<"email">> => none, <<"tags">> => []}}, Obs),
    no_stray_messages().

%% A guest that runs out of memory aborts, and the error says the limit did it.
memory_limit(_) ->
    Grow = tool("limits", <<"grow">>, [{<<"mib">>, u32}], u32, #{max_memory_pages => 64}),
    {error, #{class := exhaustion, kind := memory_limit,
              ctx := #{trap := unreachable, memory_limit := #{max_pages := 64}}}} =
        wasm_tools_call:call(Grow, #{<<"mib">> => 8}, #{}),
    {ok, _} = wasm_tools_call:call(Grow, #{<<"mib">> => 1}, #{}).

%%% -------------------------------------------------------------- helpers ---

event() ->
    receive {event, [wasm_tools, call, E], M, Meta} -> {E, M, Meta}
    after 5000 -> ct:fail(no_event)
    end.


tool(Fixture, Export, Params, Result) ->
    tool(Fixture, Export, Params, Result, #{}).

tool(Fixture, Export, Params, Result, Limits) ->
    tool(Fixture, Export, Params, Result, Limits, #{}).

tool(Fixture, Export, Params, Result, Limits, Caps) ->
    {ok, Prepared} = wasm_component:prepare(wasm_tools_test:read_fixture(Fixture)),
    {ok, Policy} = wasm_tools_policy:new(Caps, Limits),
    #{prepared => Prepared, export => Export, params => Params, result => Result,
      policy => Policy}.

%% `custom_host' with a `kv.get' that runs `Get' in the runner.
host_tool(Get) ->
    Tool = tool("custom_host", <<"run">>, [{<<"key">>, string}], string,
                #{timeout => 10000}),
    Kv = <<"example:app/kv">>,
    Tool#{imports =>
              fun(_Ctx) ->
                      #{{Kv, <<"get">>} =>
                            wasm_component:import_fun({[string], {option, string}}, Get),
                        {Kv, <<"put">>} =>
                            wasm_component:import_fun({[string, string], none},
                                                      fun([_, _]) -> undefined end)}
              end}.

%% A call whose `kv.get' reports the runner's pid to the test, then waits for
%% `{release, Value}'.
blocking_host_tool() ->
    Test = self(),
    host_tool(fun([_Key]) ->
                      Test ! {runner, self()},
                      receive {release, V} -> {some, V} end
              end).

no_stray_messages() ->
    receive Stray -> ct:fail({stray_message, Stray})
    after 50 -> ok
    end.
