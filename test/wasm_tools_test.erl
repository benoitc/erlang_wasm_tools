-module(wasm_tools_test).
-moduledoc """
What the suites share: where the test components are, and a one-response HTTP
server on loopback.
""".

-export([fixture/1, read_fixture/1, load/1, load/2, http_server/0, stop_http_server/1,
         echo_server/0]).

-doc "The path of `test/fixtures/component/<Name>.component.wasm`.".
-spec fixture(string()) -> file:filename().
fixture(Name) ->
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    filename:join([filename:dirname(Source), "fixtures", "component",
                   Name ++ ".component.wasm"]).

-spec read_fixture(string()) -> binary().
read_fixture(Name) ->
    {ok, Bin} = file:read_file(fixture(Name)),
    Bin.

-doc """
`wasm_tools:load/2`, tried again for up to two seconds while erlang_wasm refuses
it for the load rate (50 module loads a second on a node). The suites load many
components in quick succession; only `wasm_tools_SUITE:load_rate_is_overloaded/1`
wants to see the refusal, and it calls `wasm_tools:load/1` itself.
""".
-spec load(term()) -> {ok, wasm_tools:component()} | {error, wasm_tools:error()}.
load(Source) ->
    load(Source, #{}).

-spec load(term(), term()) -> {ok, wasm_tools:component()} | {error, wasm_tools:error()}.
load(Source, Opts) ->
    load(Source, Opts, 20).

load(Source, Opts, Tries) ->
    case wasm_tools:load(Source, Opts) of
        {error, #{kind := load_rate_exceeded}} when Tries > 1 ->
            timer:sleep(100),
            load(Source, Opts, Tries - 1);
        Result ->
            Result
    end.

-doc """
An HTTP/1.1 server on a free loopback port that answers every request with
`200`, the body `hello`, and `connection: close`, then closes the connection,
as many servers do.
""".
-spec http_server() -> {inet:port_number(), pid()}.
http_server() ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                 {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> serve(L) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {Port, Pid}.

-spec stop_http_server(pid()) -> ok.
stop_http_server(Pid) ->
    Pid ! stop,
    ok.

serve(L) ->
    case gen_tcp:accept(L, 100) of
        {ok, S} ->
            _ = read_request(S, <<>>),
            ok = gen_tcp:send(S, <<"HTTP/1.1 200 OK\r\ncontent-length: 5\r\n"
                                   "connection: close\r\n\r\nhello">>),
            ok = gen_tcp:close(S),
            serve(L);
        {error, timeout} ->
            receive stop -> gen_tcp:close(L)
            after 0 -> serve(L)
            end
    end.

read_request(S, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(S, 0, 5000) of
                {ok, Data} -> read_request(S, <<Acc/binary, Data/binary>>);
                {error, _} -> Acc
            end;
        _ ->
            Acc
    end.

-doc """
A TCP server on a free loopback port that sends back what it receives, and
tells the process that started it about each connection.
""".
-spec echo_server() -> {inet:port_number(), pid()}.
echo_server() ->
    Test = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                 {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> echo(L, Test) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {Port, Pid}.

echo(L, Test) ->
    case gen_tcp:accept(L, 100) of
        {ok, S} ->
            Test ! {echo_connection, self()},
            case gen_tcp:recv(S, 0, 5000) of
                {ok, Data} -> ok = gen_tcp:send(S, Data);
                {error, _} -> ok
            end,
            ok = gen_tcp:close(S),
            echo(L, Test);
        {error, timeout} ->
            receive stop -> gen_tcp:close(L)
            after 0 -> echo(L, Test)
            end
    end.

