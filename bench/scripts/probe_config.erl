-module(probe_config).
-export([run/1]).

%% A component that reads its settings through wasi:config/store, under the
%% default limits: refused without the `config' capability, then loaded with
%% the key it reads and no `http' grant, and called. The call runs up to the
%% component's own HTTP request, which is refused, so nothing leaves the
%% machine. Prints the load time, the first call, then ten calls (min, median,
%% max).
%%
%%   erl ... -run probe_config run Path Key Function Arg1Name Arg1 [Arg2Name Arg2]
run([Path, Key, Func | Args]) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Vsn} = application:get_key(wasm, vsn),
    io:format("erlang_wasm ~s, OTP ~s~n", [Vsn, erlang:system_info(otp_release)]),
    io:format("size ~p bytes~n", [filelib:file_size(Path)]),
    Without = wasm_tools:load({file, Path}),
    io:format("without config: ~p~n",
              [case Without of
                   {error, #{class := Class, kind := Kind}} -> {error, Class, Kind};
                   {ok, _} -> loaded
               end]),
    Caps = #{config => #{list_to_binary(Key) => <<"not-a-real-value">>}},
    {Tl, Load} = timer:tc(fun() -> wasm_tools:load({file, Path}, #{capabilities => Caps}) end),
    case Load of
        {ok, C} ->
            io:format("load ~p ms~n", [Tl div 1000]),
            Map = args(Args),
            F = list_to_binary(Func),
            Call = fun() -> timer:tc(fun() -> wasm_tools:call(C, F, Map) end) end,
            {T1, R1} = Call(),
            io:format("first call ~s = ~p in ~p ms~n", [F, R1, T1 div 1000]),
            Rs = [Call() || _ <- lists:seq(1, 10)],
            Ts = lists:sort([T div 1000 || {T, _} <- Rs]),
            io:format("next 10: ~p; ms min ~p median ~p max ~p~n",
                      [lists:usort([R || {_, R} <- Rs]), hd(Ts),
                       lists:nth(5, Ts), lists:last(Ts)]);
        {error, E} ->
            io:format("load error ~p~n", [E])
    end,
    halt().

args([Name, Value | Rest]) ->
    (args(Rest))#{list_to_binary(Name) => list_to_binary(Value)};
args([]) ->
    #{}.
