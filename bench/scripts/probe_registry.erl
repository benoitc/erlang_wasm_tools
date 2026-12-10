-module(probe_registry).
-export([run/0]).

%% calculator add, called directly and through a registry, alternating: 300
%% calls of each first, then 20 rounds of 100 calls of each; the figures are
%% the median and the slowest of the round medians, in microseconds.
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s~n", [Vsn]),
    {ok, Calc} = wasm_tools:load({file, "test/fixtures/component/calculator.component.wasm"}),
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, Calc, #{}),
    Args = #{<<"a">> => 20, <<"b">> => 22},
    Direct = fun() -> {ok, 42} = wasm_tools:call(Calc, <<"add">>, Args) end,
    Through = fun() -> {ok, 42} = wasm_tools:call(Reg, <<"add">>, Args) end,
    _ = [begin Direct(), Through() end || _ <- lists:seq(1, 300)],
    Rounds = [{batch(Direct), batch(Through)} || _ <- lists:seq(1, 20)],
    report("direct", [D || {D, _} <- Rounds]),
    report("through a registry", [T || {_, T} <- Rounds]),
    halt().

batch(F) ->
    Ts = lists:sort([element(1, timer:tc(F)) || _ <- lists:seq(1, 100)]),
    lists:nth(50, Ts).

report(Name, Ms) ->
    S = lists:sort(Ms),
    io:format("~s: median ~b us, slowest ~b us~n", [Name, lists:nth(10, S), lists:last(S)]).
