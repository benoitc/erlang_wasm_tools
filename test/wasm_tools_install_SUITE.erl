-module(wasm_tools_install_SUITE).
-moduledoc """
Installed components (`wasm_tools:install/3` and what goes with it): ids, a
store that brings them back, grants and revokes while they are loaded, the
ceiling, a fetcher for URLs and OCI references, and provisioning.

The suite is its own fetcher: `fetch/2` answers the calculator's bytes for
any source, and a publisher policy, so the URL and OCI paths run without a
network.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("kernel/include/file.hrl").

-behaviour(wasm_tools_fetch).

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2,
         end_per_testcase/2]).
-export([fetch/2]).
-export([install_and_call/1, ids/1, replace/1, store_brings_them_back/1,
         a_component_that_cannot_come_back/1, grants_apply_to_the_next_call/1,
         a_running_call_keeps_its_policy/1, grants_race_calls/1, http_grant/1,
         ceiling/1, a_revoke_that_breaks_an_import/1, reset/1, uninstall/1,
         fetcher/1, provision/1, provision_waits_for_the_load_rate/1, bad_changes/1]).

all() ->
    [install_and_call, ids, replace, store_brings_them_back,
     a_component_that_cannot_come_back, grants_apply_to_the_next_call,
     a_running_call_keeps_its_policy, grants_race_calls, http_grant, ceiling,
     a_revoke_that_breaks_an_import, reset, uninstall, fetcher, provision,
     provision_waits_for_the_load_rate, bad_changes].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    [{store_dir, Dir} | Config].

end_per_testcase(_Case, _Config) ->
    ok.

%% The suite as a fetcher: the calculator for any URL or reference.
fetch({_Kind, _Ref}, Opts) ->
    {ok, Bin} = file:read_file(wasm_tools_test:fixture("calculator")),
    case Opts of
        #{fail := true} -> {error, #{class => invalid, kind => not_found, msg => <<"no">>,
                                     ctx => #{}}};
        #{} -> {ok, Bin, #{policy => <<"version: \"1.0\"\n">>}}
    end.

%%% ----------------------------------------------------------------- cases ---

install_and_call(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, #{id := <<"calculator">>, tools := Tools}} =
        install(Reg, {file, wasm_tools_test:fixture("calculator")}, #{}),
    ?assertEqual([<<"calculator_add">>, <<"calculator_multiply">>], lists:sort(Tools)),
    {ok, 42} = wasm_tools:call(Reg, <<"calculator_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    {ok, [#{id := <<"calculator">>, tools := Tools, digest := Digest, size := Size,
            capabilities := #{}, limits := untrusted, source := {file, _}}]} =
        wasm_tools:components(Reg),
    ?assertEqual(64, byte_size(Digest)),
    ?assert(Size > 0),
    stop(Reg).

%% Ids are made as Wassette makes them, then kept to `[a-z0-9_-]', 32 at most.
ids(_) ->
    ?assertEqual(<<"fetch_rs">>, wasm_tools_install:id_of({file, "/x/fetch_rs.wasm"})),
    ?assertEqual(<<"calculator">>,
                 wasm_tools_install:id_of({file, "/x/calculator.component.wasm"})),
    ?assertEqual(<<"time">>,
                 wasm_tools_install:id_of({url, <<"https://h/p/time.wasm?v=1#x">>})),
    ?assertEqual(<<"microsoft_time-server-js">>,
                 wasm_tools_install:id_of({oci, <<"oci://ghcr.io/microsoft/time-server-js:latest">>})),
    ?assertEqual(<<"acme_tool">>,
                 wasm_tools_install:id_of({oci, <<"localhost/acme/tool@sha256:abcd">>})),
    ?assertEqual(<<"acme_tool">>, wasm_tools_install:id_of({oci, <<"acme/tool:1">>})),
    ?assertEqual(<<"my_tool_">>, wasm_tools_install:id_of({file, "My Tool!.wasm"})),
    ?assertEqual(32, byte_size(wasm_tools_install:id_of({file, lists:duplicate(40, $a)}))),
    ?assertEqual(undefined, wasm_tools_install:id_of({binary, <<>>})),
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, Bin} = file:read_file(wasm_tools_test:fixture("calculator")),
    {error, #{class := invalid, kind := bad_id}} = install(Reg, {binary, Bin}, #{}),
    {error, #{class := invalid, kind := bad_id}} =
        install(Reg, {binary, Bin}, #{id => <<"Not Valid">>}),
    {ok, #{id := <<"calc">>}} = install(Reg, {binary, Bin}, #{id => <<"calc">>}),
    stop(Reg).

%% An id already installed is refused, unless it is replaced; a replacement
%% keeps the tool names and swaps what is behind them.
replace(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    Env = {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
    {ok, #{tools := Tools}} = install(Reg, Env, #{id => <<"env">>}),
    {error, #{class := invalid, kind := name_conflict, ctx := #{id := <<"env">>}}} =
        install(Reg, Env, #{id => <<"env">>}),
    {ok, #{tools := Tools}} =
        install(Reg, Env, #{id => <<"env">>, replace => true,
                            capabilities => #{env => #{<<"A">> => <<"1">>}}}),
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    stop(Reg).

%% A registry with a store gets its components back when it starts again,
%% with what they were granted; the files are readable by the node's user only.
store_brings_them_back(Config) ->
    Dir = ?config(store_dir, Config),
    Opts = #{store => {wasm_tools_store_dir, #{dir => Dir}}},
    {ok, Reg} = wasm_tools:start_link(Opts),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("calculator")}, #{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>, limits => #{timeout => 2000}}),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {env, <<"MODE">>, <<"test">>}),
    stop(Reg),
    ?assertEqual(8#700, mode(Dir)),
    ?assertEqual(8#600, mode(filename:join(Dir, "env.term"))),
    ?assertEqual(8#600, mode(filename:join(Dir, "env.wasm"))),
    {ok, Reg2} = wasm_tools:start_link(Opts),
    {ok, Comps} = wasm_tools:components(Reg2),
    ?assertEqual([<<"calculator">>, <<"env">>], [Id || #{id := Id} <- Comps]),
    {ok, 42} = wasm_tools:call(Reg2, <<"calculator_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    {ok, [{<<"MODE">>, <<"test">>}]} = wasm_tools:call(Reg2, <<"env_env">>, #{}),
    {ok, #{limits := #{timeout := 2000}}} = wasm_tools:policy(Reg2, <<"env">>),
    stop(Reg2).

%% A stored component that no longer loads is left out and reported; with
%% `strict', the registry does not start.
a_component_that_cannot_come_back(Config) ->
    Dir = ?config(store_dir, Config),
    Store = {wasm_tools_store_dir, #{dir => Dir}},
    {ok, Reg} = wasm_tools:start_link(#{store => Store}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("calculator")}, #{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>}),
    stop(Reg),
    ok = file:write_file(filename:join(Dir, "env.wasm"), <<"not a component">>),
    Self = self(),
    Observer = fun(Event, _, Meta) -> Self ! {event, Event, Meta} end,
    {ok, Reg2} = wasm_tools:start_link(#{store => Store, observer => Observer}),
    receive {event, [wasm_tools, component, restore], #{id := <<"env">>, class := Class}} ->
            ?assertNotEqual(ok, Class)
    after 1000 -> ct:fail(no_restore_event)
    end,
    {ok, [#{id := <<"calculator">>}]} = wasm_tools:components(Reg2),
    stop(Reg2),
    process_flag(trap_exit, true),
    {error, {restore_failed, <<"env">>, _}} =
        wasm_tools:start_link(#{store => Store, strict => true}),
    process_flag(trap_exit, false).

%% A grant is seen by the next call; a revoke takes it back.
grants_apply_to_the_next_call(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>}),
    {ok, []} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    {ok, #{capabilities := #{env := #{<<"A">> := <<"1">>}}}} =
        wasm_tools:grant(Reg, <<"env">>, {env, <<"A">>, <<"1">>}),
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    {ok, #{capabilities := Caps}} = wasm_tools:revoke(Reg, <<"env">>, {env, <<"A">>}),
    ?assertEqual(#{}, Caps),
    {ok, []} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    stop(Reg).

%% What a call checked out before a grant is the component as it was: the
%% grant swaps what the next checkout gets, not what a running call holds.
a_running_call_keeps_its_policy(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>}),
    {ok, Before, BeforeOpts} = wasm_tools_registry:checkout(Reg, <<"env_env">>),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {env, <<"A">>, <<"1">>}),
    {ok, After, AfterOpts} = wasm_tools_registry:checkout(Reg, <<"env_env">>),
    %% The tool checked out before the grant runs, after it, under the policy
    %% it came with.
    {ok, []} = wasm_tools_call:call(Before, #{}, BeforeOpts),
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools_call:call(After, #{}, AfterOpts),
    stop(Reg).

%% Calls go on while grants and revokes come and go: every call answers, with
%% the variable or without it, never an error.
grants_race_calls(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>}),
    Self = self(),
    Callers = [spawn_link(fun() ->
                                  Rs = [wasm_tools:call(Reg, <<"env_env">>, #{})
                                        || _ <- lists:seq(1, 40)],
                                  Self ! {done, self(), Rs}
                          end) || _ <- lists:seq(1, 4)],
    _ = [begin
             {ok, _} = wasm_tools:grant(Reg, <<"env">>, {env, <<"A">>, <<"1">>}),
             {ok, _} = wasm_tools:revoke(Reg, <<"env">>, {env, <<"A">>})
         end || _ <- lists:seq(1, 20)],
    Results = lists:append([receive {done, P, Rs} -> Rs end || P <- Callers]),
    ?assertEqual([], [R || R <- Results, R =/= {ok, []}, R =/= {ok, [{<<"A">>, <<"1">>}]}]),
    stop(Reg).

%% A host granted while the component is loaded is reachable from the next
%% call; before it, the component's request is refused.
http_grant(_) ->
    {Port, Server} = wasm_tools_test:http_server(),
    Url = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary, "/">>,
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("http_client")},
                      #{id => <<"http">>, limits => #{timeout => 5000}}),
    {ok, {error, Denied}} = wasm_tools:call(Reg, <<"http_fetch">>, #{<<"url">> => Url}),
    ?assertMatch({_, _}, binary:match(Denied, <<"HttpRequestDenied">>)),
    {ok, _} = wasm_tools:grant(Reg, <<"http">>, {http, {<<"127.0.0.1">>, Port}}),
    {ok, {ok, #{<<"status">> := 200}}} =
        wasm_tools:call(Reg, <<"http_fetch">>, #{<<"url">> => Url}),
    stop(Reg),
    wasm_tools_test:stop_http_server(Server).

%% With a ceiling, a grant or an install beyond it is refused, and what was
%% there stays.
ceiling(Config) ->
    Dir = ?config(store_dir, Config),
    ok = filelib:ensure_path(filename:join(Dir, "data")),
    Ceiling = #{env => [<<"A">>], http => [<<"*.example.org">>],
                filesystem => [{Dir, read_only}], limits => #{timeout => 2000}},
    {ok, Reg} = wasm_tools:start_link(#{ceiling => Ceiling}),
    Env = {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
    {ok, _} = install(Reg, Env, #{id => <<"env">>, limits => #{timeout => 1000}}),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {env, <<"A">>, <<"1">>}),
    Beyond = [{env, <<"B">>, <<"2">>},
              {http, <<"api.other.com">>},
              {http, <<"example.org">>},
              {http, <<"*.org">>},
              {filesystem, <<"/d">>, filename:join(Dir, "data"), read_write},
              {filesystem, <<"/d">>, "/tmp", read_only},
              {network, #{connect => []}},
              {limits, #{timeout => 5000}},
              {limits, trusted}],
    _ = [{error, #{class := invalid, kind := beyond_ceiling}} =
             wasm_tools:grant(Reg, <<"env">>, G) || G <- Beyond],
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {http, <<"api.example.org">>}),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {http, <<"*.eu.example.org">>}),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>,
                               {filesystem, <<"/d">>, filename:join(Dir, "data"), read_only}),
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    {error, #{class := invalid, kind := beyond_ceiling}} =
        install(Reg, Env, #{id => <<"env2">>, capabilities => #{env => #{<<"B">> => <<"2">>}}}),
    {error, #{class := invalid, kind := beyond_ceiling, ctx := #{limit := timeout}}} =
        install(Reg, Env, #{id => <<"env3">>, limits => trusted}),
    {ok, _} = install(Reg, Env, #{id => <<"env3">>, limits => untrusted}),
    stop(Reg),
    %% Limits left out of a map count at their untrusted value: 10,000,000
    %% fuel here, past a ceiling of 1000.
    {ok, Low} = wasm_tools:start_link(#{ceiling => #{limits => #{fuel => 1000}}}),
    {error, #{class := invalid, kind := beyond_ceiling, ctx := #{limit := fuel}}} =
        install(Low, Env, #{id => <<"env">>, limits => #{timeout => 500}}),
    {ok, _} = install(Low, Env, #{id => <<"env">>, limits => #{fuel => 1000}}),
    stop(Low).

%% A revoke that takes away what the component imports is refused, and the
%% component keeps working as it was.
a_revoke_that_breaks_an_import(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/configget")},
                      #{id => <<"cfg">>,
                        capabilities => #{config => #{<<"hello">> => <<"world">>}}}),
    {ok, 1} = wasm_tools:call(Reg, <<"cfg_present">>, #{}),
    {error, #{class := link, kind := missing_import}} =
        wasm_tools:revoke(Reg, <<"cfg">>, {config, <<"hello">>}),
    {ok, 1} = wasm_tools:call(Reg, <<"cfg_present">>, #{}),
    %% Another key keeps the import, so the revoke goes through.
    {ok, _} = wasm_tools:grant(Reg, <<"cfg">>, {config, <<"other">>, <<"x">>}),
    {ok, _} = wasm_tools:revoke(Reg, <<"cfg">>, {config, <<"hello">>}),
    {ok, 0} = wasm_tools:call(Reg, <<"cfg_present">>, #{}),
    stop(Reg).

reset(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>, capabilities => #{env => #{<<"A">> => <<"1">>}},
                        limits => #{timeout => 2000}}),
    {ok, #{capabilities := #{}, limits := untrusted}} = wasm_tools:reset(Reg, <<"env">>),
    {ok, []} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    stop(Reg).

uninstall(Config) ->
    Dir = ?config(store_dir, Config),
    {ok, Reg} = wasm_tools:start_link(#{store => {wasm_tools_store_dir, #{dir => Dir}}}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("calculator")}, #{}),
    ok = wasm_tools:uninstall(Reg, <<"calculator">>),
    {error, #{class := link, kind := unknown_tool}} =
        wasm_tools:call(Reg, <<"calculator_add">>, #{<<"a">> => 1, <<"b">> => 2}),
    {ok, []} = wasm_tools:components(Reg),
    ?assertEqual([], filelib:wildcard("*", Dir)),
    {error, #{class := link, kind := unknown_component}} =
        wasm_tools:uninstall(Reg, <<"calculator">>),
    {error, #{class := link, kind := unknown_component}} =
        wasm_tools:grant(Reg, <<"calculator">>, {env, <<"A">>, <<"1">>}),
    stop(Reg).

%% URLs and OCI references go to the registry's fetcher; a publisher's
%% policy is recorded, never applied, and the digest is checked as for a file.
fetcher(_) ->
    {ok, NoFetch} = wasm_tools:start_link(#{}),
    {error, #{class := invalid, kind := no_fetcher}} =
        install(NoFetch, {url, <<"https://h/calc.wasm">>}, #{}),
    stop(NoFetch),
    {ok, Reg} = wasm_tools:start_link(#{fetch => ?MODULE}),
    {ok, #{id := <<"calc">>}} = install(Reg, {url, <<"https://h/x/calc.wasm?y">>}, #{}),
    {ok, #{source := {url, _}, publisher_policy := <<"version: \"1.0\"\n">>,
           capabilities := #{}}} = wasm_tools:component(Reg, <<"calc">>),
    {ok, #{id := <<"acme_calc">>}} = install(Reg, {oci, <<"ghcr.io/acme/calc:1">>}, #{}),
    {ok, 6} = wasm_tools:call(Reg, <<"acme_calc_multiply">>, #{<<"a">> => 2, <<"b">> => 3}),
    {error, #{kind := not_found}} =
        install(Reg, {oci, <<"acme/gone">>}, #{fetch_opts => #{fail => true}}),
    {error, #{class := invalid}} =
        install(Reg, {oci, <<"acme/other">>}, #{sha256 => binary:copy(<<"0">>, 64)}),
    stop(Reg).

%% Provisioning installs a list; `stop' ends at the first failure, `continue'
%% tries them all; both say what was installed and what failed.
provision(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    Good = #{source => {file, wasm_tools_test:fixture("calculator")}},
    Bad = #{source => {file, "/nonexistent/x.wasm"}},
    Env = #{source => {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
            id => <<"env">>},
    {error, #{kind := provisioning_failed,
              ctx := #{installed := [<<"calculator">>], failed := [#{error := _}]}}} =
        provision(Reg, [Good, Bad, Env], #{}),
    {ok, #{installed := [<<"calculator">>, <<"env">>], failed := [_]}} =
        provision(Reg, [Good, Bad, Env], #{on_error => continue}),
    {ok, 3} = wasm_tools:call(Reg, <<"calculator_add">>, #{<<"a">> => 1, <<"b">> => 2}),
    stop(Reg).

%% With the node's load window used up, a provisioned entry waits for the
%% next second instead of failing. Fail-first: both entries failed with
%% `load_rate_exceeded'.
provision_waits_for_the_load_rate(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    ok = exhaust_load_rate(80),
    {ok, #{installed := [<<"calculator">>, <<"env">>], failed := []}} =
        provision(Reg, [#{source => {file, wasm_tools_test:fixture("calculator")}},
                        #{source => {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                          id => <<"env">>}], #{}),
    stop(Reg).

bad_changes(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, {file, wasm_tools_test:fixture("erlang_wasm/wasienv")},
                      #{id => <<"env">>}),
    {error, #{class := invalid, kind := bad_grant}} =
        wasm_tools:grant(Reg, <<"env">>, {nonsense, 1}),
    {error, #{class := invalid, kind := bad_grant}} =
        wasm_tools:revoke(Reg, <<"env">>, nonsense),
    {error, #{class := invalid, kind := bad_capability}} =
        wasm_tools:grant(Reg, <<"env">>, {env, <<"A=B">>, <<"1">>}),
    {ok, []} = wasm_tools:call(Reg, <<"env_env">>, #{}),
    stop(Reg).

%%% --------------------------------------------------------------- helpers ---

%% erlang_wasm loads at most so many modules a second on a node; the suite
%% installs many, so an install waits for the window as `wasm_tools_test:load'.
install(Reg, Source, Opts) ->
    install(Reg, Source, Opts, 20).

install(Reg, Source, Opts, Tries) ->
    case wasm_tools:install(Reg, Source, Opts) of
        {error, #{kind := load_rate_exceeded}} when Tries > 1 ->
            timer:sleep(100),
            install(Reg, Source, Opts, Tries - 1);
        Result ->
            Result
    end.

%% No pause before it: provisioning waits out the node's load rate itself,
%% which the installs before it in this suite use up.
provision(Reg, Entries, Opts) ->
    wasm_tools:provision(Reg, Entries, Opts).


%% Load until the node refuses for its load rate, as wasm_tools_SUITE's
%% `load_rate_is_overloaded' does.
exhaust_load_rate(0) ->
    ct:fail(load_rate_never_reached);
exhaust_load_rate(N) ->
    case wasm_tools:load({file, wasm_tools_test:fixture("calculator")}) of
        {ok, C} -> ok = wasm_tools:unload(C), exhaust_load_rate(N - 1);
        {error, #{kind := load_rate_exceeded}} -> ok
    end.

mode(Path) ->
    {ok, #file_info{mode = Mode}} = file:read_file_info(Path),
    Mode band 8#777.

stop(Reg) ->
    unlink(Reg),
    wasm_tools:stop(Reg).
