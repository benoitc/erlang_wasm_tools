-module(wasm_tools_host_SUITE).
-moduledoc """
Host interfaces (`wasm_tools_host`): what a component imports from the
application, implemented by a module or a fun, typed by the component.

`custom_host` imports `example:app/kv` (`get: func(key: string) ->
option<string>`, `put: func(key: string, value: string)`) and exports
`run: func(key: string) -> string`, which reads the key, writes `seen` to it
and answers `key=value`.
""".

-behaviour(wasm_tools_host).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([handle/3]).
-export([module_handler/1, fun_handler/1, context_reaches_the_handler/1,
         versioned_names/1, bad_hosts/1, handler_exception_traps/1,
         bad_return_traps/1, only_named_interfaces/1]).

all() ->
    [module_handler, fun_handler, context_reaches_the_handler, versioned_names,
     bad_hosts, handler_exception_traps, bad_return_traps, only_named_interfaces].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    Config.

end_per_suite(_Config) ->
    ok.

%% This suite is a handler too: it answers from the process dictionary of
%% whoever calls it, and reports what it sees to the test process.
handle(<<"get">>, [Key], #{context := #{test := Test}} = Ctx) ->
    Test ! {host_call, get, Key, Ctx},
    {some, <<"from-module">>};
handle(<<"put">>, [Key, Value], #{context := #{test := Test}}) ->
    Test ! {host_call, put, Key, Value},
    undefined.

%%% ---------------------------------------------------------------- cases ---

module_handler(_) ->
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv">> => ?MODULE}),
    {ok, <<"k=from-module">>} = run(Host, #{test => self()}),
    receive {host_call, get, <<"k">>, _} -> ok after 1000 -> ct:fail(no_get) end,
    receive {host_call, put, <<"k">>, <<"seen">>} -> ok after 1000 -> ct:fail(no_put) end.

fun_handler(_) ->
    Store = ets:new(kv, [public]),
    true = ets:insert(Store, {<<"k">>, <<"v">>}),
    Kv = fun(<<"get">>, [K], _Ctx) ->
                 case ets:lookup(Store, K) of
                     [{_, V}] -> {some, V};
                     [] -> none
                 end;
            (<<"put">>, [K, V], _Ctx) ->
                 true = ets:insert(Store, {K, V}),
                 undefined
         end,
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv">> => Kv}),
    {ok, <<"k=v">>} = run(Host, #{}),
    {ok, <<"k=seen">>} = run(Host, #{}),
    ?assertEqual([{<<"k">>, <<"seen">>}], ets:lookup(Store, <<"k">>)).

context_reaches_the_handler(_) ->
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv">> => ?MODULE}),
    {ok, _} = run(Host, #{test => self(), tenant => <<"acme">>}),
    receive
        {host_call, get, _, Ctx} ->
            #{context := #{tenant := <<"acme">>}, interface := <<"example:app/kv">>,
              tool := <<"run">>, deadline := Deadline} = Ctx,
            ?assert(is_integer(Deadline))
    after 1000 ->
        ct:fail(no_get)
    end.

%% An interface can be named with its version, as `inspect/1' shows it.
versioned_names(_) ->
    ?assertEqual(<<"wasi:http/types">>, wasm_tools_host:host_key(<<"wasi:http/types@0.2.12">>)),
    ?assertEqual(<<"wasi:http/types@0.3">>,
                 wasm_tools_host:host_key(<<"wasi:http/types@0.3.0-rc-2025-09-16">>)),
    ?assertEqual(<<"example:app/kv">>, wasm_tools_host:host_key(<<"example:app/kv">>)),
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv@1.0.0">> => ?MODULE}),
    ?assert(maps:is_key(<<"example:app/kv">>, Host)).

bad_hosts(_) ->
    lists:foreach(
      fun(Host) ->
              {error, #{class := invalid, kind := bad_host}} = wasm_tools_host:check(Host)
      end,
      [[], #{"example:app/kv" => ?MODULE}, #{<<>> => ?MODULE},
       #{<<"example:app/kv">> => no_such_module},
       #{<<"example:app/kv">> => fun(_, _) -> ok end},
       #{<<"example:app/kv">> => {?MODULE, handle}}]).

%% The handler raises on purpose.
-dialyzer({nowarn_function, handler_exception_traps/1}).
handler_exception_traps(_) ->
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv">> =>
                                             fun(_, _, _) -> error(broken) end}),
    {error, #{class := trap, kind := host_error}} = run(Host, #{}).

%% erlang_wasm checks what a host function returns, as it checks arguments.
bad_return_traps(_) ->
    {ok, Host} = wasm_tools_host:check(#{<<"example:app/kv">> =>
                                             fun(<<"get">>, _, _) -> {some, 42};
                                                (<<"put">>, _, _) -> undefined
                                             end}),
    {error, #{class := trap}} = run(Host, #{}).

%% Only the interfaces named are given: the rest of the import map is WASI's
%% or nothing.
only_named_interfaces(_) ->
    {ok, Desc} = describe("custom_host"),
    #{imports := Imports} = Desc,
    {ok, Host} = wasm_tools_host:check(#{<<"example:other/thing">> => ?MODULE}),
    ?assertEqual(#{}, wasm_tools_host:imports(Host, Imports, #{})),
    ?assertNot(wasm_tools_host:provides(Host, <<"example:app/kv">>, <<"get">>)).

%%% -------------------------------------------------------------- helpers ---

%% `custom_host`'s `run', with the host's imports wrapped from the component's
%% own import declarations.
run(Host, Context) ->
    {ok, #{imports := Imports}} = describe("custom_host"),
    {ok, Prepared} = wasm_component:prepare(wasm_tools_test:read_fixture("custom_host")),
    {ok, Policy} = wasm_tools_policy:new(#{}, untrusted),
    Tool = #{prepared => Prepared, export => <<"run">>, params => [{<<"key">>, string}],
             result => string, policy => Policy, name => <<"run">>,
             imports => fun(Ctx) -> wasm_tools_host:imports(Host, Imports, Ctx) end},
    wasm_tools_call:call(Tool, #{<<"key">> => <<"k">>}, #{context => Context}).

describe(Name) ->
    wasm_component:describe(wasm_tools_test:read_fixture(Name)).
