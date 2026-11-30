-module(probe_tc).
-export([run/1]).

%% Inspect, load and call a calculator component through wasm_tools under the
%% default limits: load time, the first call, then ten calls (min, median, max).
run([Path]) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s, OTP ~s~n", [Vsn, erlang:system_info(otp_release)]),
    io:format("size ~p bytes~n", [filelib:file_size(Path)]),
    {Ti, {ok, #{exports := Ex}}} = timer:tc(fun() -> wasm_tools:inspect({file, Path}) end),
    io:format("inspect ~p ms: ~p~n", [Ti div 1000, [maps:get(name, X) || X <- Ex]]),
    {Tl, Load} = timer:tc(fun() -> wasm_tools:load({file, Path}) end),
    case Load of
        {ok, C} ->
            io:format("load ~p ms~n", [Tl div 1000]),
            Call = fun(F, A, B) ->
                           timer:tc(fun() -> wasm_tools:call(C, F, #{<<"a">> => A, <<"b">> => B}) end)
                   end,
            {T1, R1} = Call(<<"add">>, 20, 22),
            io:format("first call add(20, 22) = ~p in ~p ms~n", [R1, T1 div 1000]),
            Rs = [Call(<<"multiply">>, 6, 7) || _ <- lists:seq(1, 10)],
            Ts = lists:sort([T div 1000 || {T, _} <- Rs]),
            io:format("next 10 multiply(6, 7): ~p; ms min ~p median ~p max ~p~n",
                      [lists:usort([R || {_, R} <- Rs]), hd(Ts),
                       lists:nth(5, Ts), lists:last(Ts)]);
        {error, E} ->
            io:format("load error ~p~n", [E])
    end,
    halt().
