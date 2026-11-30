-module(floortp).
-export([run/0]).
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Args = #{<<"a">> => 1, <<"b">> => 2},
    lists:foreach(fun(Floor) ->
        {ok, C} = wasm_tools:load({file, "test/fixtures/component/calculator.component.wasm"},
                                  #{limits => #{min_heap_words => Floor}}),
        Lat = lists:sort([begin T0 = erlang:monotonic_time(nanosecond), {ok, 3} = wasm_tools:call(C, <<"add">>, Args), erlang:monotonic_time(nanosecond) - T0 end || _ <- lists:seq(1, 1000)]),
        Rates = [begin
            Per = 20000 div Callers, Self = self(), T0 = erlang:monotonic_time(microsecond),
            Pids = [spawn_link(fun() -> [{ok, 3} = wasm_tools:call(C, <<"add">>, Args) || _ <- lists:seq(1, Per)], Self ! {done, self()} end) || _ <- lists:seq(1, Callers)],
            [receive {done, P} -> ok end || P <- Pids],
            round(Per * Callers * 1000000 / (erlang:monotonic_time(microsecond) - T0))
        end || Callers <- [1, 8, 64]],
        io:format("floor ~7w: latency median ~.1f us, calls/s at 1/8/64 callers ~p~n", [Floor, lists:nth(500, Lat) / 1000, Rates]),
        wasm_tools:unload(C), timer:sleep(1100)
    end, [0, 8192, 16384, 32768, 65536, 0, 16384, 65536]).
