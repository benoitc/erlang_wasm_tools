-module(probe_calls).
-export([run/0]).

%% calculator add and data_transform normalize through wasm_tools:call/3, as
%% the bench suite calls them: 50 calls first, then the median of 2000; then
%% again after 300 more calls.
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    {ok, Own} = application:get_key(wasm_tools, vsn),
    F = "test/fixtures/component/",
    {ok, Calc} = wasm_tools:load({file, F ++ "calculator.component.wasm"}),
    timer:sleep(1100),
    {ok, Data} = wasm_tools:load({file, F ++ "data_transform.component.wasm"}),
    Args = #{<<"a">> => 20, <<"b">> => 22},
    Person = #{<<"p">> => #{<<"name">> => <<" Ada ">>, <<"age">> => 36,
                            <<"email">> => {some, <<"ADA@x.org">>},
                            <<"tags">> => [<<"b">>, <<"a">>]}},
    C = fun() -> {ok, _} = wasm_tools:call(Calc, <<"add">>, Args) end,
    D = fun() -> {ok, _} = wasm_tools:call(Data, <<"normalize">>, Person) end,
    io:format("wasm_tools ~s on erlang_wasm ~s~n", [Own, Vsn]),
    [io:format("~s: ~.1f us, then ~.1f us~n", [Name, m(Fun, 50), m(Fun, 300)])
     || {Name, Fun} <- [{"calculator add", C}, {"data_transform normalize", D}]],
    halt().

m(Fun, Warm) ->
    _ = [Fun() || _ <- lists:seq(1, Warm)],
    Ts = lists:sort([begin T0 = erlang:monotonic_time(nanosecond), Fun(),
                           erlang:monotonic_time(nanosecond) - T0 end
                     || _ <- lists:seq(1, 2000)]),
    lists:nth(1000, Ts) / 1000.
