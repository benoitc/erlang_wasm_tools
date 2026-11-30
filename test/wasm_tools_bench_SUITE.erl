-module(wasm_tools_bench_SUITE).
-moduledoc """
Measurements, not tests: they log numbers and assert nothing, so they are in
the `bench` group and not in `all/0`. Run them with

```sh
rebar3 ct --suite=test/wasm_tools_bench_SUITE --group=bench
```

and copy the table each case logs into `docs/benchmarks.md`, with the machine
and the OTP version.

Each timing is the median and the 99th percentile of many runs, in
microseconds. `direct` is what you would write with erlang_wasm alone:
instantiate the prepared component, call, destroy, in the calling process
(`direct_inline`) or in a spawned process (`direct_spawned`), with the same
limits and WASI imports.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2]).
-export([inspect_and_load/1, call_latency/1, throughput/1, runner_memory/1,
         mcp_overhead/1]).

all() -> [].

groups() ->
    [{bench, [], [inspect_and_load, call_latency, throughput, runner_memory,
                  mcp_overhead]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

%% Let erlang_wasm's one-second load window pass between cases.
init_per_testcase(_TC, Config) ->
    timer:sleep(1100),
    Config.

-define(N, 2000).

%%% ---------------------------------------------------------------- cases ---

inspect_and_load(_) ->
    Rows = lists:flatmap(
             fun(Name) ->
                     Source = {file, wasm_tools_test:fixture(Name)},
                     {ok, #{size := Size}} = wasm_tools:inspect(Source),
                     I = measure(100, fun() -> {ok, _} = wasm_tools:inspect(Source) end),
                     %% erlang_wasm loads at most 50 modules a second on a node, so
                     %% loads are spaced out; the pause is not timed.
                     L = measure(20, fun() ->
                                             {ok, C} = wasm_tools:load(Source),
                                             ok = wasm_tools:unload(C)
                                     end, 100),
                     [{io_lib:format("inspect ~s (~p KB)", [Name, Size div 1024]), I},
                      {io_lib:format("load and unload ~s", [Name]), L}]
             end, ["calculator", "data_transform", "http_client"]),
    report("Inspect and load", Rows).

call_latency(_) ->
    {ok, Calc} = wasm_tools:load({file, wasm_tools_test:fixture("calculator")}),
    {ok, Data} = wasm_tools:load({file, wasm_tools_test:fixture("data_transform")}),
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, Calc, #{}),
    Args = #{<<"a">> => 20, <<"b">> => 22},
    Person = #{<<"p">> => #{<<"name">> => <<" Ada ">>, <<"age">> => 36,
                            <<"email">> => {some, <<"ADA@x.org">>},
                            <<"tags">> => [<<"b">>, <<"a">>]}},
    Direct = direct(Calc, <<"add">>, [20, 22], {[s32, s32], s32}),
    PersonDesc = {record, [{<<"name">>, string}, {<<"age">>, u8},
                           {<<"email">>, {option, string}},
                           {<<"tags">>, {list, string}}]},
    VErr = {variant, [{<<"empty-name">>, none}, {<<"too-old">>, u8},
                      {<<"bad-email">>, string}]},
    DirectData = direct(Data, <<"normalize">>, [maps:get(<<"p">>, Person)],
                        {[PersonDesc], {result, PersonDesc, VErr}}),
    report("Call latency",
           [{"calculator add: direct_inline", measure(?N, fun() -> {ok, 42} = Direct(inline) end)},
            {"calculator add: direct_spawned", measure(?N, fun() -> {ok, 42} = Direct(spawned) end)},
            {"calculator add: wasm_tools:call/3", measure(?N, fun() -> {ok, 42} = wasm_tools:call(Calc, <<"add">>, Args) end)},
            {"calculator add: through a registry", measure(?N, fun() -> {ok, 42} = wasm_tools:call(Reg, <<"add">>, Args) end)},
            {"data_transform normalize: direct_inline", measure(?N, fun() -> {ok, _} = DirectData(inline) end)},
            {"data_transform normalize: wasm_tools:call/3", measure(?N, fun() -> {ok, _} = wasm_tools:call(Data, <<"normalize">>, Person) end)}]),
    unlink(Reg),
    wasm_tools:stop(Reg).

throughput(_) ->
    {ok, Calc} = wasm_tools:load({file, wasm_tools_test:fixture("calculator")}),
    Args = #{<<"a">> => 1, <<"b">> => 2},
    Rows = [begin
                Calls = 20000,
                Per = Calls div Callers,
                T0 = erlang:monotonic_time(microsecond),
                Self = self(),
                Pids = [spawn_link(fun() ->
                                           [{ok, 3} = wasm_tools:call(Calc, <<"add">>, Args)
                                            || _ <- lists:seq(1, Per)],
                                           Self ! {done, self()}
                                   end) || _ <- lists:seq(1, Callers)],
                [receive {done, P} -> ok end || P <- Pids],
                Us = erlang:monotonic_time(microsecond) - T0,
                {io_lib:format("~p callers", [Callers]),
                 io_lib:format("~p calls/s", [round(Per * Callers * 1000000 / Us)])}
            end || Callers <- [1, 8, 64]],
    ct:log("~n### Throughput, calculator add (~p schedulers)~n~n| callers | rate |~n| --- | --- |~n~s",
           [erlang:system_info(schedulers_online),
            [io_lib:format("| ~s | ~s |~n", [C, R]) || {C, R} <- Rows]]).

%% The memory of the runner, read from inside the call by a host function.
runner_memory(_) ->
    Test = self(),
    Kv = fun(<<"get">>, _, _) ->
                 {memory, M} = process_info(self(), memory),
                 Test ! {memory, M},
                 none;
            (<<"put">>, _, _) ->
                 undefined
         end,
    {ok, App} = wasm_tools:load({file, wasm_tools_test:fixture("custom_host")},
                                #{host => #{<<"example:app/kv">> => Kv}}),
    Samples = [begin
                   {ok, _} = wasm_tools:call(App, <<"run">>, #{<<"key">> => <<"k">>}),
                   receive {memory, M} -> M end
               end || _ <- lists:seq(1, 200)],
    Sorted = lists:sort(Samples),
    ct:log("~n### Runner memory during a call (custom_host run)~n~n"
           "median ~p KB, max ~p KB of process memory (heap and stack; linear memory and "
           "compiled code are not in it)~n",
           [lists:nth(100, Sorted) div 1024, lists:last(Sorted) div 1024]).

%% The MCP handler alone, as barrel_mcp calls it, against the native call.
mcp_overhead(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, element(2, wasm_tools:load({file, wasm_tools_test:fixture("calculator")})), #{}),
    Ctx = #{tool_data => {registry, Reg, <<"add">>}, request_id => 1},
    Json = #{<<"a">> => 20, <<"b">> => 22},
    report("MCP adapter",
           [{"native call through the registry",
             measure(?N, fun() -> {ok, 42} = wasm_tools:call(Reg, <<"add">>, Json) end)},
            {"wasm_tools_mcp:handle/2 (JSON in and out)",
             measure(?N, fun() -> {structured, _, _} = wasm_tools_mcp:handle(Json, Ctx) end)}]),
    unlink(Reg),
    wasm_tools:stop(Reg).

%%% -------------------------------------------------------------- helpers ---

%% erlang_wasm alone, with the policy wasm_tools would use.
direct(Component, Export, Args, Sig) ->
    {ok, Tool} = wasm_tools_component:tool(
                   Component, element(2, wasm_tools_component:def(Component, Export)), Export),
    #{prepared := Prepared, policy := Policy} = Tool,
    Once = fun() ->
                   {ok, I} = wasm_component:instantiate(
                               Prepared, wasm_tools_policy:wasi_imports(Policy),
                               wasm_tools_policy:instance_opts(Policy)),
                   R = wasm_component:call(I, Export, Sig, Args),
                   ok = wasm_component:destroy(I, fun wasi_preview2:close_resource/1),
                   R
           end,
    fun(inline) ->
            Once();
       (spawned) ->
            Self = self(),
            {Pid, Ref} = spawn_monitor(fun() -> Self ! {self(), Once()} end),
            receive {Pid, R} -> erlang:demonitor(Ref, [flush]), R end
    end.

measure(N, Fun) ->
    _ = [Fun() || _ <- lists:seq(1, 50)],
    measure(N, Fun, 0).

measure(N, Fun, PauseMs) ->
    Times = lists:sort([begin
                            timer:sleep(PauseMs),
                            T0 = erlang:monotonic_time(nanosecond),
                            Fun(),
                            erlang:monotonic_time(nanosecond) - T0
                        end || _ <- lists:seq(1, N)]),
    {percentile(Times, 50), percentile(Times, 99)}.

percentile(Sorted, P) ->
    lists:nth(max(1, round(length(Sorted) * P / 100)), Sorted) / 1000.

report(Title, Rows) ->
    ct:log("~n### ~s~n~n| what | median (us) | p99 (us) |~n| --- | --- | --- |~n~s",
           [Title, [io_lib:format("| ~s | ~.1f | ~.1f |~n", [W, M, P]) || {W, {M, P}} <- Rows]]).
