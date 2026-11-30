-module(example_http_client).
-moduledoc """
A component that makes HTTP requests, granted one host and nothing else.

A small HTTP server on loopback stands in for an API. The component may reach it
because its literal address is granted; any other host is refused before the
component's request leaves the node.

    rebar3 as test shell
    1> example_http_client:run().
""".
-export([run/0]).

-define(PATH, "test/fixtures/component/http_client.component.wasm").

run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {Port, Server} = api(),
    {ok, Http} = wasm_tools:load({file, ?PATH},
                                 #{capabilities => #{http => [{<<"127.0.0.1">>, Port}]},
                                   limits => #{timeout => 5000}}),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/greeting">>,
    {ok, {ok, #{<<"status">> := 200, <<"body">> := Body}}} =
        wasm_tools:call(Http, <<"fetch">>, #{<<"url">> => Url}),
    io:format("granted: ~s~n", [Body]),
    %% Not granted: the component gets an error value, the call still works.
    {ok, {error, Denied}} =
        wasm_tools:call(Http, <<"fetch">>, #{<<"url">> => <<"http://example.com/">>}),
    io:format("not granted: ~s~n", [Denied]),
    ok = wasm_tools:unload(Http),
    Server ! stop,
    ok.

%% One HTTP/1.1 answer per connection, on a free loopback port.
api() ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> serve(L) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {Port, Pid}.

serve(L) ->
    case gen_tcp:accept(L, 100) of
        {ok, S} ->
            {ok, _Request} = gen_tcp:recv(S, 0, 5000),
            ok = gen_tcp:send(S, <<"HTTP/1.1 200 OK\r\ncontent-length: 14\r\n"
                                   "connection: close\r\n\r\nhello, granted">>),
            ok = gen_tcp:close(S),
            serve(L);
        {error, timeout} ->
            receive stop -> gen_tcp:close(L)
            after 0 -> serve(L)
            end
    end.
