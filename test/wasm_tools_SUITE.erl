-module(wasm_tools_SUITE).
-moduledoc """
The public API on one component at a time: inspect, load, call, unload.

These are the calls a developer makes first: no registry, no MCP, nothing
started but the `wasm_tools` application.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([inspect_without_running/1, inspect_names/1, inspect_imports/1,
         inspect_refuses_what_is_not_a_component/1, load_and_call/1,
         complex_types/1, go_matches_rust/1, interface_exports/1, name_conflict/1,
         not_callable/1, unknown_tool/1, unload/1, owner_exit_unloads/1,
         owner_option/1, value_moves_between_processes/1, digest/1,
         too_large/1, bad_sources/1, missing_import/1, config_capability/1,
         host_interface/1,
         wasi_imports_link/1, describe_and_list/1, schemas/1, check/1,
         capabilities_and_limits/1, start_await_cancel/1, observers/1,
         observer_failure_is_logged_once/1, isolation/1, load_rate_is_overloaded/1,
         authorize/1]).
-export([log/2]).

all() ->
    [{group, inspect}, {group, load}, {group, call}].

groups() ->
    [{inspect, [parallel],
      [inspect_without_running, inspect_names, inspect_imports,
       inspect_refuses_what_is_not_a_component]},
     {load, [],
      [load_and_call, unload, owner_exit_unloads, owner_option,
       value_moves_between_processes, digest, too_large, bad_sources,
       missing_import, config_capability, host_interface, wasi_imports_link,
       load_rate_is_overloaded]},
     {call, [],
      [complex_types, go_matches_rust, interface_exports, name_conflict, not_callable,
       unknown_tool,
       describe_and_list, schemas, check, capabilities_and_limits, authorize,
       start_await_cancel, observers, observer_failure_is_logged_once, isolation]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

%%% -------------------------------------------------------------- inspect ---

inspect_without_running(_) ->
    {ok, #{digest := Digest, size := Size, exports := Exports, imports := []}} =
        wasm_tools:inspect(fixture("calculator")),
    ?assertEqual(64, byte_size(Digest)),
    ?assert(Size > 0),
    ?assertEqual([<<"add">>, <<"multiply">>], [N || #{name := N} <- Exports]),
    [#{params := [{<<"a">>, s32}, {<<"b">>, s32}], result := s32, callable := true} | _] =
        Exports.

inspect_names(_) ->
    {ok, #{exports := Multi}} = wasm_tools:inspect(fixture("multi_iface")),
    ?assertEqual([<<"version">>, <<"math_add">>, <<"math_negate">>, <<"text_upper">>,
                  <<"text_length">>], [N || #{name := N} <- Multi]),
    %% Two interfaces both named `ops': neither gets a name of its own.
    {ok, #{exports := Conflict}} = wasm_tools:inspect(fixture("iface_conflict")),
    ?assertEqual([undefined, undefined], [N || #{name := N} <- Conflict]),
    ?assertEqual([<<"example:alpha/ops@1.0.0#run">>, <<"example:beta/ops@1.0.0#run">>],
                 [E || #{export := E} <- Conflict]),
    {ok, #{exports := Counter}} = wasm_tools:inspect(fixture("erlang_wasm/counter")),
    ?assertEqual([{false, resource}, {false, resource}, {false, resource},
                  {false, handle}], [C || #{callable := C} <- Counter]),
    {ok, #{exports := Async}} = wasm_tools:inspect(fixture("erlang_wasm/asyncval")),
    ?assert(lists:all(fun(#{callable := C}) -> C =:= {false, async} end, Async)).

inspect_imports(_) ->
    {ok, #{imports := Http}} = wasm_tools:inspect(fixture("http_client")),
    ?assertEqual([wasi], lists:usort([P || #{provider := P} <- Http])),
    {ok, #{imports := [Kv]}} = wasm_tools:inspect(fixture("custom_host")),
    #{interface := <<"example:app/kv">>, funcs := [<<"get">>, <<"put">>],
      provider := application} = Kv,
    {ok, #{imports := [Cfg]}} = wasm_tools:inspect(fixture("erlang_wasm/configget")),
    #{interface := <<"wasi:config/store@0.2.0-rc.1">>, funcs := [<<"get">>],
      provider := config} = Cfg.

inspect_refuses_what_is_not_a_component(_) ->
    {error, #{class := invalid, kind := not_a_component}} =
        wasm_tools:inspect({binary, <<0, 97, 115, 109, 1, 0, 0, 0>>}),
    {error, #{class := invalid, kind := not_wasm}} =
        wasm_tools:inspect({binary, <<"hello">>}).

%%% ----------------------------------------------------------------- load ---

load_and_call(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    {ok, 42} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 20, <<"b">> => 22}),
    {ok, 42} = wasm_tools:call(Calc, <<"multiply">>, #{<<"a">> => 6, <<"b">> => 7}),
    {error, #{class := argument, ctx := #{path := [<<"a">>]}}} =
        wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1 bsl 40, <<"b">> => 1}),
    ok = wasm_tools:unload(Calc).

unload(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    Holder = wasm_tools_component:holder(Calc),
    ok = wasm_tools:unload(Calc),
    ?assertNot(is_process_alive(Holder)),
    {error, #{class := link, kind := unloaded}} =
        wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    %% Unloading twice is fine.
    ok = wasm_tools:unload(Calc).

owner_exit_unloads(_) ->
    Self = self(),
    Owner = spawn(fun() ->
                          {ok, C} = wasm_tools_test:load(fixture("calculator")),
                          Self ! {loaded, C},
                          receive stop -> ok end
                  end),
    Calc = receive {loaded, C} -> C after 5000 -> ct:fail(no_load) end,
    {ok, 3} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    Holder = wasm_tools_component:holder(Calc),
    Ref = monitor(process, Holder),
    Owner ! stop,
    receive {'DOWN', Ref, process, Holder, _} -> ok after 2000 -> ct:fail(holder_alive) end,
    {error, #{kind := unloaded}} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}).

owner_option(_) ->
    Keeper = spawn(fun() -> receive stop -> ok end end),
    Self = self(),
    Loader = spawn(fun() ->
                           Self ! {loaded, wasm_tools_test:load(fixture("calculator"),
                                                           #{owner => Keeper})}
                   end),
    {ok, Calc} = receive {loaded, R} -> R after 5000 -> ct:fail(no_load) end,
    false = is_process_alive(Loader),
    %% The loader is gone; the owner it named keeps the component.
    {ok, 3} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    Keeper ! stop,
    wait_dead(wasm_tools_component:holder(Calc)).

value_moves_between_processes(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    Self = self(),
    _ = spawn(fun() -> Self ! {r, wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 2,
                                                                     <<"b">> => 3})}
              end),
    {ok, 5} = receive {r, R} -> R after 5000 -> ct:fail(no_answer) end,
    ok = wasm_tools:unload(Calc).

digest(_) ->
    {ok, #{digest := Digest}} = wasm_tools:inspect(fixture("calculator")),
    {ok, C} = wasm_tools_test:load(fixture("calculator"), #{sha256 => string:uppercase(Digest)}),
    ok = wasm_tools:unload(C),
    {error, #{class := invalid, kind := digest_mismatch}} =
        wasm_tools_test:load(fixture("calculator"), #{sha256 => binary:copy(<<"0">>, 64)}).

too_large(_) ->
    {error, #{class := invalid, kind := too_large}} =
        wasm_tools_test:load(fixture("calculator"), #{max_bytes => 100}),
    {error, #{class := invalid, kind := too_large}} =
        wasm_tools:inspect({binary, binary:copy(<<0>>, 65 * 1024 * 1024)}).

%% Wrong shapes on purpose: they come back as errors, not crashes.
-dialyzer({nowarn_function, [bad_sources/1, unknown_tool/1]}).
bad_sources(_) ->
    {error, #{class := invalid, kind := unreadable}} =
        wasm_tools_test:load({file, "/nonexistent/x.wasm"}),
    {error, #{class := invalid, kind := bad_source}} = wasm_tools_test:load("calculator.wasm"),
    {error, #{class := invalid, kind := bad_option}} =
        wasm_tools_test:load(fixture("calculator"), [{sha256, <<"x">>}]).

missing_import(_) ->
    {error, #{class := link, kind := missing_import,
              ctx := #{missing := [{<<"example:app/kv">>, <<"get">>},
                                   {<<"example:app/kv">>, <<"put">>}]}}} =
        wasm_tools_test:load(fixture("custom_host")).

%% `configget' reads two keys from wasi:config/store, and answers 1 for a value,
%% 0 for none. Without the capability there is no such import to link to; with
%% it, a key left out reads as absent.
config_capability(_) ->
    {error, #{class := link, kind := missing_import, ctx := #{missing := Missing}}} =
        wasm_tools_test:load(fixture("erlang_wasm/configget")),
    ?assertEqual([<<"get">>], [F || {<<"wasi:config/store", _/binary>>, F} <- Missing]),
    {ok, Cfg} = wasm_tools_test:load(fixture("erlang_wasm/configget"),
                                     #{capabilities => #{config => #{<<"hello">> => <<"world">>}}}),
    {ok, 1} = wasm_tools:call(Cfg, <<"present">>, #{}),
    {ok, 0} = wasm_tools:call(Cfg, <<"missing">>, #{}),
    ok = wasm_tools:unload(Cfg).

host_interface(_) ->
    Kv = fun(<<"get">>, [K], #{context := #{tenant := T}}) -> {some, <<T/binary, ":", K/binary>>};
            (<<"put">>, [_, _], _) -> undefined
         end,
    {ok, App} = wasm_tools_test:load(fixture("custom_host"), #{host => #{<<"example:app/kv">> => Kv}}),
    {ok, <<"k=acme:k">>} = wasm_tools:call(App, <<"run">>, #{<<"key">> => <<"k">>},
                                           #{context => #{tenant => <<"acme">>}}),
    ok = wasm_tools:unload(App).

wasi_imports_link(_) ->
    {ok, Http} = wasm_tools_test:load(fixture("http_client")),
    {ok, {error, Denied}} = wasm_tools:call(Http, <<"fetch">>,
                                            #{<<"url">> => <<"http://127.0.0.1:9/">>}),
    ?assertMatch({_, _}, binary:match(Denied, <<"HttpRequestDenied">>)),
    ok = wasm_tools:unload(Http).

%% erlang_wasm loads at most 50 modules a second on a node. Past that a load
%% is refused for a moment: overloaded, not a broken component.
load_rate_is_overloaded(_) ->
    Results = [case wasm_tools:load(fixture("calculator")) of
                   {ok, C} -> ok = wasm_tools:unload(C), ok;
                   {error, E} -> E
               end || _ <- lists:seq(1, 80)],
    [#{class := overloaded, kind := load_rate_exceeded} | _] =
        [E || #{} = E <- Results],
    %% Let the window pass for the cases that follow.
    timer:sleep(1100),
    {ok, C} = wasm_tools_test:load(fixture("calculator")),
    ok = wasm_tools:unload(C).

%%% ----------------------------------------------------------------- call ---

complex_types(_) ->
    {ok, Data} = wasm_tools_test:load(fixture("data_transform")),
    {ok, {ok, #{<<"name">> := <<"Ada">>}}} =
        wasm_tools:call(Data, <<"normalize">>,
                        #{<<"p">> => #{<<"name">> => <<" Ada ">>, <<"age">> => 36,
                                       <<"email">> => none, <<"tags">> => []}}),
    {ok, 12.0} = wasm_tools:call(Data, <<"area">>, #{<<"s">> => {<<"rect">>, {3.0, 4.0}},
                                                     <<"u">> => <<"metric">>}),
    {ok, [<<"read">>, <<"exec">>]} =
        wasm_tools:call(Data, <<"grant">>, #{<<"current">> => [<<"exec">>],
                                             <<"extra">> => [<<"read">>]}),
    {ok, 18446744073709551615} = wasm_tools:call(Data, <<"reinterpret">>, #{<<"v">> => -1}),
    ok = wasm_tools:unload(Data).

%% The same world built by TinyGo, with bindings from wit-bindgen-go, answers
%% every export as the Rust build does: strings, records, variants, enums,
%% flags, options, results, lists, tuples, chars and 64-bit integers cross the
%% boundary the same way whichever toolchain laid them out. The one value that
%% differs is the languages': Go's empty sum is 0.0, Rust's -0.0.
go_matches_rust(_) ->
    {ok, Go} = wasm_tools_test:load(fixture("data_transform_go")),
    {ok, Rust} = wasm_tools_test:load(fixture("data_transform")),
    P = fun(Name, Age, Email, Tags) ->
                #{<<"name">> => Name, <<"age">> => Age, <<"email">> => Email,
                  <<"tags">> => Tags}
        end,
    Cases =
        [{<<"normalize">>, #{<<"p">> => P(<<"  Ada ">>, 36, {some, <<" ADA@Example.org ">>},
                                         [<<" B">>, <<"a">>, <<"b">>, <<>>])}},
         {<<"normalize">>, #{<<"p">> => P(<<"   ">>, 1, none, [])}},
         {<<"normalize">>, #{<<"p">> => P(<<"Old">>, 200, none, [])}},
         {<<"normalize">>, #{<<"p">> => P(<<"Bob">>, 3, {some, <<"NoAt">>}, [])}},
         {<<"area">>, #{<<"s">> => {<<"circle">>, 2.0}, <<"u">> => <<"metric">>}},
         {<<"area">>, #{<<"s">> => {<<"rect">>, {3.0, 4.0}}, <<"u">> => <<"imperial">>}},
         {<<"area">>, #{<<"s">> => {<<"point">>, undefined}, <<"u">> => <<"metric">>}},
         {<<"summarize">>, #{<<"values">> => [1.5, -2.0, 3.0]}},
         {<<"checksum">>, #{<<"data">> => <<"hello">>}},
         {<<"grant">>, #{<<"current">> => [<<"read">>],
                         <<"extra">> => [<<"write">>, <<"exec">>]}},
         {<<"split">>, #{<<"input">> => <<"a,b,,c">>, <<"sep">> => $,}},
         {<<"split">>, #{<<"input">> => <<"h", 16#C3, 16#A9, "llo w", 16#C3, 16#B6, "rld">>,
                         <<"sep">> => $\s}},
         {<<"reinterpret">>, #{<<"v">> => -1}},
         {<<"swap">>, #{<<"t">> => {7, <<"x">>, true}}}],
    lists:foreach(
      fun({F, Args}) ->
              {ok, _} = Answer = wasm_tools:call(Rust, F, Args),
              ?assertEqual({F, Answer}, {F, wasm_tools:call(Go, F, Args)})
      end, Cases),
    Empty = #{<<"count">> => 0, <<"min">> => none, <<"max">> => none},
    {ok, #{<<"sum">> := -0.0} = R} =
        wasm_tools:call(Rust, <<"summarize">>, #{<<"values">> => []}),
    {ok, #{<<"sum">> := +0.0} = G} =
        wasm_tools:call(Go, <<"summarize">>, #{<<"values">> => []}),
    ?assertEqual(Empty, maps:remove(<<"sum">>, R)),
    ?assertEqual(Empty, maps:remove(<<"sum">>, G)),
    ok = wasm_tools:unload(Go),
    ok = wasm_tools:unload(Rust).

interface_exports(_) ->
    {ok, Multi} = wasm_tools_test:load(fixture("multi_iface")),
    {ok, 3} = wasm_tools:call(Multi, <<"math_add">>, #{<<"a">> => 1, <<"b">> => 2}),
    {ok, <<"HI">>} = wasm_tools:call(Multi, <<"text_upper">>, #{<<"s">> => <<"hi">>}),
    {ok, <<"1.0.0">>} = wasm_tools:call(Multi, <<"version">>, #{}),
    %% The export's full name reaches it too.
    {ok, -5} = wasm_tools:call(Multi, <<"example:multi/math@1.0.0#negate">>,
                               #{<<"a">> => 5}),
    ok = wasm_tools:unload(Multi).

name_conflict(_) ->
    {ok, C} = wasm_tools_test:load(fixture("iface_conflict")),
    {error, #{class := link, kind := unknown_tool}} =
        wasm_tools:call(C, <<"ops_run">>, #{<<"x">> => 1}),
    {ok, 2} = wasm_tools:call(C, <<"example:alpha/ops@1.0.0#run">>, #{<<"x">> => 1}),
    {ok, 2} = wasm_tools:call(C, <<"example:beta/ops@1.0.0#run">>, #{<<"x">> => 1}),
    {ok, 42} = wasm_tools:call(C, <<"example:beta/ops@1.0.0#run">>, #{<<"x">> => 21}),
    ok = wasm_tools:unload(C).

not_callable(_) ->
    {ok, C} = wasm_tools_test:load(fixture("erlang_wasm/counter")),
    {error, #{class := invalid, kind := not_callable, ctx := #{reason := resource}}} =
        wasm_tools:call(C, <<"example:counter/counters#[constructor]counter">>,
                        #{<<"init">> => 1}),
    {error, #{kind := not_callable, ctx := #{reason := handle}}} =
        wasm_tools:call(C, <<"example:counter/counters#make-counter">>, #{<<"init">> => 1}),
    ok = wasm_tools:unload(C).

unknown_tool(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    {error, #{class := link, kind := unknown_tool}} = wasm_tools:call(Calc, <<"sub">>, #{}),
    {error, #{class := link, kind := unknown_tool}} = wasm_tools:call(Calc, add, #{}),
    ok = wasm_tools:unload(Calc).

describe_and_list(_) ->
    Meta = #{<<"add">> => #{title => <<"Add">>, description => <<"Add two integers">>}},
    {ok, Calc} = wasm_tools_test:load(fixture("calculator"), #{meta => Meta}),
    {ok, #{name := <<"add">>, export := <<"add">>, interface := none,
           params := [{<<"a">>, s32}, {<<"b">>, s32}], result := s32, callable := true,
           meta := #{title := <<"Add">>}}} = wasm_tools:describe(Calc, <<"add">>),
    {ok, #{meta := #{}}} = wasm_tools:describe(Calc, <<"multiply">>),
    {ok, Defs} = wasm_tools:list(Calc),
    ?assertEqual([<<"add">>, <<"multiply">>], [N || #{name := N} <- Defs]),
    ok = wasm_tools:unload(Calc).

schemas(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    {ok, #{input := #{<<"required">> := [<<"a">>, <<"b">>]},
           output := #{<<"properties">> := #{<<"result">> := _}}}} =
        wasm_tools:schema(Calc, <<"add">>),
    ok = wasm_tools:unload(Calc),
    {ok, Counter} = wasm_tools_test:load(fixture("erlang_wasm/counter")),
    {error, #{kind := not_callable}} =
        wasm_tools:schema(Counter, <<"example:counter/counters#make-counter">>),
    ok = wasm_tools:unload(Counter).

check(_) ->
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    ok = wasm_tools:check(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    {error, #{class := argument, ctx := #{path := [<<"b">>]}}} =
        wasm_tools:check(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => <<"2">>}),
    ok = wasm_tools:unload(Calc).

capabilities_and_limits(_) ->
    {ok, L} = wasm_tools_test:load(fixture("limits"), #{limits => #{fuel => 100000}}),
    {error, #{class := exhaustion, kind := out_of_fuel}} =
        wasm_tools:call(L, <<"spin">>, #{<<"n">> => 100000000}),
    {error, #{class := exhaustion, kind := memory_limit}} =
        wasm_tools:call(L, <<"grow">>, #{<<"mib">> => 32}),
    ok = wasm_tools:unload(L),
    {error, #{class := invalid, kind := bad_capability}} =
        wasm_tools_test:load(fixture("limits"), #{capabilities => #{shell => true}}),
    {error, #{class := invalid, kind := bad_limit}} =
        wasm_tools_test:load(fixture("limits"), #{limits => #{timeout => infinity}}).

start_await_cancel(_) ->
    {ok, L} = wasm_tools_test:load(fixture("limits"), #{limits => #{fuel => infinity,
                                                               timeout => 10000}}),
    {ok, Fast} = wasm_tools:start_call(L, <<"spin">>, #{<<"n">> => 10}, #{}),
    {ok, _} = wasm_tools:await(Fast, 5000),
    {ok, Slow} = wasm_tools:start_call(L, <<"forever">>, #{}, #{}),
    {error, #{class := timeout, kind := await}} = wasm_tools:await(Slow, 50),
    ok = wasm_tools:cancel(Slow),
    {error, #{class := timeout, kind := deadline}} =
        wasm_tools:call(L, <<"forever">>, #{}, #{timeout => 50}),
    ok = wasm_tools:unload(L).

observers(_) ->
    Test = self(),
    Obs = fun(Event, M, Meta) -> Test ! {event, Event, M, Meta} end,
    {ok, Calc} = wasm_tools_test:load(fixture("calculator"), #{observer => Obs}),
    receive {event, [wasm_tools, load, stop], #{duration := _, size := _},
             #{class := ok, digest := _}} -> ok
    after 1000 -> ct:fail(no_load_event)
    end,
    {ok, 3} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
    receive {event, [wasm_tools, call, start], _, #{tool := <<"add">>}} -> ok
    after 1000 -> ct:fail(no_call_event)
    end,
    receive {event, [wasm_tools, call, stop], _, #{class := ok}} -> ok
    after 1000 -> ct:fail(no_stop_event)
    end,
    {error, _} = wasm_tools_test:load(fixture("custom_host"), #{observer => Obs}),
    receive {event, [wasm_tools, load, stop], _, #{class := link, kind := missing_import}} -> ok
    after 1000 -> ct:fail(no_failed_load_event)
    end,
    ok = wasm_tools:unload(Calc).

%% What a component's http grant decides for a request, asked without running
%% the component: by name before resolution, by address after.
authorize(_) ->
    {ok, Http} = wasm_tools_test:load(fixture("http_client"),
                                      #{capabilities => #{http => [<<"api.example.com">>]}}),
    Request = #{scheme => <<"https">>, host => <<"api.example.com">>, port => 443},
    allow = wasm_tools:authorize(Http, Request),
    deny = wasm_tools:authorize(Http, Request#{port => 8443}),
    deny = wasm_tools:authorize(Http, Request#{host => <<"example.org">>}),
    allow = wasm_tools:authorize(Http, Request#{address => {93, 184, 216, 34}}),
    deny = wasm_tools:authorize(Http, Request#{address => {10, 0, 0, 1}}),
    %% Without an http grant, nothing goes.
    {ok, Calc} = wasm_tools_test:load(fixture("calculator")),
    deny = wasm_tools:authorize(Calc, Request),
    ok = wasm_tools:unload(Http),
    ok = wasm_tools:unload(Calc).

%% An observer that raises fails neither the load nor the call, and is
%% reported once in the log, at its first failure, whichever event it was.
-dialyzer({nowarn_function, observer_failure_is_logged_once/1}).
observer_failure_is_logged_once(_) ->
    %% A fun of its own, so no earlier run has logged it already.
    Ref = make_ref(),
    Broken = fun(_, _, _) -> error({observer_bug, Ref}) end,
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        {ok, Calc} = wasm_tools_test:load(fixture("calculator"), #{observer => Broken}),
        [#{level := warning}] = logs(),
        {ok, Again} = wasm_tools_test:load(fixture("calculator"), #{observer => Broken}),
        {ok, 3} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 1, <<"b">> => 2}),
        [] = logs(),
        ok = wasm_tools:unload(Calc),
        ok = wasm_tools:unload(Again)
    after
        logger:remove_handler(?MODULE)
    end.

%% Each call has its own instance.
isolation(_) ->
    {ok, L} = wasm_tools_test:load(fixture("limits")),
    {ok, 1} = wasm_tools:call(L, <<"bump">>, #{}),
    {ok, 1} = wasm_tools:call(L, <<"bump">>, #{}),
    ok = wasm_tools:unload(L).

%%% -------------------------------------------------------------- helpers ---

%% A logger handler that sends wasm_tools' log events to the test.
log(#{meta := #{domain := [wasm_tools | _]}} = Event, #{config := #{pid := Pid}}) ->
    Pid ! {log, Event};
log(_Event, _Config) ->
    ok.

logs() ->
    receive {log, Event} -> [Event | logs()]
    after 100 -> []
    end.

fixture(Name) ->
    {file, wasm_tools_test:fixture(Name)}.

wait_dead(Pid) ->
    Ref = monitor(process, Pid),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 2000 -> ct:fail({alive, Pid}) end.
