-module(wasm_tools_json_prop_SUITE).
-moduledoc """
Properties of `wasm_tools_json` over generated types and values.

For any type with a JSON form and any native value of it:
- `roundtrip`: native to JSON, through OTP's `json` encoder and decoder, and
  back, gives the same value;
- `valid`: the JSON value passes its schema, checked with barrel_mcp's JSON
  Schema 2020-12 validator, and the schema passes the metaschema.
""".

-include_lib("proper/include/proper.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([roundtrip/1, valid/1]).

all() -> [roundtrip, valid].

roundtrip(_) ->
    check(prop_roundtrip(), 1000).

valid(_) ->
    check(prop_valid(), 500).

%% PropEr's own types: a `?FORALL' is a `proper:test()', which dialyzer will
%% not pass where `quickcheck/2' asks for an opaque `outer_test()'.
-dialyzer({nowarn_function, check/2}).
check(Prop, N) ->
    ?assert(proper:quickcheck(Prop, [{numtests, N}, {to_file, user}, noshrink])).

%%% ----------------------------------------------------------- properties ---

prop_roundtrip() ->
    ?FORALL({D, V}, typed_value(),
            begin
                {ok, Json} = wasm_tools_json:value(D, V),
                Wire = json:decode(iolist_to_binary(json:encode(Json))),
                ?WHENFAIL(io:format("~p~n~p~n~p~n", [D, V, Wire]),
                          wasm_tools_json:native(D, Wire) =:= {ok, V})
            end).

prop_valid() ->
    ?FORALL({D, V}, typed_value(),
            begin
                {ok, Json} = wasm_tools_json:value(D, V),
                {ok, Schema} = wasm_tools_json:value_schema(D),
                ?WHENFAIL(io:format("~p~n~p~n~p~n", [D, Json, Schema]),
                          barrel_mcp_jsonschema:validate_schema(Schema) =:= ok
                          andalso barrel_mcp_jsonschema:validate(Json, Schema) =:= ok)
            end).

%%% ----------------------------------------------------------- generators ---

typed_value() ->
    ?LET(D, desc(), {D, value(D)}).

desc() ->
    ?SIZED(S, desc(min(S, 12))).

desc(S) when S =< 1 ->
    scalar();
desc(S) ->
    Half = S div 2,
    frequency(
      [{6, scalar()},
       {1, ?LAZY({list, desc(Half)})},
       {1, ?LAZY(?LET(Ds, fields(Half), {record, Ds}))},
       {1, ?LAZY(?LET(Ds, non_empty(list(desc(Half div 2))), {tuple, Ds}))},
       {1, ?LAZY(?LET(Cs, cases(Half), {variant, Cs}))},
       {1, ?LET(Ns, names(), {enum, Ns})},
       {1, ?LET(Ns, names(), {flags, Ns})},
       {1, ?LAZY(?LET(D, not_option(Half), {option, D}))},
       {1, ?LAZY(?LET({O, E}, {arm(Half), arm(Half)}, {result, O, E}))}]).

scalar() ->
    elements([bool, u8, u16, u32, u64, s8, s16, s32, s64, f32, f64, char, string,
              {list, u8}]).

%% `option<option<T>>' has no JSON form.
not_option(S) ->
    ?SUCHTHAT(D, desc(S), not is_option(D)).

is_option({option, _}) -> true;
is_option(_) -> false.

arm(S) ->
    frequency([{1, none}, {3, desc(S)}]).

names() ->
    ?LET(N, range(1, 5), [<<"n", (integer_to_binary(I))/binary>> || I <- lists:seq(1, N)]).

fields(S) ->
    ?LET(Ns, names(), [{N, desc(S div 2)} || N <- Ns]).

cases(S) ->
    ?LET(Ns, names(), [{N, arm(S div 2)} || N <- Ns]).

value(bool) -> boolean();
value(u8) -> int(0, 16#FF);
value(u16) -> int(0, 16#FFFF);
value(u32) -> int(0, 16#FFFFFFFF);
value(u64) -> int(0, 16#FFFFFFFFFFFFFFFF);
value(s8) -> int(-16#80, 16#7F);
value(s16) -> int(-16#8000, 16#7FFF);
value(s32) -> int(-16#80000000, 16#7FFFFFFF);
value(s64) -> int(-16#8000000000000000, 16#7FFFFFFFFFFFFFFF);
value(f64) -> oneof([float(), -0.0, 0.0]);
value(f32) ->
    ?LET(F, float(-1.0e30, 1.0e30),
         begin <<F32:32/float>> = <<F:32/float>>, F32 end);
value(char) -> oneof([range(0, 16#D7FF), range(16#E000, 16#10FFFF)]);
value(string) -> proper_unicode:utf8();
value({list, u8}) -> binary();
value({list, D}) -> resize(4, list(value(D)));
value({record, Fields}) ->
    ?LET(Vs, [value(D) || {_, D} <- Fields],
         maps:from_list(lists:zip([F || {F, _} <- Fields], Vs)));
value({tuple, Ds}) ->
    ?LET(Vs, [value(D) || D <- Ds], list_to_tuple(Vs));
value({variant, Cases}) ->
    oneof([case D of
               none -> {N, undefined};
               _ -> ?LET(V, value(D), {N, V})
           end || {N, D} <- Cases]);
value({enum, Names}) -> elements(Names);
value({flags, Names}) ->
    ?LET(Picked, list(elements(Names)), [N || N <- Names, lists:member(N, Picked)]);
value({option, D}) -> oneof([none, ?LET(V, value(D), {some, V})]);
value({result, Ok, Err}) ->
    oneof([?LET(V, arm_value(Ok), {ok, V}), ?LET(V, arm_value(Err), {error, V})]).

arm_value(none) -> undefined;
arm_value(D) -> value(D).

%% Edges more often than a uniform draw would give them.
int(Min, Max) ->
    frequency([{1, elements([Min, Max, 0, 9007199254740991, -9007199254740991,
                             9007199254740992]
                            -- [X || X <- [9007199254740991, -9007199254740991,
                                            9007199254740992, 0],
                                     X < Min orelse X > Max])},
               {4, range(Min, Max)}]).
