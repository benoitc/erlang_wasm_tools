-module(probe_snapshot).
-export([run/1]).

%% A calculator component, loaded without and with `snapshot => true', under
%% the default limits, side by side: the load (with a snapshot, it includes the
%% capture) and the first call of each, then `multiply(6, 7)'.
%%
%% A call takes about 200 calls after a load to reach its steady cost, and
%% early calls can cost several times more: for a component that answers in
%% microseconds, timing the first calls measures that warm-up and whichever
%% load came second. So each is called 200 times first, alternating, then 20
%% rounds of 25 calls, alternating; the figures are the median and the slowest
%% of the 20 round means, in microseconds. A pause before each load keeps the
%% node's load rate out of the figures.
run([Path]) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s, OTP ~s~n", [Vsn, erlang:system_info(otp_release)]),
    io:format("size ~p bytes~n", [filelib:file_size(Path)]),
    [Plain, Snap] = [load(Path, S) || S <- [false, true]],
    _ = [begin call(Plain), call(Snap) end || _ <- lists:seq(1, 200)],
    Rounds = [{batch(Plain), batch(Snap)} || _ <- lists:seq(1, 20)],
    report(false, [P || {P, _} <- Rounds]),
    report(true, [S || {_, S} <- Rounds]),
    halt().

load(Path, Snapshot) ->
    timer:sleep(1100),
    {Tl, {ok, C}} = timer:tc(fun() -> wasm_tools:load({file, Path}, #{snapshot => Snapshot}) end),
    {T1, _} = timer:tc(fun() -> call(C) end),
    io:format("snapshot ~s: load ~b us, first call ~b us~n", [Snapshot, Tl, T1]),
    C.

call(C) ->
    {ok, 42} = wasm_tools:call(C, <<"multiply">>, #{<<"a">> => 6, <<"b">> => 7}).

batch(C) ->
    {T, _} = timer:tc(fun() -> [call(C) || _ <- lists:seq(1, 25)] end),
    T div 25.

report(Snapshot, Means) ->
    Sorted = lists:sort(Means),
    io:format("snapshot ~s: after 200 calls, 20 rounds of 25: median ~b us, slowest ~b us~n",
              [Snapshot, lists:nth(10, Sorted), lists:last(Sorted)]).
