-module(wasm_tools_mcp_SUITE).
-moduledoc """
Tools exposed through MCP (`wasm_tools_mcp`), called by a real MCP client:
barrel_mcp's Streamable HTTP server in this node, and `barrel_mcp_client`.

The components are the ones the native suites call, so the same call is
checked both ways.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2,
         end_per_testcase/2]).
-export([native/2]).
-export([list_and_call/1, same_answer_as_native/1, definitions/1, wit_err_is_error/1,
         errors_are_tool_errors/1, cancel_stops_the_runner/1, deadline_answers_first/1,
         remove_takes_tools_out/1, unregister/1, registry_stop_takes_tools_out/1,
         component_owner/1, native_tool_is_never_replaced/1, unsupported_types/1,
         not_started/1]).

all() ->
    [list_and_call, same_answer_as_native, definitions, wit_err_is_error,
     errors_are_tool_errors, cancel_stops_the_runner, deadline_answers_first,
     remove_takes_tools_out, unregister, registry_stop_takes_tools_out,
     component_owner, native_tool_is_never_replaced, unsupported_types,
     not_started].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, _} = application:ensure_all_started(barrel_mcp),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(barrel_mcp),
    ok.

init_per_testcase(not_started, Config) ->
    Config;
init_per_testcase(_TC, Config) ->
    Port = free_port(),
    {ok, _} = barrel_mcp:start_http_stream(#{port => Port}),
    {ok, Client} = barrel_mcp_client:start(
                     #{transport => {http, <<"http://127.0.0.1:", (integer_to_binary(Port))/binary,
                                             "/mcp">>}}),
    ok = wait_ready(Client),
    {ok, Reg} = wasm_tools:start_link(#{}),
    unlink(Reg),
    [{client, Client}, {registry, Reg} | Config].

end_per_testcase(not_started, _Config) ->
    ok;
end_per_testcase(_TC, Config) ->
    barrel_mcp_client:close(?config(client, Config)),
    quietly(fun() -> wasm_tools:stop(?config(registry, Config)) end),
    quietly(fun() -> barrel_mcp:stop_http_stream() end),
    ok.

quietly(Fun) ->
    try Fun() catch _:_ -> ok end.

%% A native tool of the application, registered without an owner.
native(_Args, _Ctx) ->
    <<"native">>.

%%% ---------------------------------------------------------------- cases ---

list_and_call(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{namespace => <<"calc">>}),
    {ok, #{names := [<<"calc_add">>, <<"calc_multiply">>]}} =
        wasm_tools_mcp:register(Reg, #{}),
    Names = tool_names(Client),
    ?assert(lists:member(<<"calc_add">>, Names)),
    ?assert(lists:member(<<"calc_multiply">>, Names)),
    {ok, R} = barrel_mcp_client:call_tool(Client, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    #{<<"structuredContent">> := #{<<"result">> := 42}} = R,
    false = maps:get(<<"isError">>, R, false),
    [#{<<"type">> := <<"text">>, <<"text">> := Text}] = maps:get(<<"content">>, R),
    ?assertEqual(#{<<"result">> => 42}, json:decode(Text)).

%% The same component, the same call, natively and over MCP.
same_answer_as_native(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("data_transform"), #{namespace => <<"d">>}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{tools => [<<"d_normalize">>, <<"d_checksum">>]}),
    Person = #{<<"name">> => <<" Ada ">>, <<"age">> => 36, <<"email">> => <<"A@X.org">>,
               <<"tags">> => [<<"b">>, <<"A">>]},
    {ok, {ok, Native}} =
        wasm_tools:call(Reg, <<"d_normalize">>,
                        #{<<"p">> => Person#{<<"email">> => {some, <<"A@X.org">>}}}),
    {ok, #{<<"structuredContent">> := #{<<"result">> := Mcp}}} =
        barrel_mcp_client:call_tool(Client, <<"d_normalize">>, #{<<"p">> => Person}),
    ?assertEqual(maps:get(<<"name">>, Native), maps:get(<<"name">>, Mcp)),
    ?assertEqual({some, maps:get(<<"email">>, Mcp)}, maps:get(<<"email">>, Native)),
    ?assertEqual(maps:get(<<"tags">>, Native), maps:get(<<"tags">>, Mcp)),
    {ok, Sum} = wasm_tools:call(Reg, <<"d_checksum">>, #{<<"data">> => <<"hello">>}),
    {ok, #{<<"structuredContent">> := #{<<"result">> := SumJson}}} =
        barrel_mcp_client:call_tool(Client, <<"d_checksum">>,
                                    #{<<"data">> => base64:encode(<<"hello">>)}),
    ?assertEqual(integer_to_binary(Sum), SumJson).

definitions(Config) ->
    {Client, Reg} = cr(Config),
    Meta = #{<<"add">> => #{title => <<"Add">>, description => <<"Add two integers">>,
                            annotations => #{read_only => true, idempotent => true}}},
    {ok, _} = wasm_tools:add(Reg, load("calculator", #{meta => Meta}), #{}),
    {ok, _} = wasm_tools:add(Reg, load("http_client",
                                       #{capabilities => #{http => [<<"api.example.com">>]}}),
                             #{namespace => <<"web">>}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    {ok, Tools} = barrel_mcp_client:list_tools(Client),
    Add = find(<<"add">>, Tools),
    #{<<"title">> := <<"Add">>, <<"description">> := <<"Add two integers">>,
      <<"inputSchema">> := #{<<"required">> := [<<"a">>, <<"b">>]},
      <<"outputSchema">> := #{<<"properties">> := #{<<"result">> := _}},
      <<"annotations">> := #{<<"readOnlyHint">> := true, <<"idempotentHint">> := true,
                             <<"openWorldHint">> := false}} = Add,
    %% A component that may reach the network says so.
    #{<<"annotations">> := #{<<"openWorldHint">> := true}} = find(<<"web_fetch">>, Tools),
    #{<<"description">> := <<"Calls multiply of a WebAssembly component">>} =
        find(<<"multiply">>, Tools).

wit_err_is_error(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("data_transform"), #{exports => [<<"normalize">>]}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    {ok, R} = barrel_mcp_client:call_tool(
                Client, <<"normalize">>,
                #{<<"p">> => #{<<"name">> => <<" ">>, <<"age">> => 1, <<"tags">> => []}}),
    true = maps:get(<<"isError">>, R),
    [#{<<"text">> := Text}] = maps:get(<<"content">>, R),
    ?assertEqual(#{<<"tag">> => <<"empty-name">>}, json:decode(Text)).

errors_are_tool_errors(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {ok, _} = wasm_tools:add(Reg, load("limits", #{limits => #{fuel => 1000}}), #{}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    Error = fun(Name, Args) ->
                    {ok, #{<<"isError">> := true, <<"content">> := [#{<<"text">> := T}]}} =
                        barrel_mcp_client:call_tool(Client, Name, Args),
                    T
            end,
    <<"argument: ", _/binary>> = Error(<<"add">>, #{<<"a">> => 1 bsl 40, <<"b">> => 1}),
    <<"argument: ", _/binary>> = Error(<<"add">>, #{<<"a">> => 1}),
    <<"exhaustion: ", _/binary>> = Error(<<"spin">>, #{<<"n">> => 1000000}),
    <<"trap: ", _/binary>> = Error(<<"boom">>, #{}).

cancel_stops_the_runner(Config) ->
    {Client, Reg} = cr(Config),
    Test = self(),
    Kv = fun(<<"get">>, _, _) -> Test ! {runner, self()}, receive never -> none end;
            (<<"put">>, _, _) -> undefined
         end,
    {ok, _} = wasm_tools:add(Reg, load("custom_host",
                                       #{host => #{<<"example:app/kv">> => Kv},
                                         limits => #{timeout => 30000}}), #{}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    Caller = spawn(fun() -> barrel_mcp_client:call_tool(Client, <<"run">>,
                                                        #{<<"key">> => <<"k">>}) end),
    Runner = receive {runner, R} -> R after 5000 -> ct:fail(no_runner) end,
    Mon = monitor(process, Runner),
    %% The process waiting on the client's call goes away: the client cancels.
    exit(Caller, kill),
    receive {'DOWN', Mon, process, Runner, _} -> ok
    after 3000 -> ct:fail(runner_still_running)
    end.

deadline_answers_first(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("limits", #{limits => #{fuel => infinity,
                                                               timeout => 200}}),
                             #{exports => [<<"forever">>]}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    {ok, #{<<"isError">> := true, <<"content">> := [#{<<"text">> := T}]}} =
        barrel_mcp_client:call_tool(Client, <<"forever">>, #{}),
    <<"timeout: ", _/binary>> = T.

remove_takes_tools_out(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    ok = wasm_tools:remove(Reg, [<<"add">>]),
    Names = tool_names(Client),
    ?assertNot(lists:member(<<"add">>, Names)),
    ?assert(lists:member(<<"multiply">>, Names)),
    %% barrel_mcp answers a name it does not have as a tool error.
    {ok, #{<<"isError">> := true, <<"content">> := [#{<<"text">> := <<"Unknown tool: add">>}]}} =
        barrel_mcp_client:call_tool(Client, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}).

unregister(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {ok, Exposed} = wasm_tools_mcp:register(Reg, #{tools => [<<"add">>]}),
    ?assert(lists:member(<<"add">>, tool_names(Client))),
    ok = wasm_tools_mcp:unregister(Exposed),
    ?assertNot(lists:member(<<"add">>, tool_names(Client))),
    %% Still a tool of the registry, natively.
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    %% Removing it later does not touch MCP again.
    ok = wasm_tools:remove(Reg, [<<"add">>]).

registry_stop_takes_tools_out(Config) ->
    {Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    ?assert(lists:member(<<"add">>, tool_names(Client))),
    %% Killed, so it runs no terminate: barrel_mcp drops what it owned.
    exit(Reg, kill),
    wait_until(fun() -> not lists:member(<<"add">>, tool_names(Client)) end).

component_owner(Config) ->
    {Client, _Reg} = cr(Config),
    {error, #{kind := bad_option}} = wasm_tools_mcp:register(load("calculator"), #{}),
    Test = self(),
    Owner = spawn(fun() ->
                          Calc = load("calculator"),
                          Test ! {registered, wasm_tools_mcp:register(Calc,
                                                                      #{namespace => <<"own">>})},
                          receive stop -> ok end
                  end),
    {ok, #{names := [<<"own_add">>, <<"own_multiply">>]}} =
        receive {registered, R} -> R after 5000 -> ct:fail(no_register) end,
    {ok, #{<<"structuredContent">> := #{<<"result">> := 3}}} =
        barrel_mcp_client:call_tool(Client, <<"own_add">>, #{<<"a">> => 1, <<"b">> => 2}),
    Owner ! stop,
    wait_until(fun() -> not lists:member(<<"own_add">>, tool_names(Client)) end).

native_tool_is_never_replaced(Config) ->
    {Client, Reg} = cr(Config),
    ok = barrel_mcp:reg_tool(<<"add">>, ?MODULE, native, #{}),
    try
        {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
        {error, #{class := invalid, kind := name_conflict}} = wasm_tools_mcp:register(Reg, #{}),
        %% Nothing of the batch was registered, and the native tool still answers.
        ?assertNot(lists:member(<<"multiply">>, tool_names(Client))),
        {ok, #{<<"content">> := [#{<<"text">> := <<"native">>}]}} =
            barrel_mcp_client:call_tool(Client, <<"add">>, #{})
    after
        barrel_mcp:unreg_tool(<<"add">>)
    end.

unsupported_types(Config) ->
    {_Client, Reg} = cr(Config),
    {ok, _} = wasm_tools:add(Reg, load("erlang_wasm/vectors"),
                             #{exports => [<<"echo-u32">>]}),
    {ok, _} = wasm_tools_mcp:register(Reg, #{}),
    {error, #{kind := unknown_tool}} = wasm_tools_mcp:register(Reg, #{tools => [<<"nope">>]}).

not_started(_Config) ->
    ok = application:stop(barrel_mcp),
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = wasm_tools:add(Reg, load("calculator"), #{}),
    {error, #{class := link, kind := barrel_mcp_not_started}} =
        wasm_tools_mcp:register(Reg, #{}),
    %% The native API does not care.
    {ok, 3} = wasm_tools:call(Reg, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    unlink(Reg),
    wasm_tools:stop(Reg),
    {ok, _} = application:ensure_all_started(barrel_mcp).

%%% -------------------------------------------------------------- helpers ---

cr(Config) ->
    {?config(client, Config), ?config(registry, Config)}.

load(Name) ->
    load(Name, #{}).

load(Name, Opts) ->
    {ok, C} = wasm_tools_test:load({file, wasm_tools_test:fixture(Name)}, Opts),
    C.

tool_names(Client) ->
    {ok, Tools} = barrel_mcp_client:list_tools(Client),
    [N || #{<<"name">> := N} <- Tools].

find(Name, Tools) ->
    case [T || #{<<"name">> := N} = T <- Tools, N =:= Name] of
        [T] -> T;
        [] -> ct:fail({no_tool, Name})
    end.

free_port() ->
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    Port.

wait_ready(Client) ->
    wait_ready(Client, 50).

wait_ready(_Client, 0) ->
    {error, not_ready};
wait_ready(Client, N) ->
    case barrel_mcp_client:list_tools(Client) of
        {ok, _} -> ok;
        _ -> timer:sleep(50), wait_ready(Client, N - 1)
    end.

wait_until(Fun) ->
    wait_until(Fun, 50).

wait_until(_Fun, 0) ->
    ct:fail(condition_never_met);
wait_until(Fun, N) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(50), wait_until(Fun, N - 1)
    end.
