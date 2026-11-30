-module(example_mcp_server).
-moduledoc """
An MCP server whose tools are WebAssembly components.

`start/1` serves the calculator's tools over Streamable HTTP on a port, for an
MCP client such as an editor or an agent:

    rebar3 as test shell
    1> example_mcp_server:start(9090).
    %% the client connects to http://127.0.0.1:9090/mcp

`run/0` starts it on a free port, calls `calc_add` through barrel_mcp's own
client, and stops.
""".
-export([start/1, run/0]).

-define(PATH, "test/fixtures/component/calculator.component.wasm").

start(Port) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, _} = application:ensure_all_started(barrel_mcp),
    {ok, Reg} = wasm_tools:start_link(#{name => mcp_server_tools}),
    unlink(Reg),
    Meta = #{<<"add">> => #{title => <<"Add">>, description => <<"Add two integers">>,
                            annotations => #{read_only => true, idempotent => true}},
             <<"multiply">> => #{title => <<"Multiply">>,
                                 description => <<"Multiply two integers">>,
                                 annotations => #{read_only => true, idempotent => true}}},
    {ok, Calc} = wasm_tools:load({file, ?PATH}, #{meta => Meta}),
    {ok, Names} = wasm_tools:add(Reg, Calc, #{namespace => <<"calc">>}),
    ok = wasm_tools:unload(Calc),
    {ok, _Exposed} = wasm_tools_mcp:register(Reg, #{}),
    {ok, _} = barrel_mcp:start_http_stream(#{port => Port}),
    {ok, Names}.

run() ->
    Port = free_port(),
    {ok, Names} = start(Port),
    io:format("serving ~p on port ~p~n", [Names, Port]),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/mcp">>,
    {ok, Client} = barrel_mcp_client:start(#{transport => {http, Url}}),
    {ok, Tools} = list_tools(Client, 50),
    io:format("the client sees ~p~n", [[N || #{<<"name">> := N} <- Tools]]),
    {ok, #{<<"structuredContent">> := Result}} =
        barrel_mcp_client:call_tool(Client, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    io:format("calc_add(20, 22) over MCP: ~p~n", [Result]),
    barrel_mcp_client:close(Client),
    ok = barrel_mcp:stop_http_stream(),
    ok = wasm_tools:stop(mcp_server_tools).

%% The client connects in the background: ask again until it is ready.
list_tools(Client, Tries) ->
    case barrel_mcp_client:list_tools(Client) of
        {ok, Tools} -> {ok, Tools};
        {error, _} when Tries > 0 -> timer:sleep(50), list_tools(Client, Tries - 1);
        {error, _} = E -> E
    end.

free_port() ->
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    Port.
