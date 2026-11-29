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
-export([nothing_by_default/1, unknown_capability/1, http_waits_for_erlang_wasm/1,
         bad_mounts/1, bad_env/1, bad_network/1, limits_presets/1,
         bad_limits/1, clamp_only_lowers/1, open_world/1,
         fuel_stops_a_loop/1, memory_limit_stops_growth/1,
         network_reaches_only_its_grant/1, env_is_only_what_is_given/1,
         filesystem_is_only_the_mounts/1]).

all() ->
    [{group, checks}, {group, enforced}].

groups() ->
    [{checks, [parallel],
      [nothing_by_default, unknown_capability, http_waits_for_erlang_wasm,
       bad_mounts, bad_env, bad_network, limits_presets, bad_limits,
       clamp_only_lowers, open_world]},
     {enforced, [],
      [fuel_stops_a_loop, memory_limit_stops_growth, network_reaches_only_its_grant,
       env_is_only_what_is_given, filesystem_is_only_the_mounts]}].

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
    ?assertEqual(wasm_limits:untrusted(), wasm_tools_policy:limits(P)),
    ?assertEqual(1000, wasm_tools_policy:timeout(P)),
    Opts = wasm_tools_policy:instance_opts(P),
    ?assertEqual(lists:sort([fuel, max_depth, max_memory_pages, max_host_calls,
                             resource_closer]),
                 lists:sort(maps:keys(Opts))),
    %% No network grant means no wasi:sockets at all.
    Imports = wasm_tools_policy:wasi_imports(P),
    ?assertEqual([], [K || {Iface, _} = K <- maps:keys(Imports),
                           binary:match(Iface, <<"wasi:sockets">>) =/= nomatch]),
    ?assertNot(wasm_tools_policy:open_world(P)).

unknown_capability(_) ->
    {error, #{class := invalid, kind := bad_capability, ctx := #{capability := shell}}} =
        wasm_tools_policy:new(#{shell => true}, untrusted),
    {error, #{kind := bad_capability}} = wasm_tools_policy:new([], untrusted).

http_waits_for_erlang_wasm(_) ->
    {error, #{kind := unsupported_capability, ctx := #{capability := http}}} =
        wasm_tools_policy:new(#{http => [<<"api.example.com">>]}, untrusted).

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
    {error, #{kind := bad_limit}} = wasm_tools_policy:new(#{}, lenient).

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
%% its allocator: a trap, until erlang_wasm says the limit came first.
memory_limit_stops_growth(_) ->
    {ok, Small} = wasm_tools_policy:new(#{}, #{max_memory_pages => 64}),
    {error, #{class := trap}} = call(Small, "limits", <<"grow">>, {[u32], u32}, [8]),
    {ok, Big} = wasm_tools_policy:new(#{}, #{max_memory_pages => 1024}),
    {ok, Pages} = call(Big, "limits", <<"grow">>, {[u32], u32}, [8]),
    ?assert(Pages > 128).

network_reaches_only_its_grant(_) ->
    {Port, Server} = http_server(),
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
    Server ! stop.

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
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    filename:join([filename:dirname(Source), "fixtures", "component",
                   Name ++ ".component.wasm"]).

%% A one-response HTTP/1.1 server on a free loopback port.
http_server() ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                 {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> serve(L) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {Port, Pid}.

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
