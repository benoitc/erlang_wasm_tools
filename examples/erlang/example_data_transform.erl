-module(example_data_transform).
-moduledoc """
Records, variants, enums, flags, options, results and bytes, both ways.

    rebar3 as test shell
    1> example_data_transform:run().
""".
-export([run/0]).

-define(PATH, "test/fixtures/component/data_transform.component.wasm").

run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, Data} = wasm_tools:load({file, ?PATH}),
    Person = #{<<"name">> => <<"  Ada Lovelace ">>, <<"age">> => 36,
               <<"email">> => {some, <<"ADA@example.org">>},
               <<"tags">> => [<<"Math">>, <<"math">>, <<" poetry ">>]},
    %% result<person, validation-error>: the call worked, the function said ok.
    {ok, {ok, Clean}} = wasm_tools:call(Data, <<"normalize">>, #{<<"p">> => Person}),
    io:format("normalized: ~p~n", [Clean]),
    %% ... or said why not, as a variant.
    {ok, {error, Why}} = wasm_tools:call(Data, <<"normalize">>,
                                         #{<<"p">> => Person#{<<"age">> => 200}}),
    io:format("refused: ~p~n", [Why]),
    {ok, Area} = wasm_tools:call(Data, <<"area">>, #{<<"s">> => {<<"circle">>, 1.0},
                                                     <<"u">> => <<"imperial">>}),
    io:format("area of a unit circle in square feet: ~.2f~n", [Area]),
    {ok, Summary} = wasm_tools:call(Data, <<"summarize">>, #{<<"values">> => [3.0, 1.5, 4.5]}),
    io:format("summary: ~p~n", [Summary]),
    {ok, Hash} = wasm_tools:call(Data, <<"checksum">>, #{<<"data">> => <<"hello">>}),
    io:format("fnv-1a of hello: ~.16b~n", [Hash]),
    ok = wasm_tools:unload(Data).
