-module(wasm_tools_manage_SUITE).
-moduledoc """
The MCP management tools (`wasm_tools_mcp:register_management/2`), called by
a real MCP client: barrel_mcp's Streamable HTTP server in this node, and
`barrel_mcp_client`.

What they must keep: Wassette's names and input schemas, the sources the host
allows, and the registry's ceiling for every grant.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2,
         end_per_testcase/2]).
-export([registration_needs_a_ceiling_and_sources/1, wassette_definitions/1,
         load_list_unload/1, sources_are_enforced/1, env_grants/1,
         storage_and_network_grants/1, reset/1, search/1, some_tools_only/1,
         registry_stop_takes_them_out/1]).

-define(TWELVE, [<<"get-policy">>, <<"grant-environment-variable-permission">>,
                 <<"grant-network-permission">>, <<"grant-storage-permission">>,
                 <<"list-components">>, <<"load-component">>, <<"reset-permission">>,
                 <<"revoke-environment-variable-permission">>,
                 <<"revoke-network-permission">>, <<"revoke-storage-permission">>,
                 <<"search-components">>, <<"unload-component">>]).

all() ->
    [registration_needs_a_ceiling_and_sources, wassette_definitions, load_list_unload,
     sources_are_enforced, env_grants, storage_and_network_grants, reset, search,
     some_tools_only, registry_stop_takes_them_out].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, _} = application:ensure_all_started(barrel_mcp),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(barrel_mcp),
    ok.

init_per_testcase(Case, Config) ->
    %% Each case loads components: a fresh second keeps the node's load rate
    %% out of the way.
    timer:sleep(1100),
    Port = free_port(),
    {ok, _} = barrel_mcp:start_http_stream(#{port => Port}),
    {ok, Client} = barrel_mcp_client:start(
                     #{transport => {http, <<"http://127.0.0.1:", (integer_to_binary(Port))/binary,
                                             "/mcp">>}}),
    ok = wait_ready(Client),
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    Comps = filename:join(Dir, "components"),
    Data = filename:join(Dir, "data"),
    ok = filelib:ensure_path(Comps),
    ok = filelib:ensure_path(Data),
    {ok, _} = file:copy(wasm_tools_test:fixture("calculator"),
                        filename:join(Comps, "calc.wasm")),
    ok = file:write_file(filename:join(Data, "hello.txt"), <<"hi">>),
    [{client, Client}, {comps, Comps}, {data, Data} | Config].

end_per_testcase(_Case, Config) ->
    barrel_mcp_client:close(?config(client, Config)),
    quietly(fun() -> barrel_mcp:stop_http_stream() end),
    ok.

quietly(Fun) ->
    try Fun() catch _:_ -> ok end.

%%% ----------------------------------------------------------------- cases ---

registration_needs_a_ceiling_and_sources(Config) ->
    Sources = sources(Config),
    {ok, Open} = wasm_tools:start_link(#{}),
    {error, #{kind := no_ceiling}} =
        wasm_tools_mcp:register_management(Open, #{sources => Sources}),
    stop(Open),
    {ok, Reg} = wasm_tools:start_link(#{ceiling => #{}}),
    Bad = [#{},
           #{sources => []},
           #{sources => [<<"file:///srv/*.wasm">>]},
           #{sources => [<<"*">>]},
           #{sources => Sources, tools => [<<"load-component">>, <<"rm-rf">>]},
           #{sources => Sources, env => fun(_) -> error end}],
    _ = [{error, #{class := invalid, kind := bad_option}} =
             wasm_tools_mcp:register_management(Reg, B) || B <- Bad],
    ok = manage(Reg, #{sources => Sources}, 50),
    {ok, Tools} = barrel_mcp_client:list_tools(?config(client, Config)),
    ?assertEqual(?TWELVE, lists:sort([N || #{<<"name">> := N} <- Tools,
                                           lists:member(N, ?TWELVE)])),
    stop(Reg).

%% The names, descriptions and input schemas a Wassette client expects.
wassette_definitions(Config) ->
    Client = ?config(client, Config),
    Reg = registry(Config, #{}, #{}),
    {ok, Tools} = barrel_mcp_client:list_tools(Client),
    Listed = [T || #{<<"name">> := N} = T <- Tools, lists:member(N, ?TWELVE)],
    ?assertEqual(12, length(Listed)),
    #{<<"inputSchema">> := #{<<"properties">> := #{<<"path">> := #{<<"type">> := <<"string">>}},
                             <<"required">> := [<<"path">>]}} =
        find(<<"load-component">>, Tools),
    #{<<"inputSchema">> :=
          #{<<"required">> := [<<"component_id">>, <<"details">>],
            <<"properties">> :=
                #{<<"details">> := #{<<"required">> := [<<"uri">>, <<"access">>],
                                     <<"additionalProperties">> := false,
                                     <<"properties">> := #{<<"access">> := Access}}}}} =
        find(<<"grant-storage-permission">>, Tools),
    #{<<"contains">> := #{<<"const">> := <<"read">>}} = Access,
    #{<<"annotations">> := #{<<"readOnlyHint">> := true}} = find(<<"list-components">>, Tools),
    stop(Reg).

load_list_unload(Config) ->
    Client = ?config(client, Config),
    Reg = registry(Config, #{}, #{}),
    Path = file_uri(Config, "calc.wasm"),
    {ok, #{<<"status">> := <<"component loaded successfully">>, <<"id">> := <<"calc">>,
           <<"tools">> := [<<"calc_add">>, <<"calc_multiply">>]}} =
        mcall(Client, <<"load-component">>, #{<<"path">> => Path}),
    {ok, R} = barrel_mcp_client:call_tool(Client, <<"calc_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    #{<<"structuredContent">> := #{<<"result">> := 42}} = R,
    {ok, #{<<"total">> := 1,
           <<"components">> := [#{<<"id">> := <<"calc">>, <<"tools_count">> := 2,
                                  <<"schema">> := #{<<"tools">> := [Add, _]}}]}} =
        mcall(Client, <<"list-components">>, #{}),
    #{<<"name">> := <<"calc_add">>, <<"inputSchema">> := #{<<"type">> := <<"object">>}} = Add,
    {ok, #{<<"status">> := <<"component reloaded successfully">>}} =
        mcall(Client, <<"load-component">>, #{<<"path">> => Path}),
    {ok, #{<<"status">> := <<"component unloaded successfully">>}} =
        mcall(Client, <<"unload-component">>, #{<<"id">> => <<"calc">>}),
    ?assertNot(lists:member(<<"calc_add">>, tool_names(Client))),
    {ok, []} = wasm_tools:components(Reg),
    {error, #{<<"kind">> := <<"unknown_component">>}} =
        mcall(Client, <<"unload-component">>, #{<<"id">> => <<"calc">>}),
    stop(Reg).

sources_are_enforced(Config) ->
    Client = ?config(client, Config),
    Comps = ?config(comps, Config),
    Reg = registry(Config, #{}, #{sources => [<<"file://", (bin(Comps))/binary, "/*">>,
                                              <<"oci://ghcr.io/microsoft/*">>]}),
    Refused = fun(Path) ->
                      {error, #{<<"kind">> := Kind}} =
                          mcall(Client, <<"load-component">>, #{<<"path">> => Path}),
                      Kind
              end,
    <<"source_not_allowed">> = Refused(<<"file:///etc/x.wasm">>),
    <<"source_not_allowed">> = Refused(<<"file://", (bin(Comps))/binary, "x.wasm">>),
    <<"source_not_allowed">> = Refused(<<"oci://ghcr.io/other/x:latest">>),
    <<"source_not_allowed">> = Refused(<<"https://example.com/x.wasm">>),
    <<"bad_source">> = Refused(<<"file://", (bin(Comps))/binary, "/../../x.wasm">>),
    <<"bad_source">> = Refused(<<"file://", (bin(Comps))/binary, "/%2e%2e/x.wasm">>),
    <<"bad_source">> = Refused(<<"oci://ghcr.io/microsoft/../evil:latest">>),
    %% Allowed, but this registry has no fetcher.
    <<"no_fetcher">> = Refused(<<"oci://ghcr.io/microsoft/time-server-js:latest">>),
    {error, #{<<"kind">> := <<"bad_argument">>}} = mcall(Client, <<"load-component">>, #{}),
    {ok, []} = wasm_tools:components(Reg),
    stop(Reg).

%% A variable's value comes from the host's fun, and only for a name the
%% ceiling allows: the fun is never asked for another.
env_grants(Config) ->
    Client = ?config(client, Config),
    Self = self(),
    Env = fun(Id, Name) ->
                  Self ! {asked, Id, Name},
                  case Name of
                      <<"A">> -> {ok, <<"1">>};
                      _ -> error
                  end
          end,
    Reg = registry(Config, #{env => [<<"A">>, <<"C">>]}, #{env => Env}),
    {ok, _} = wasm_tools:install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                                 #{id => <<"env">>}),
    Grant = fun(Key) ->
                    mcall(Client, <<"grant-environment-variable-permission">>,
                          #{<<"component_id">> => <<"env">>,
                            <<"details">> => #{<<"key">> => Key}})
            end,
    {ok, #{<<"status">> := <<"permission granted successfully">>,
           <<"permission_type">> := <<"environment variable">>}} = Grant(<<"A">>),
    receive {asked, <<"env">>, <<"A">>} -> ok after 1000 -> ct:fail(not_asked) end,
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    {error, #{<<"kind">> := <<"beyond_ceiling">>}} = Grant(<<"B">>),
    receive {asked, _, <<"B">>} -> ct:fail(asked_beyond_ceiling) after 0 -> ok end,
    {error, #{<<"kind">> := <<"no_value">>}} = Grant(<<"C">>),
    {ok, #{<<"rules">> := #{<<"environment">> := [<<"A">>]}} = Policy} =
        mcall(Client, <<"get-policy">>, #{<<"component_id">> => <<"env">>}),
    %% The value never goes to the client.
    nomatch = binary:match(iolist_to_binary(json:encode(Policy)), <<"\"1\"">>),
    {ok, #{<<"status">> := <<"permission revoked">>}} =
        mcall(Client, <<"revoke-environment-variable-permission">>,
              #{<<"component_id">> => <<"env">>, <<"details">> => #{<<"key">> => <<"A">>}}),
    {ok, []} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    stop(Reg),
    %% Without a fun, no variable can be granted from MCP.
    NoFun = registry(Config, #{env => [<<"A">>]}, #{}),
    {ok, _} = wasm_tools:install(NoFun, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                                 #{id => <<"env">>}),
    {error, #{<<"kind">> := <<"no_value">>}} = Grant(<<"A">>),
    stop(NoFun).

storage_and_network_grants(Config) ->
    Client = ?config(client, Config),
    Data = bin(?config(data, Config)),
    Reg = registry(Config, #{filesystem => [{Data, read_only}], http => [<<"*.example.org">>]},
                   #{}),
    {ok, _} = wasm_tools:install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasifs")},
                                 #{id => <<"fs">>}),
    Storage = fun(Tool, Details) ->
                      mcall(Client, Tool, #{<<"component_id">> => <<"fs">>,
                                            <<"details">> => Details})
              end,
    Uri = <<"fs://", Data/binary>>,
    {error, #{<<"kind">> := <<"beyond_ceiling">>}} =
        Storage(<<"grant-storage-permission">>,
                #{<<"uri">> => Uri, <<"access">> => [<<"read">>, <<"write">>]}),
    {error, #{<<"kind">> := <<"beyond_ceiling">>}} =
        Storage(<<"grant-storage-permission">>,
                #{<<"uri">> => <<"fs:///etc">>, <<"access">> => [<<"read">>]}),
    {error, #{<<"kind">> := <<"bad_argument">>}} =
        Storage(<<"grant-storage-permission">>,
                #{<<"uri">> => <<Uri/binary, "/../..">>, <<"access">> => [<<"read">>]}),
    {error, #{<<"kind">> := <<"bad_argument">>}} =
        Storage(<<"grant-storage-permission">>,
                #{<<"uri">> => Uri, <<"access">> => [<<"write">>]}),
    {ok, _} = Storage(<<"grant-storage-permission">>,
                      #{<<"uri">> => Uri, <<"access">> => [<<"read">>]}),
    {ok, true} = wasm_tools:call(Reg, <<"fs_present">>, #{<<"name">> => <<"hello.txt">>}),
    Network = fun(Tool, Host) ->
                      mcall(Client, Tool, #{<<"component_id">> => <<"fs">>,
                                            <<"details">> => #{<<"host">> => Host}})
              end,
    {ok, _} = Network(<<"grant-network-permission">>, <<"api.example.org">>),
    {ok, _} = Network(<<"grant-network-permission">>, <<"eu.example.org:8443">>),
    {error, #{<<"kind">> := <<"beyond_ceiling">>}} =
        Network(<<"grant-network-permission">>, <<"example.com">>),
    {ok, #{<<"rules">> := Rules, <<"policy_info">> := #{<<"source_uri">> := <<"file://", _/binary>>}}} =
        mcall(Client, <<"get-policy">>, #{<<"component_id">> => <<"fs">>}),
    #{<<"storage">> := [#{<<"uri">> := Uri, <<"access">> := [<<"read">>]}],
      <<"network">> := [<<"api.example.org">>, <<"eu.example.org:8443">>],
      <<"sockets">> := false, <<"limits">> := <<"untrusted">>} = Rules,
    {ok, _} = Network(<<"revoke-network-permission">>, <<"api.example.org">>),
    {ok, _} = Storage(<<"revoke-storage-permission">>, #{<<"uri">> => Uri}),
    {ok, #{capabilities := Caps}} = wasm_tools:policy(Reg, <<"fs">>),
    ?assertEqual(#{http => [{<<"eu.example.org">>, 8443}]}, Caps),
    ?assertNotEqual({ok, true},
                    wasm_tools:call(Reg, <<"fs_present">>, #{<<"name">> => <<"hello.txt">>})),
    stop(Reg).

reset(Config) ->
    Client = ?config(client, Config),
    Reg = registry(Config, #{http => [<<"api.example.org">>]}, #{}),
    {ok, _} = wasm_tools:install(Reg, {file, wasm_tools_test:fixture("calculator")},
                                 #{id => <<"calc">>, capabilities => #{http => [<<"api.example.org">>]}}),
    {ok, #{<<"status">> := <<"permissions reset successfully">>}} =
        mcall(Client, <<"reset-permission">>, #{<<"component_id">> => <<"calc">>}),
    {ok, #{capabilities := Caps, limits := untrusted}} = wasm_tools:policy(Reg, <<"calc">>),
    ?assertEqual(#{}, Caps),
    {error, #{<<"kind">> := <<"unknown_component">>, <<"id">> := <<"nope">>}} =
        mcall(Client, <<"reset-permission">>, #{<<"component_id">> => <<"nope">>}),
    stop(Reg).

search(Config) ->
    Client = ?config(client, Config),
    Catalog = [#{name => <<"Time Server">>, description => <<"A time server in JavaScript">>,
                 uri => <<"oci://ghcr.io/microsoft/time-server-js:latest">>},
               #{name => <<"Fetch">>, description => <<"A fetch component written in Rust">>,
                 uri => <<"oci://ghcr.io/microsoft/fetch-rs:latest">>},
               #{name => <<"Server Status">>, description => <<"Pings a server">>,
                 uri => <<"oci://ghcr.io/x/status:latest">>}],
    Reg = registry(Config, #{}, #{catalog => Catalog}),
    Names = fun(Args) ->
                    {ok, #{<<"status">> := <<"Component list found">>,
                           <<"components">> := Found}} =
                        mcall(Client, <<"search-components">>, Args),
                    [N || #{<<"name">> := N} <- Found]
            end,
    [<<"Time Server">>, <<"Fetch">>, <<"Server Status">>] = Names(#{}),
    [<<"Fetch">>] = Names(#{<<"query">> => <<"RUST">>}),
    [<<"Server Status">>, <<"Time Server">>] = Names(#{<<"query">> => <<"server">>}),
    [] = Names(#{<<"query">> => <<"python">>}),
    stop(Reg).

some_tools_only(Config) ->
    Client = ?config(client, Config),
    {ok, Reg} = wasm_tools:start_link(#{ceiling => #{}}),
    unlink(Reg),
    ok = manage(Reg, #{sources => sources(Config),
                       tools => [<<"list-components">>, <<"get-policy">>]}, 50),
    Exposed = #{names => [<<"get-policy">>, <<"list-components">>], owner => Reg,
                registry => Reg, scope => undefined},
    Listed = [N || N <- tool_names(Client), lists:member(N, ?TWELVE)],
    ?assertEqual([<<"get-policy">>, <<"list-components">>], lists:sort(Listed)),
    ok = wasm_tools_mcp:unregister(Exposed),
    [] = [N || N <- tool_names(Client), lists:member(N, ?TWELVE)],
    stop(Reg).

registry_stop_takes_them_out(Config) ->
    Client = ?config(client, Config),
    Reg = registry(Config, #{}, #{}),
    {ok, _} = mcall(Client, <<"load-component">>, #{<<"path">> => file_uri(Config, "calc.wasm")}),
    stop(Reg),
    ok = wait_until(fun() ->
                            Names = tool_names(Client),
                            not lists:member(<<"load-component">>, Names)
                                andalso not lists:member(<<"calc_add">>, Names)
                    end).

%%% -------------------------------------------------------------- helpers ---

registry(Config, Ceiling, Opts) ->
    {ok, Reg} = wasm_tools:start_link(#{ceiling => Ceiling}),
    unlink(Reg),
    ok = manage(Reg, maps:merge(#{sources => sources(Config)}, Opts), 50),
    Reg.

%% barrel_mcp drops a stopped registry's tools when it sees the registry go,
%% a moment after: until then their names are taken.
manage(Reg, Opts, Tries) ->
    case wasm_tools_mcp:register_management(Reg, Opts) of
        {ok, _} -> ok;
        {error, #{kind := name_conflict}} when Tries > 1 ->
            timer:sleep(20),
            manage(Reg, Opts, Tries - 1)
    end.

stop(Reg) ->
    quietly(fun() -> wasm_tools:stop(Reg) end).

sources(Config) ->
    [<<"file://", (bin(?config(comps, Config)))/binary, "/*">>].

file_uri(Config, Name) ->
    <<"file://", (bin(filename:join(?config(comps, Config), Name)))/binary>>.

bin(S) -> unicode:characters_to_binary(S).

%% A management call, its JSON text decoded.
mcall(Client, Name, Args) ->
    {ok, #{<<"content">> := [#{<<"type">> := <<"text">>, <<"text">> := T}]} = R} =
        barrel_mcp_client:call_tool(Client, Name, Args),
    case maps:get(<<"isError">>, R, false) of
        false -> {ok, json:decode(T)};
        true -> {error, json:decode(T)}
    end.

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
