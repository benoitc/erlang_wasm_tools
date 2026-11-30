-module(heapfloor).
-export([run/0]).
run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    lists:foreach(fun(Name) ->
        {ok, C} = wasm_tools:load({file, "test/fixtures/component/" ++ Name ++ ".component.wasm"}),
        {Export, Args} = case Name of
            "calculator" -> {<<"add">>, [20, 22]};
            "data_transform" -> {<<"normalize">>, [#{<<"name">> => <<" Ada ">>, <<"age">> => 36, <<"email">> => {some, <<"A@x">>}, <<"tags">> => [<<"b">>]}]}
        end,
        {ok, Def} = wasm_tools_component:def(C, Export),
        {ok, Tool} = wasm_tools_component:tool(C, Def, Export),
        #{prepared := P, policy := Pol, params := Ps, result := R} = Tool,
        Sig = {[D || {_, D} <- Ps], R},
        Once = fun() ->
            {ok, I} = wasm_component:instantiate(P, wasm_tools_policy:wasi_imports(Pol), wasm_tools_policy:instance_opts(Pol)),
            {ok, _} = wasm_component:call(I, Export, Sig, Args),
            ok = wasm_component:destroy(I, fun wasi_preview2:close_resource/1)
        end,
        lists:foreach(fun(Floor) ->
            Opts = case Floor of 0 -> []; _ -> [{min_heap_size, Floor}] end,
            Times = lists:sort([begin
                T0 = erlang:monotonic_time(nanosecond),
                Self = self(),
                {Pid, Ref} = spawn_opt(fun() -> Once(), Self ! {self(), done} end, [monitor | Opts]),
                receive {Pid, done} -> erlang:demonitor(Ref, [flush]) end,
                erlang:monotonic_time(nanosecond) - T0
            end || _ <- lists:seq(1, 1000)]),
            io:format("~s floor ~p words: median ~.1f us~n", [Name, Floor, lists:nth(500, Times) / 1000])
        end, [0, 16384, 65536, 262144])
    end, ["calculator", "data_transform"]).
