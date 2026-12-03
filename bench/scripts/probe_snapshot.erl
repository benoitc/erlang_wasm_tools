-module(probe_snapshot).
-export([run/1]).

%% A calculator component, loaded without and with `snapshot => true', under
%% the default limits: the load (with a snapshot, it includes the capture),
%% then `multiply(6, 7)' 50 times, median and 90th percentile in microseconds.
%% A pause between the two keeps the node's load rate out of the figures.
run([Path]) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s, OTP ~s~n", [Vsn, erlang:system_info(otp_release)]),
    io:format("size ~p bytes~n", [filelib:file_size(Path)]),
    lists:foreach(fun(Snapshot) -> timer:sleep(1100), one(Path, Snapshot) end,
                  [false, true]),
    halt().

one(Path, Snapshot) ->
    {Tl, {ok, C}} = timer:tc(fun() -> wasm_tools:load({file, Path},
                                                      #{snapshot => Snapshot}) end),
    Call = fun() -> {ok, 42} = wasm_tools:call(C, <<"multiply">>,
                                               #{<<"a">> => 6, <<"b">> => 7}) end,
    {T1, _} = timer:tc(Call),
    Ts = lists:sort([element(1, timer:tc(Call)) || _ <- lists:seq(1, 50)]),
    ok = wasm_tools:unload(C),
    io:format("snapshot ~s: load ~b us, first call ~b us, next 50: median ~b us, p90 ~b us~n",
              [Snapshot, Tl, T1, lists:nth(25, Ts), lists:nth(45, Ts)]).
