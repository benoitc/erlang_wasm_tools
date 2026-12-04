-module(wasm_tools_snapshot_SUITE).
-moduledoc """
Components loaded with `snapshot => true`: each call restores an image taken
once the component has started, instead of instantiating it.

A snapshot changes what a call costs, never what it answers: the cases check
that answers, isolation between calls and limits are what they are without
one, and that the image follows the policy through a grant.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([calls_restore_an_image/1, same_answers/1, tinygo_starts_once/1,
         nothing_is_shared_between_calls/1, limits_still_apply/1,
         a_grant_captures_again/1, comes_back_from_the_store/1,
         host_interfaces_are_refused/1]).

all() ->
    [calls_restore_an_image, same_answers, tinygo_starts_once,
     nothing_is_shared_between_calls, limits_still_apply, a_grant_captures_again,
     comes_back_from_the_store, host_interfaces_are_refused].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

%% A component loaded with a snapshot hands its calls an image to restore, and
%% the image is still held once the registry has the component. Fail-first:
%% the option was ignored, and no tool carried an image; then the registry's
%% holder never held the image, which went with the holder of the install, so
%% every call fell back to a fresh instance.
calls_restore_an_image(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, "calculator", #{snapshot => true}),
    {ok, #{image := _, snapshot_key := _} = Tool, Opts} =
        wasm_tools_registry:checkout(Reg, <<"calculator_add">>),
    ok = restores(Tool),
    {ok, 42} = wasm_tools_call:call(Tool, #{<<"a">> => 20, <<"b">> => 22}, Opts),
    {ok, #{snapshot := true}} = wasm_tools:component(Reg, <<"calculator">>),
    stop(Reg).

%% Every export of data_transform, by Rust and by TinyGo, answers the same with
%% a snapshot as without.
same_answers(_) ->
    lists:foreach(
      fun(Fixture) ->
              {ok, Plain} = wasm_tools_test:load(fixture(Fixture)),
              {ok, Snap} = wasm_tools_test:load(fixture(Fixture), #{snapshot => true}),
              lists:foreach(
                fun({F, Args}) ->
                        ?assertEqual({Fixture, F, wasm_tools:call(Plain, F, Args)},
                                     {Fixture, F, wasm_tools:call(Snap, F, Args)})
                end, transform_cases()),
              ok = wasm_tools:unload(Plain),
              ok = wasm_tools:unload(Snap)
      end, ["data_transform", "data_transform_go"]).

%% TinyGo sets up its runtime in `_initialize'. The image is taken after it
%% ran, so a restored call answers without running it again.
tinygo_starts_once(_) ->
    {ok, C} = wasm_tools_test:load(fixture("data_transform_go"), #{snapshot => true}),
    _ = [{ok, 12.0} = wasm_tools:call(C, <<"area">>,
                                      #{<<"s">> => {<<"rect">>, {3.0, 4.0}},
                                        <<"u">> => <<"metric">>})
         || _ <- lists:seq(1, 5)],
    ok = wasm_tools:unload(C).

%% A restored instance writes to its own copy of the image's memory: a global
%% counter is 1 in every call, as it is with a fresh instance.
nothing_is_shared_between_calls(_) ->
    {ok, C} = wasm_tools_test:load(fixture("limits"), #{snapshot => true}),
    ?assertEqual([{ok, 1}, {ok, 1}, {ok, 1}],
                 [wasm_tools:call(C, <<"bump">>, #{}) || _ <- lists:seq(1, 3)]),
    ok = wasm_tools:unload(C).

limits_still_apply(_) ->
    {ok, C} = wasm_tools_test:load(fixture("limits"),
                                   #{snapshot => true,
                                     limits => #{fuel => 100000, max_memory_pages => 64}}),
    {error, #{class := exhaustion, kind := out_of_fuel}} =
        wasm_tools:call(C, <<"spin">>, #{<<"n">> => 100000000}),
    {error, #{class := exhaustion, kind := memory_limit}} =
        wasm_tools:call(C, <<"grow">>, #{<<"mib">> => 8}),
    ok = wasm_tools:unload(C).

%% An image is valid only under the policy it was taken with: a grant takes a
%% new one, which the next call restores.
a_grant_captures_again(_) ->
    {ok, Reg} = wasm_tools:start_link(#{}),
    {ok, _} = install(Reg, "erlang_wasm/wasienv", #{id => <<"env">>, snapshot => true}),
    {ok, #{snapshot_key := Before}, Opts0} = wasm_tools_registry:checkout(Reg, <<"env_env">>),
    {ok, []} = wasm_tools_call:call(element(2, wasm_tools_registry:checkout(Reg, <<"env_env">>)),
                                    #{}, Opts0),
    {ok, _} = wasm_tools:grant(Reg, <<"env">>, {env, <<"A">>, <<"1">>}),
    {ok, #{snapshot_key := After, policy := Policy} = Tool, Opts} =
        wasm_tools_registry:checkout(Reg, <<"env_env">>),
    ?assertNotEqual(Before, After),
    ?assertEqual(wasm_tools_policy:snapshot_key(Policy), After),
    ok = restores(Tool),
    {ok, [{<<"A">>, <<"1">>}]} = wasm_tools_call:call(Tool, #{}, Opts),
    stop(Reg).

%% A registry restoring its store takes the images again.
comes_back_from_the_store(Config) ->
    Store = {wasm_tools_store_dir, #{dir => filename:join(?config(priv_dir, Config), "store")}},
    {ok, Reg} = wasm_tools:start_link(#{store => Store}),
    {ok, _} = install(Reg, "calculator", #{snapshot => true}),
    stop(Reg),
    {ok, Reg2} = wasm_tools:start_link(#{store => Store}),
    {ok, #{image := _} = Tool, _} = wasm_tools_registry:checkout(Reg2, <<"calculator_add">>),
    ok = restores(Tool),
    {ok, 42} = wasm_tools:call(Reg2, <<"calculator_add">>, #{<<"a">> => 20, <<"b">> => 22}),
    stop(Reg2).

%% Host functions are built per call, with its context: a component that
%% imports a host interface is not captured in this release.
host_interfaces_are_refused(_) ->
    Kv = fun(_, _, _) -> undefined end,
    {error, #{class := invalid, kind := not_snapshottable, ctx := #{reason := host_interfaces}}} =
        wasm_tools_test:load(fixture("custom_host"),
                             #{snapshot => true, host => #{<<"example:app/kv">> => Kv}}).

%%% --------------------------------------------------------------- helpers ---

transform_cases() ->
    P = fun(Name, Age, Email, Tags) ->
                #{<<"name">> => Name, <<"age">> => Age, <<"email">> => Email,
                  <<"tags">> => Tags}
        end,
    [{<<"normalize">>, #{<<"p">> => P(<<"  Ada ">>, 36, {some, <<" ADA@Example.org ">>},
                                     [<<" B">>, <<"a">>, <<"b">>])}},
     {<<"normalize">>, #{<<"p">> => P(<<"Old">>, 200, none, [])}},
     {<<"area">>, #{<<"s">> => {<<"circle">>, 2.0}, <<"u">> => <<"imperial">>}},
     {<<"summarize">>, #{<<"values">> => [1.5, -2.0, 3.0]}},
     {<<"checksum">>, #{<<"data">> => <<"hello">>}},
     {<<"grant">>, #{<<"current">> => [<<"read">>], <<"extra">> => [<<"exec">>]}},
     {<<"split">>, #{<<"input">> => <<"a,b,,c">>, <<"sep">> => $,}},
     {<<"reinterpret">>, #{<<"v">> => -1}},
     {<<"swap">>, #{<<"t">> => {7, <<"x">>, true}}}].

fixture(Name) ->
    {file, wasm_tools_test:fixture(Name)}.

%% The tool's image restores as a call restores it. A call that cannot restore
%% falls back to a fresh instance and answers the same, so only this shows that
%% the image is still held.
restores(#{image := Image, snapshot_key := Key, policy := Policy}) ->
    Opts = wasm_tools_policy:instance_opts(Policy),
    {ok, Inst} = wasm_component:restore(
                   Image, wasm_tools_policy:wasi_imports(Policy),
                   Opts#{compatibility_key => Key,
                         host_remake => wasm_tools_policy:host_remake(Policy)}),
    wasm_component:destroy(Inst).

install(Reg, Fixture, Opts) ->
    install(Reg, Fixture, Opts, 20).

install(Reg, Fixture, Opts, Tries) ->
    case wasm_tools:install(Reg, fixture(Fixture), Opts) of
        {error, #{kind := load_rate_exceeded}} when Tries > 1 ->
            timer:sleep(100),
            install(Reg, Fixture, Opts, Tries - 1);
        Result ->
            Result
    end.

stop(Reg) ->
    unlink(Reg),
    wasm_tools:stop(Reg).
