-module(probe_heap).
-export([run/0]).

%% data_transform normalize with erlang_wasm alone, in a fresh process as the
%% runner is: the heap the process ends with, then the median of 2000 calls
%% (after 300) for three heap floors. It shows the call sits just past the
%% runner's default floor of 16384 words.
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    {ok, Data} = wasm_tools:load({file, "test/fixtures/component/data_transform.component.wasm"}),
    {ok, Def} = wasm_tools_component:def(Data, <<"normalize">>),
    {ok, Tool} = wasm_tools_component:tool(Data, Def, <<"normalize">>),
    #{prepared := Prepared, policy := Policy} = Tool,
    P = #{<<"name">> => <<" Ada ">>, <<"age">> => 36, <<"email">> => {some, <<"ADA@x.org">>},
          <<"tags">> => [<<"b">>, <<"a">>]},
    PD = {record, [{<<"name">>, string}, {<<"age">>, u8}, {<<"email">>, {option, string}},
                   {<<"tags">>, {list, string}}]},
    VErr = {variant, [{<<"empty-name">>, none}, {<<"too-old">>, u8}, {<<"bad-email">>, string}]},
    Sig = {[PD], {result, PD, VErr}},
    Once = fun() ->
                   {ok, I} = wasm_component:instantiate(Prepared, wasm_tools_policy:wasi_imports(Policy),
                                                        wasm_tools_policy:instance_opts(Policy)),
                   R = wasm_component:call(I, <<"normalize">>, Sig, [P]),
                   ok = wasm_component:destroy(I, fun wasi_preview2:close_resource/1),
                   R
           end,
    Spawn = fun(Opts) -> fun() ->
                Self = self(),
                {Pid, Ref} = spawn_opt(fun() -> Self ! {self(), Once()} end, [monitor | Opts]),
                receive {Pid, _} -> erlang:demonitor(Ref, [flush]) end
            end end,
    io:format("erlang_wasm ~s~n", [Vsn]),
    Heap = fun() -> Self = self(),
                    spawn_opt(fun() -> Once(), {_, GC} = process_info(self(), garbage_collection_info),
                                       Self ! {heap, proplists:get_value(heap_size, GC)} end,
                              [{min_heap_size, 16384}]),
                    receive {heap, H} -> H end end,
    io:format("after one call in a fresh process (floor 16384): heap ~p words~n", [Heap()]),
    [io:format("spawned, floor ~-8b ~8.1f us~n", [W, m(Spawn([{min_heap_size, W}]))])
     || W <- [16384, 32768, 65536]],
    halt().

m(Fun) ->
    _ = [Fun() || _ <- lists:seq(1, 300)],
    Ts = lists:sort([begin T0 = erlang:monotonic_time(nanosecond), Fun(),
                           erlang:monotonic_time(nanosecond) - T0 end
                     || _ <- lists:seq(1, 2000)]),
    lists:nth(1000, Ts) / 1000.
