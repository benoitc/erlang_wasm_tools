-module(wasm_tools_test).
-moduledoc """
What the suites share: where the test components are, and a one-response HTTP
server on loopback.
""".

-export([fixture/1, read_fixture/1, load/1, load/2, exhaust_load_rate/0, http_server/0,
         stop_http_server/1, echo_server/0]).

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
components in quick succession; the cases that want to see the refusal call
`exhaust_load_rate/0`.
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
Use up the node's load rate, and return the errors the loads answered.

The rate counts modules the node's cache admits, and loads of one component at
the same time share its modules. So 150 copies of the calculator, each with a
custom section of its own in its core modules, load at once: more than 50
admissions fall in one second however slow the machine, which loads made one
after the other do not promise (on a CI runner, 80 spread over two seconds).
""".
-spec exhaust_load_rate() -> [wasm_tools:error()].
exhaust_load_rate() ->
    Bin = read_fixture("calculator"),
    Self = self(),
    Loads = [spawn_link(fun() -> Self ! {loaded, self(), load_once(copy(Bin, N))} end)
             || N <- lists:seq(1, 150)],
    [E || {error, E} <- [receive {loaded, P, R} -> R end || P <- Loads]].

load_once(Bin) ->
    case wasm_tools:load({binary, Bin}) of
        {ok, C} -> wasm_tools:unload(C);
        {error, _} = E -> E
    end.

%% The component with a custom section named after `N' at the end of each of
%% its core modules (component section 1).
copy(<<Header:8/binary, Sections/binary>>, N) ->
    iolist_to_binary([Header | copy_sections(Sections, N)]).

copy_sections(<<>>, _N) ->
    [];
copy_sections(<<Id, Rest0/binary>>, N) ->
    {Size, Rest1} = uleb_decode(Rest0, 0, 0),
    <<Payload:Size/binary, Rest/binary>> = Rest1,
    Payload1 = case Id of
                   1 -> <<Payload/binary, (custom_section(N))/binary>>;
                   _ -> Payload
               end,
    [Id, uleb(byte_size(Payload1)), Payload1 | copy_sections(Rest, N)].

custom_section(N) ->
    Name = <<"wasm_tools_test">>,
    Body = <<(uleb(byte_size(Name)))/binary, Name/binary, (integer_to_binary(N))/binary>>,
    <<0, (uleb(byte_size(Body)))/binary, Body/binary>>.

uleb(V) when V < 128 -> <<V>>;
uleb(V) -> <<1:1, (V band 127):7, (uleb(V bsr 7))/binary>>.

uleb_decode(<<0:1, B:7, Rest/binary>>, Shift, Acc) -> {Acc bor (B bsl Shift), Rest};
uleb_decode(<<1:1, B:7, Rest/binary>>, Shift, Acc) -> uleb_decode(Rest, Shift + 7, Acc bor (B bsl Shift)).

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

