-module(probe_rust).
-export([run/0]).

%% The two Rust rows of docs/features.md: one call through wasm_tools, under the
%% default limits, 200 times after one warm-up; min, median and p95 in us.
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s, OTP ~s~n", [Vsn, erlang:system_info(otp_release)]),
    one("calculator (wasm32-wasip2)", "calculator", <<"add">>),
    one("multi_iface (wasm32-unknown-unknown + component new)", "multi_iface", <<"math_add">>),
    halt().

one(Label, Fixture, Export) ->
    {ok, C} = wasm_tools:load({file, "test/fixtures/component/" ++ Fixture ++ ".component.wasm"}),
    Call = fun() -> {ok, 42} = wasm_tools:call(C, Export, #{<<"a">> => 20, <<"b">> => 22}) end,
    _ = Call(),
    Ts = lists:sort([element(1, timer:tc(Call)) || _ <- lists:seq(1, 200)]),
    io:format("~s ~s: us min ~p median ~p p95 ~p~n",
              [Label, Export, hd(Ts), lists:nth(100, Ts), lists:nth(190, Ts)]),
    ok = wasm_tools:unload(C).
