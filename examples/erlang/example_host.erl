-module(example_host).
-moduledoc """
A host in the manner of Wassette: components kept in a directory, a list of
them installed at start, and MCP tools with which a client loads more and
changes what they may reach, never past the host's ceiling.

`start/2` serves it over Streamable HTTP on a port, with `Dir` for the store,
the components a client may load, and the data a component may be given:

    rebar3 as test shell
    1> example_host:start(9090, "/tmp/host").
    %% the client connects to http://127.0.0.1:9090/mcp

`run/0` starts it on a free port in a temporary directory, then acts as an MCP
client: it loads a component, grants it a variable and reads it back. It stops
the registry and starts it again from the store, to show what was granted
comes back, and stops.
""".
-export([start/2, run/0]).

-define(FIXTURES, "test/fixtures/component/").
-define(REGISTRY, example_host_tools).

start(Port, Dir) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, _} = application:ensure_all_started(barrel_mcp),
    Components = filename:join(Dir, "components"),
    ok = filelib:ensure_path(Components),
    ok = filelib:ensure_path(filename:join(Dir, "data")),
    %% What a client may load: the components in this directory.
    {ok, _} = file:copy(?FIXTURES "erlang_wasm/wasienv.component.wasm",
                        filename:join(Components, "wasienv.wasm")),
    {ok, Reg} = start_registry(Dir),
    %% The host's own list, installed at start: what a Wassette manifest lists.
    {ok, Calc} = file:read_file(?FIXTURES "calculator.component.wasm"),
    {ok, #{installed := [<<"calc">>]}} =
        wasm_tools:provision(Reg, [#{source => {binary, Calc}, id => <<"calc">>,
                                     sha256 => sha256(Calc)}], #{}),
    %% Every tool installed so far, then the management tools.
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    Secrets = #{<<"GREETING">> => <<"hello">>},
    {ok, _} = wasm_tools_mcp:register_management(
                Reg, #{sources => [<<"file://", (bin(Components))/binary, "/*">>],
                       env => fun(_Id, Name) -> maps:find(Name, Secrets) end,
                       catalog => [#{name => <<"Environment">>,
                                     description => <<"Lists the variables it was given">>,
                                     uri => <<"file://", (bin(Components))/binary,
                                              "/wasienv.wasm">>}]}),
    {ok, _} = barrel_mcp:start_http_stream(#{port => Port}),
    {ok, Reg}.

%% The store keeps what is installed and granted; the ceiling is the most a
%% grant from MCP may give.
start_registry(Dir) ->
    Ceiling = #{env => [<<"GREETING">>],
                http => [<<"*.example.org">>],
                filesystem => [{filename:join(Dir, "data"), read_only}]},
    {ok, Reg} = wasm_tools:start_link(#{name => ?REGISTRY,
                                        store => {wasm_tools_store_dir,
                                                  #{dir => filename:join(Dir, "store")}},
                                        ceiling => Ceiling}),
    unlink(Reg),
    {ok, Reg}.

run() ->
    Dir = filename:join(filename:basedir(user_cache, "wasm_tools"),
                        "example_host_" ++ integer_to_list(erlang:unique_integer([positive]))),
    Port = free_port(),
    {ok, _} = start(Port, Dir),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/mcp">>,
    {ok, Client} = barrel_mcp_client:start(#{transport => {http, Url}}),
    {ok, Tools} = list_tools(Client, 50),
    io:format("the client sees ~p~n", [lists:sort([N || #{<<"name">> := N} <- Tools])]),
    {ok, #{<<"components">> := [#{<<"uri">> := Uri}]}} =
        call(Client, <<"search-components">>, #{<<"query">> => <<"variables">>}),
    {ok, #{<<"id">> := <<"wasienv">>, <<"tools">> := Loaded}} =
        call(Client, <<"load-component">>, #{<<"path">> => Uri}),
    io:format("loaded ~p~n", [Loaded]),
    {ok, _} = call(Client, <<"grant-environment-variable-permission">>,
                   #{<<"component_id">> => <<"wasienv">>,
                     <<"details">> => #{<<"key">> => <<"GREETING">>}}),
    {error, #{<<"kind">> := <<"beyond_ceiling">>}} =
        call(Client, <<"grant-environment-variable-permission">>,
             #{<<"component_id">> => <<"wasienv">>,
               <<"details">> => #{<<"key">> => <<"HOME">>}}),
    {ok, #{<<"structuredContent">> := Env}} =
        barrel_mcp_client:call_tool(Client, <<"wasienv_env">>, #{}),
    io:format("wasienv_env over MCP: ~p~n", [Env]),
    {ok, #{<<"rules">> := Rules}} =
        call(Client, <<"get-policy">>, #{<<"component_id">> => <<"wasienv">>}),
    io:format("its policy, as a client sees it: ~p~n", [Rules]),
    barrel_mcp_client:close(Client),
    ok = barrel_mcp:stop_http_stream(),
    %% A restart brings back both components, and the grant.
    ok = wasm_tools:stop(?REGISTRY),
    {ok, _} = start_registry(Dir),
    {ok, Comps} = wasm_tools:components(?REGISTRY),
    io:format("after a restart: ~p~n", [[Id || #{id := Id} <- Comps]]),
    {ok, [{<<"GREETING">>, <<"hello">>}]} = wasm_tools:call(?REGISTRY, <<"wasienv_env">>, #{}),
    ok = wasm_tools:stop(?REGISTRY),
    ok = file:del_dir_r(Dir).

%% A management call: its JSON answer, or its JSON error.
call(Client, Name, Args) ->
    {ok, #{<<"content">> := [#{<<"text">> := Text}]} = R} =
        barrel_mcp_client:call_tool(Client, Name, Args),
    case maps:get(<<"isError">>, R, false) of
        false -> {ok, json:decode(Text)};
        true -> {error, json:decode(Text)}
    end.

%% The client connects in the background: ask again until it is ready.
list_tools(Client, Tries) ->
    case barrel_mcp_client:list_tools(Client) of
        {ok, Tools} -> {ok, Tools};
        {error, _} when Tries > 0 -> timer:sleep(50), list_tools(Client, Tries - 1);
        {error, _} = E -> E
    end.

sha256(Bin) ->
    binary:encode_hex(crypto:hash(sha256, Bin), lowercase).

bin(S) -> unicode:characters_to_binary(S).

free_port() ->
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    Port.
