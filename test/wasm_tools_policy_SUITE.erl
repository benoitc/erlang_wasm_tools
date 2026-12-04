-module(wasm_tools_policy_SUITE).
-moduledoc """
Capabilities and limits (`wasm_tools_policy`).

The `checks` group covers what is refused at load. The `enforced` group runs
real components with the imports and limits a policy gives, through
erlang_wasm's supported `wasm_component:instantiate/3` and `call/4`, to show
each grant reaches only what it names and each limit stops what it bounds.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0, init_per_group/2, end_per_group/2]).
-export([nothing_by_default/1, unknown_capability/1, http_hosts/1, http_addresses/1,
         bad_http/1, http_reaches_only_its_hosts/1, sockets_need_network/1,
         bad_mounts/1, bad_env/1, bad_config/1, bad_network/1, limits_presets/1,
         bad_limits/1, clamp_only_lowers/1, open_world/1,
         fuel_stops_a_loop/1, memory_limit_stops_growth/1,
         network_reaches_only_its_grant/1, env_is_only_what_is_given/1,
         filesystem_is_only_the_mounts/1]).

all() ->
    [{group, checks}, {group, enforced}].

groups() ->
    [{checks, [parallel],
      [nothing_by_default, unknown_capability, http_hosts, http_addresses, bad_http,
       bad_mounts, bad_env, bad_config, bad_network, limits_presets, bad_limits,
       clamp_only_lowers, open_world]},
     {enforced, [],
      [fuel_stops_a_loop, memory_limit_stops_growth, network_reaches_only_its_grant,
       env_is_only_what_is_given, filesystem_is_only_the_mounts,
       http_reaches_only_its_hosts, sockets_need_network]}].

init_per_group(enforced, Config) ->
    {ok, Apps} = application:ensure_all_started(wasm),
    [{apps, Apps} | Config];
init_per_group(_, Config) ->
    Config.

end_per_group(_, _Config) ->
    ok.

%%% --------------------------------------------------------------- checks ---

nothing_by_default(_) ->
    {ok, P} = wasm_tools_policy:new(#{}, untrusted),
    ?assertEqual((wasm_limits:untrusted())#{min_heap_words => 32768},
                 wasm_tools_policy:limits(P)),
    ?assertEqual(32768, wasm_tools_policy:min_heap_words(P)),
    ?assertEqual(1000, wasm_tools_policy:timeout(P)),
    Opts = wasm_tools_policy:instance_opts(P),
    ?assertEqual(lists:sort([fuel, max_depth, max_memory_pages, max_host_calls,
                             resource_closer]),
                 lists:sort(maps:keys(Opts))),
    %% wasi:sockets links, under a grant that refuses everything.
    Imports = wasm_tools_policy:wasi_imports(P),
    ?assertNotEqual([], [K || {Iface, _} = K <- maps:keys(Imports),
                              binary:match(Iface, <<"wasi:sockets">>) =/= nomatch]),
    ?assertNot(wasm_tools_policy:open_world(P)).

unknown_capability(_) ->
    {error, #{class := invalid, kind := bad_capability, ctx := #{capability := shell}}} =
        wasm_tools_policy:new(#{shell => true}, untrusted),
    {error, #{kind := bad_capability}} = wasm_tools_policy:new([], untrusted).

http_hosts(_) ->
    {ok, P} = wasm_tools_policy:new(
                #{http => [<<"api.example.com">>, <<"*.example.org">>,
                           {<<"internal.example.net">>, 8443}]}, untrusted),
    Ask = fun(Scheme, Host, Port) ->
                  wasm_tools_policy:authorize(P, #{scheme => Scheme, host => Host,
                                                   port => Port})
          end,
    allow = Ask(<<"https">>, <<"api.example.com">>, 443),
    allow = Ask(<<"http">>, <<"api.example.com">>, 80),
    allow = Ask(<<"https">>, <<"API.Example.COM">>, 443),
    %% Without a port, only the scheme's own.
    deny = Ask(<<"https">>, <<"api.example.com">>, 80),
    deny = Ask(<<"https">>, <<"api.example.com">>, 8443),
    allow = Ask(<<"https">>, <<"internal.example.net">>, 8443),
    deny = Ask(<<"https">>, <<"internal.example.net">>, 443),
    %% A wildcard is for subdomains, not the domain itself.
    allow = Ask(<<"https">>, <<"a.example.org">>, 443),
    allow = Ask(<<"https">>, <<"a.b.example.org">>, 443),
    deny = Ask(<<"https">>, <<"example.org">>, 443),
    deny = Ask(<<"https">>, <<"badexample.org">>, 443),
    deny = Ask(<<"https">>, <<"example.com">>, 443),
    deny = Ask(<<"https">>, <<"api.example.com.evil.test">>, 443),
    ?assert(wasm_tools_policy:open_world(P)),
    %% No http capability: nothing goes.
    {ok, None} = wasm_tools_policy:new(#{}, untrusted),
    deny = wasm_tools_policy:authorize(None, #{scheme => <<"https">>,
                                               host => <<"api.example.com">>, port => 443}),
    %% http opens no socket: wasi:sockets stays under the grant that refuses
    %% everything (`sockets_need_network').
    ok.

http_addresses(_) ->
    {ok, P} = wasm_tools_policy:new(#{http => [<<"api.example.com">>,
                                               {<<"127.0.0.1">>, 8080}]}, untrusted),
    Resolved = fun(Address) ->
                       wasm_tools_policy:authorize(
                         P, #{scheme => <<"https">>, host => <<"api.example.com">>,
                              port => 443, address => Address})
               end,
    allow = Resolved({93, 184, 216, 34}),
    allow = Resolved({16#2606, 16#2800, 16#220, 1, 16#248, 16#1893, 16#25C8, 16#1946}),
    %% A public name that resolves to a private address is refused.
    lists:foreach(
      fun(A) -> deny = Resolved(A) end,
      [{127, 0, 0, 1}, {10, 1, 2, 3}, {172, 16, 0, 1}, {192, 168, 1, 1},
       {169, 254, 169, 254}, {100, 64, 0, 1}, {0, 0, 0, 0}, {224, 0, 0, 1},
       {0, 0, 0, 0, 0, 0, 0, 1}, {0, 0, 0, 0, 0, 16#FFFF, 16#7F00, 1},
       {16#FD00, 0, 0, 0, 0, 0, 0, 1}, {16#FE80, 0, 0, 0, 0, 0, 0, 1}]),
    %% A literal address listed is reached, on its port only.
    Literal = fun(Port, Address) ->
                      wasm_tools_policy:authorize(
                        P, #{scheme => <<"http">>, host => <<"127.0.0.1">>, port => Port,
                             address => Address})
              end,
    allow = wasm_tools_policy:authorize(P, #{scheme => <<"http">>, host => <<"127.0.0.1">>,
                                             port => 8080}),
    allow = Literal(8080, {127, 0, 0, 1}),
    deny = Literal(8081, {127, 0, 0, 1}),
    deny = wasm_tools_policy:authorize(P, #{scheme => <<"http">>, host => <<"127.0.0.2">>,
                                            port => 8080}).

bad_http(_) ->
    lists:foreach(
      fun(Hosts) ->
              {error, #{kind := bad_capability, ctx := #{capability := http}}} =
                  wasm_tools_policy:new(#{http => Hosts}, untrusted)
      end,
      [[], [<<"not a host!">>], [<<"*.">>], [<<"*">>], [{<<"a.com">>, 0}],
       [{<<"a.com">>, 70000}], ["a.com"], [<<"-a.com">>], a_host]).

bad_mounts(Config) ->
    Dir = ?config(priv_dir, Config),
    {ok, _} = wasm_tools_policy:new(#{filesystem => [{<<"/data">>, Dir, read_only}]},
                                    untrusted),
    Bad = [[{<<"/data">>, filename:join(Dir, "missing"), read_only}],
           [{<<"/data">>, Dir, read_mostly}],
           [{"/data", Dir, read_only}],
           [{<<>>, Dir, read_only}],
           [{<<"/a">>, Dir, read_only}, {<<"/a">>, Dir, read_write}],
           not_a_list],
    lists:foreach(
      fun(Mounts) ->
              {error, #{kind := bad_capability, ctx := #{capability := filesystem}}} =
                  wasm_tools_policy:new(#{filesystem => Mounts}, untrusted)
      end, Bad).

bad_env(_) ->
    {ok, _} = wasm_tools_policy:new(#{env => #{<<"A">> => <<"1">>}}, untrusted),
    lists:foreach(
      fun(Env) ->
              {error, #{kind := bad_capability, ctx := #{capability := env}}} =
                  wasm_tools_policy:new(#{env => Env}, untrusted)
      end,
      [[{"A", <<"1">>}], [{<<"A">>, 1}], [{<<"A=B">>, <<"1">>}],
       [{<<"A">>, <<"1">>}, {<<"A">>, <<"2">>}], [{<<>>, <<"1">>}], env]).

%% erlang_wasm raises on a key or value that is not UTF-8 when it builds the
%% imports; the policy refuses it at load instead, with the other bad shapes.
bad_config(_) ->
    {ok, P} = wasm_tools_policy:new(#{config => #{<<"k">> => <<"v">>}}, untrusted),
    ?assertMatch(#{{<<"wasi:config/store">>, <<"get">>} := _},
                 wasm_tools_policy:wasi_imports(P)),
    {ok, None} = wasm_tools_policy:new(#{}, untrusted),
    ?assertEqual([], [K || {<<"wasi:config/", _/binary>>, _} = K
                               <- maps:keys(wasm_tools_policy:wasi_imports(None))]),
    lists:foreach(
      fun(Values) ->
              {error, #{kind := bad_capability, ctx := #{capability := config}}} =
                  wasm_tools_policy:new(#{config => Values}, untrusted)
      end,
      [[{"k", <<"v">>}], [{<<"k">>, 1}], [{<<"k">>, <<"a">>}, {<<"k">>, <<"b">>}],
       [{<<255>>, <<"v">>}], [{<<"k">>, <<16#C3>>}], #{<<"k">> => <<255, 254>>},
       config]).

bad_network(_) ->
    {ok, _} = wasm_tools_policy:new(
                #{network => #{connect => [{tcp, <<"127.0.0.1">>, 80}]}}, untrusted),
    lists:foreach(
      fun(Grant) ->
              {error, #{kind := bad_capability, ctx := #{capability := network}}} =
                  wasm_tools_policy:new(#{network => Grant}, untrusted)
      end,
      [#{connect => [{sctp, <<"127.0.0.1">>, 80}]}, #{resolve => sometimes},
       #{connect => nope}, [{tcp, <<"127.0.0.1">>, 80}]]).

limits_presets(_) ->
    {ok, T} = wasm_tools_policy:new(#{}, trusted),
    ?assertEqual(infinity, wasm_tools_policy:timeout(T)),
    ?assertEqual(infinity, wasm_tools_policy:heap_words(T)),
    {ok, M} = wasm_tools_policy:new(#{}, #{fuel => 5, timeout => 50}),
    #{fuel := 5, timeout := 50, max_memory_pages := 256} = wasm_tools_policy:limits(M).

bad_limits(_) ->
    {error, #{kind := bad_limit, ctx := #{limit := speed}}} =
        wasm_tools_policy:new(#{}, #{speed => 1}),
    {error, #{kind := bad_limit, ctx := #{limits := [fuel]}}} =
        wasm_tools_policy:new(#{}, #{fuel => -1}),
    %% A call that never ends needs the trusted preset, said out loud.
    {error, #{kind := bad_limit, ctx := #{limit := timeout}}} =
        wasm_tools_policy:new(#{}, #{timeout => infinity}),
    {error, #{kind := bad_limit}} = wasm_tools_policy:new(#{}, lenient),
    {error, #{kind := bad_limit, ctx := #{limits := [min_heap_words]}}} =
        wasm_tools_policy:new(#{}, #{min_heap_words => -1}).

clamp_only_lowers(_) ->
    {ok, P} = wasm_tools_policy:new(#{}, #{fuel => 1000, timeout => 200}),
    {ok, Lower} = wasm_tools_policy:clamp(P, #{fuel => 10, timeout => 50}),
    #{fuel := 10, timeout := 50} = wasm_tools_policy:limits(Lower),
    {ok, Same} = wasm_tools_policy:clamp(P, #{fuel => 1000000, timeout => infinity}),
    #{fuel := 1000, timeout := 200} = wasm_tools_policy:limits(Same),
    {ok, T} = wasm_tools_policy:new(#{}, trusted),
    {ok, Bounded} = wasm_tools_policy:clamp(T, #{timeout => 75}),
    ?assertEqual(75, wasm_tools_policy:timeout(Bounded)),
    {error, #{kind := bad_limit}} = wasm_tools_policy:clamp(P, #{speed => 1}),
    %% The heap floor is lowered like any limit, and never exceeds the bound.
    {ok, NoFloor} = wasm_tools_policy:clamp(P, #{min_heap_words => 0}),
    ?assertEqual(0, wasm_tools_policy:min_heap_words(NoFloor)),
    {ok, Small} = wasm_tools_policy:new(#{}, #{max_heap_words => 1000}),
    ?assertEqual(1000, wasm_tools_policy:min_heap_words(Small)),
    {error, #{kind := bad_limit}} = wasm_tools_policy:clamp(P, #{fuel => 0}).

open_world(_) ->
    {ok, P} = wasm_tools_policy:new(#{network => #{connect => []}}, untrusted),
    ?assert(wasm_tools_policy:open_world(P)).

%%% ------------------------------------------------------------- enforced ---

fuel_stops_a_loop(_) ->
    {ok, P} = wasm_tools_policy:new(#{}, #{fuel => 100000}),
    {error, #{class := exhaustion, kind := out_of_fuel}} =
        call(P, "limits", <<"spin">>, {[u64], u64}, [100000000]),
    {ok, _} = call(P, "limits", <<"spin">>, {[u64], u64}, [10]).

%% Past `max_memory_pages', memory.grow returns -1 and a Rust guest aborts in
%% its allocator: a trap, whose context says the limit refused a grow first.
memory_limit_stops_growth(_) ->
    {ok, Small} = wasm_tools_policy:new(#{}, #{max_memory_pages => 64}),
    {error, #{class := trap, ctx := #{memory_limit := #{max_pages := 64}}}} =
        call(Small, "limits", <<"grow">>, {[u32], u32}, [8]),
    {ok, Big} = wasm_tools_policy:new(#{}, #{max_memory_pages => 1024}),
    {ok, Pages} = call(Big, "limits", <<"grow">>, {[u32], u32}, [8]),
    ?assert(Pages > 128).

network_reaches_only_its_grant(_) ->
    {Port, Server} = wasm_tools_test:http_server(),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/hello">>,
    Sig = {[string], {result, {record, [{<<"status">>, u16}, {<<"body">>, string}]},
                      string}},
    {ok, None} = wasm_tools_policy:new(#{}, untrusted),
    {ok, {error, Denied}} = call(None, "http_client", <<"fetch">>, Sig, [Url]),
    ?assertMatch({_, _}, binary:match(Denied, <<"HttpRequestDenied">>)),
    {ok, Other} = wasm_tools_policy:new(
                    #{network => #{connect => [{tcp, <<"127.0.0.1">>, Port + 1}]}},
                    untrusted),
    {ok, {error, _}} = call(Other, "http_client", <<"fetch">>, Sig, [Url]),
    {ok, Granted} = wasm_tools_policy:new(
                      #{network => #{connect => [{tcp, <<"127.0.0.1">>, Port}]}},
                      #{timeout => 5000}),
    {ok, {ok, #{<<"status">> := 200, <<"body">> := <<"hello">>}}} =
        call(Granted, "http_client", <<"fetch">>, Sig, [Url]),
    wasm_tools_test:stop_http_server(Server).

env_is_only_what_is_given(_) ->
    Env = {[], {list, {tuple, [string, string]}}},
    {ok, None} = wasm_tools_policy:new(#{}, untrusted),
    {ok, []} = call(None, "erlang_wasm/wasienv", <<"env">>, Env, []),
    {ok, Given} = wasm_tools_policy:new(#{env => #{<<"B">> => <<"2">>, <<"A">> => <<"1">>}},
                                        untrusted),
    {ok, [{<<"A">>, <<"1">>}, {<<"B">>, <<"2">>}]} =
        call(Given, "erlang_wasm/wasienv", <<"env">>, Env, []).

filesystem_is_only_the_mounts(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "mount"),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "note.txt"), <<"hi">>),
    Present = {[string], bool},
    {ok, Ro} = wasm_tools_policy:new(#{filesystem => [{<<"/">>, Dir, read_only}]},
                                     untrusted),
    {ok, true} = call(Ro, "erlang_wasm/wasifs", <<"present">>, Present, [<<"note.txt">>]),
    {ok, false} = call(Ro, "erlang_wasm/wasifs", <<"present">>, Present,
                       [<<"../outside.txt">>]),
    %% Read-only: the write fails in the guest, which unwraps it and traps.
    {error, #{class := trap}} =
        call(Ro, "erlang_wasm/wasifs", <<"write-file">>, {[string, {list, u8}], u64},
             [<<"new.txt">>, <<"x">>]),
    ?assertNot(filelib:is_file(filename:join(Dir, "new.txt"))),
    {ok, Rw} = wasm_tools_policy:new(#{filesystem => [{<<"/">>, Dir, read_write}]},
                                     untrusted),
    {ok, 1} = call(Rw, "erlang_wasm/wasifs", <<"write-file">>,
                   {[string, {list, u8}], u64}, [<<"new.txt">>, <<"x">>]),
    ?assert(filelib:is_file(filename:join(Dir, "new.txt"))),
    %% No mount: the guest finds no directory at all, and its unwrap traps.
    {ok, None} = wasm_tools_policy:new(#{}, untrusted),
    {error, #{class := trap}} =
        call(None, "erlang_wasm/wasifs", <<"present">>, Present, [<<"note.txt">>]).

http_reaches_only_its_hosts(_) ->
    {Port, Server} = wasm_tools_test:http_server(),
    P = integer_to_binary(Port),
    Sig = {[string], {result, {record, [{<<"status">>, u16}, {<<"body">>, string}]},
                      string}},
    {ok, Literal} = wasm_tools_policy:new(#{http => [{<<"127.0.0.1">>, Port}]},
                                          #{timeout => 5000}),
    {ok, {ok, #{<<"status">> := 200, <<"body">> := <<"hello">>}}} =
        call(Literal, "http_client", <<"fetch">>, Sig, [<<"http://127.0.0.1:", P/binary, "/">>]),
    %% `localhost' is a name allowed here, but it resolves to loopback.
    {ok, ByName} = wasm_tools_policy:new(#{http => [{<<"localhost">>, Port}]},
                                         #{timeout => 5000}),
    {ok, {error, Denied}} =
        call(ByName, "http_client", <<"fetch">>, Sig, [<<"http://localhost:", P/binary, "/">>]),
    ?assertMatch({_, _}, binary:match(Denied, <<"HttpRequestDenied">>)),
    {ok, {error, _}} =
        call(Literal, "http_client", <<"fetch">>, Sig,
             [<<"http://127.0.0.1:", (integer_to_binary(Port + 1))/binary, "/">>]),
    wasm_tools_test:stop_http_server(Server).

%% A component that opens a TCP connection: without the network capability it
%% links but cannot create a socket, and nothing reaches the server; with a
%% grant for the server's address it reaches it.
sockets_need_network(_) ->
    {Port, Server} = wasm_tools_test:echo_server(),
    Sig = {[u8, u8, u8, u8, u16, {list, u8}], {list, u8}},
    Args = [127, 0, 0, 1, Port, <<"ping">>],
    lists:foreach(
      fun(Caps) ->
              {ok, P} = wasm_tools_policy:new(Caps, #{timeout => 5000}),
              {error, #{class := trap}} = call(P, "erlang_wasm/wasitcp", <<"echo-to">>, Sig, Args)
      end,
      [#{}, #{http => [{<<"127.0.0.1">>, Port}]}]),
    receive {echo_connection, _} -> ct:fail(connection_without_grant) after 200 -> ok end,
    {ok, Granted} = wasm_tools_policy:new(
                      #{network => #{connect => [{tcp, <<"127.0.0.1">>, Port}]}},
                      #{timeout => 5000}),
    {ok, <<"ping">>} = call(Granted, "erlang_wasm/wasitcp", <<"echo-to">>, Sig, Args),
    receive {echo_connection, _} -> ok after 1000 -> ct:fail(no_connection) end,
    Server ! stop.

%%% -------------------------------------------------------------- helpers ---

%% One call in a process of its own that traps exits, as wasm_tools' runner
%% does: erlang_wasm 0.14.0 links an HTTP connection to the guest's process and
%% that connection exits `{shutdown, peer_closed}' when the server closes it,
%% which would kill a process that does not trap exits.
call(Policy, Fixture, Export, Sig, Args) ->
    {ok, Bin} = file:read_file(fixture(Fixture)),
    Self = self(),
    {Pid, Ref} =
        spawn_monitor(
          fun() ->
                  process_flag(trap_exit, true),
                  Self ! {self(), instance_call(Bin, Policy, Export, Sig, Args)}
          end),
    receive
        {Pid, R} -> erlang:demonitor(Ref, [flush]), R;
        {'DOWN', Ref, process, Pid, Other} -> ct:fail({runner_died, Other})
    after 10000 ->
        exit(Pid, kill),
        ct:fail(call_timeout)
    end.

instance_call(Bin, Policy, Export, Sig, Args) ->
    case wasm_component:instantiate(Bin, wasm_tools_policy:wasi_imports(Policy),
                                    wasm_tools_policy:instance_opts(Policy)) of
        {ok, Inst} ->
            try wasm_component:call(Inst, Export, Sig, Args)
            after wasm_component:destroy(Inst, fun wasi_preview2:close_resource/1)
            end;
        {error, _} = E ->
            E
    end.

fixture(Name) ->
    wasm_tools_test:fixture(Name).
