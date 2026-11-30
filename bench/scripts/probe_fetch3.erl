-module(probe_fetch3).
-export([run/1]).
run([Path]) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {Port, _Server} = wasm_tools_test_http(),
    {ok, Info} = wasm_tools:inspect({file, Path}),
    io:format("exports ~p~n", [[maps:get(name, E) || E <- maps:get(exports, Info)]]),
    T0 = erlang:monotonic_time(millisecond),
    {ok, C} = wasm_tools:load({file, Path},
                              #{capabilities => #{http => [{<<"127.0.0.1">>, Port}]}}),
    io:format("load ~p ms~n", [erlang:monotonic_time(millisecond) - T0]),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/">>,
    Ts = [begin {T, {ok, {ok, _}}} = timer:tc(fun() -> wasm_tools:call(C, <<"fetch">>, #{<<"url">> => Url}) end), T div 1000 end
          || _ <- lists:seq(1, 11)],
    io:format("fetch granted, first ~p ms, next 10 sorted ~w ms~n", [hd(Ts), lists:sort(tl(Ts))]),
    {Td, Def} = timer:tc(fun() -> {ok, C2} = wasm_tools:load({file, Path}, #{capabilities => #{http => [{<<"127.0.0.1">>, Port}]}}),
                                  wasm_tools:call(C2, <<"fetch">>, #{<<"url">> => Url}) end),
    io:format("default limits: ~p in ~p ms (load included)~n", [Def, Td div 1000]),
    T2 = erlang:monotonic_time(millisecond),
    io:format("fetch not granted: ~p in ~p ms~n",
              [wasm_tools:call(C, <<"fetch">>, #{<<"url">> => <<"http://example.com/">>}),
               erlang:monotonic_time(millisecond) - T2]),
    {ok, #{input := In}} = wasm_tools:schema(C, <<"fetch">>),
    io:format("schema ~s~n", [json:encode(In)]),
    halt().

wasm_tools_test_http() ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127,0,0,1}}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> serve(L) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {Port, Pid}.
serve(L) ->
    {ok, S} = gen_tcp:accept(L),
    {ok, _} = gen_tcp:recv(S, 0, 5000),
    Body = <<"<html><body><h1>Hello</h1><p>from a test server</p></body></html>">>,
    ok = gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: ">>,
                          integer_to_binary(byte_size(Body)), <<"\r\nconnection: close\r\n\r\n">>, Body]),
    gen_tcp:close(S),
    serve(L).
