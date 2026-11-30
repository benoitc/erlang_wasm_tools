-module(wasm_tools_interop_SUITE).
-moduledoc """
The same component, the same call, here and in wasmtime: the answers match.

A component is a portable artifact: what wasm_tools answers must be what
another Component Model runtime answers. Each case runs
`wasmtime run --invoke 'f(args)' component.wasm` and compares its output with
`wasm_tools:call/3`. Skipped when `wasmtime` is not on the path.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([calculator/1, integers_past_53_bits/1, bytes/1, strings/1, records/1]).

all() -> [calculator, integers_past_53_bits, bytes, strings, records].

init_per_suite(Config) ->
    case os:find_executable("wasmtime") of
        false ->
            {skip, "wasmtime is not installed"};
        Wasmtime ->
            {ok, _} = application:ensure_all_started(wasm_tools),
            [{wasmtime, Wasmtime} | Config]
    end.

end_per_suite(_Config) ->
    ok.

calculator(Config) ->
    same(Config, "calculator", <<"add">>, #{<<"a">> => 20, <<"b">> => 22}, "add(20, 22)"),
    same(Config, "calculator", <<"multiply">>, #{<<"a">> => -6, <<"b">> => 7},
         "multiply(-6, 7)"),
    same(Config, "calculator", <<"add">>, #{<<"a">> => 2147483647, <<"b">> => 1},
         "add(2147483647, 1)").

integers_past_53_bits(Config) ->
    same(Config, "data_transform", <<"reinterpret">>, #{<<"v">> => -1}, "reinterpret(-1)").

bytes(Config) ->
    same(Config, "data_transform", <<"checksum">>, #{<<"data">> => <<"hello">>},
         "checksum([104, 101, 108, 108, 111])").

strings(Config) ->
    same(Config, "multi_iface", <<"version">>, #{}, "version()").

%% A record in and a result out, compared through wasmtime's printed form.
records(Config) ->
    {ok, {ok, #{<<"name">> := Name, <<"age">> := Age}}} =
        call("data_transform", <<"normalize">>,
             #{<<"p">> => #{<<"name">> => <<" Ada ">>, <<"age">> => 36, <<"email">> => none,
                            <<"tags">> => []}}),
    Out = wasmtime(Config, "data_transform",
                   "normalize({name: \" Ada \", age: 36, email: none, tags: []})"),
    ?assertMatch({_, _}, binary:match(Out, <<"name: \"", Name/binary, "\"">>)),
    ?assertMatch({_, _}, binary:match(Out, <<"age: ", (integer_to_binary(Age))/binary>>)).

%%% -------------------------------------------------------------- helpers ---

same(Config, Fixture, Name, Args, Invoke) ->
    {ok, Value} = call(Fixture, Name, Args),
    Out = wasmtime(Config, Fixture, Invoke),
    ?assertEqual({Invoke, wave(Value)}, {Invoke, string:trim(Out)}).

call(Fixture, Name, Args) ->
    {ok, C} = wasm_tools_test:load({file, wasm_tools_test:fixture(Fixture)}),
    try wasm_tools:call(C, Name, Args)
    after wasm_tools:unload(C)
    end.

wasmtime(Config, Fixture, Invoke) ->
    Port = open_port({spawn_executable, ?config(wasmtime, Config)},
                     [{args, ["run", "--invoke", Invoke, wasm_tools_test:fixture(Fixture)]},
                      exit_status, stderr_to_stdout, binary]),
    collect(Port, <<>>).

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, 0}} -> Acc;
        {Port, {exit_status, S}} -> ct:fail({wasmtime, S, Acc})
    after 60000 ->
        ct:fail(wasmtime_timeout)
    end.

%% How wasmtime prints a scalar result (WAVE).
wave(V) when is_integer(V) -> integer_to_binary(V);
wave(V) when is_binary(V) -> <<"\"", V/binary, "\"">>.
