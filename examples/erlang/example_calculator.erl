-module(example_calculator).
-moduledoc """
Load the calculator component, look at it, call it, and get its schema.

    rebar3 as test shell
    1> example_calculator:run().
""".
-export([run/0]).

-define(PATH, "test/fixtures/component/calculator.component.wasm").

run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    {ok, #{exports := Exports}} = wasm_tools:inspect({file, ?PATH}),
    io:format("exports: ~p~n", [[N || #{name := N} <- Exports]]),
    {ok, Calc} = wasm_tools:load({file, ?PATH}),
    {ok, Sum} = wasm_tools:call(Calc, <<"add">>, #{<<"a">> => 20, <<"b">> => 22}),
    {ok, Product} = wasm_tools:call(Calc, <<"multiply">>, #{<<"a">> => 6, <<"b">> => 7}),
    io:format("20 + 22 = ~p, 6 * 7 = ~p~n", [Sum, Product]),
    {ok, #{input := Input}} = wasm_tools:schema(Calc, <<"add">>),
    io:format("input schema: ~s~n", [json:encode(Input)]),
    ok = wasm_tools:unload(Calc).
