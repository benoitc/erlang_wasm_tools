-module(wasm_tools_json_SUITE).
-moduledoc """
JSON Schema and JSON conversion for component types (`wasm_tools_json`).

Every schema built here is checked against the JSON Schema 2020-12 metaschema,
and every JSON value against its schema, with barrel_mcp's validator: the
schemas are what an MCP client validates against. The last group calls the
`data_transform` component with arguments converted from JSON, through
erlang_wasm's supported `wasm_component:call/4`, with the signatures its WIT
declares (`test/fixtures/component/data_transform/wit/transform.wit`).
""".

-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0]).
-export([calculator_schema/1, integers/1, sixty_four_bits/1, floats/1,
         chars_and_strings/1, bytes/1, records/1, tuples/1, variants/1,
         enums_and_flags/1, options/1, results/1, function_results/1,
         unsupported/1, errors_point_at_the_value/1, args_refuse_unknown/1,
         call_data_transform/1]).

all() ->
    [{group, mapping}, {group, component}].

groups() ->
    [{mapping, [parallel],
      [calculator_schema, integers, sixty_four_bits, floats, chars_and_strings,
       bytes, records, tuples, variants, enums_and_flags, options, results,
       function_results, unsupported, errors_point_at_the_value,
       args_refuse_unknown]},
     {component, [], [call_data_transform]}].

%%% ----------------------------------------------------------- the types ---

-define(PERSON, {record, [{<<"name">>, string}, {<<"age">>, u8},
                          {<<"email">>, {option, string}},
                          {<<"tags">>, {list, string}}]}).
-define(VERR, {variant, [{<<"empty-name">>, none}, {<<"too-old">>, u8},
                         {<<"bad-email">>, string}]}).
-define(SHAPE, {variant, [{<<"circle">>, f64}, {<<"rect">>, {tuple, [f64, f64]}},
                          {<<"point">>, none}]}).
-define(UNIT, {enum, [<<"metric">>, <<"imperial">>]}).
-define(PERMS, {flags, [<<"read">>, <<"write">>, <<"exec">>]}).
-define(SUMMARY, {record, [{<<"count">>, u32}, {<<"sum">>, f64},
                           {<<"min">>, {option, f64}}, {<<"max">>, {option, f64}}]}).

%%% ---------------------------------------------------------------- cases ---

calculator_schema(_) ->
    Def = #{params => [{<<"a">>, s32}, {<<"b">>, s32}], result => s32},
    {ok, #{input := In, output := Out}} = wasm_tools_json:schema(Def),
    Int = #{<<"type">> => <<"integer">>,
            <<"minimum">> => -2147483648, <<"maximum">> => 2147483647},
    ?assertEqual(#{<<"type">> => <<"object">>,
                   <<"properties">> => #{<<"a">> => Int, <<"b">> => Int},
                   <<"required">> => [<<"a">>, <<"b">>],
                   <<"additionalProperties">> => false}, In),
    ?assertEqual(#{<<"type">> => <<"object">>,
                   <<"properties">> => #{<<"result">> => Int},
                   <<"required">> => [<<"result">>],
                   <<"additionalProperties">> => false}, Out),
    valid_schema(In),
    valid_schema(Out),
    {ok, Args} = wasm_tools_json:args(Def, #{<<"a">> => 20, <<"b">> => 22}),
    ?assertEqual(#{<<"a">> => 20, <<"b">> => 22}, Args),
    ?assertEqual({ok, #{<<"result">> => 42}}, wasm_tools_json:output(Def, 42)).

integers(_) ->
    Bounds = [{u8, 0, 255}, {u16, 0, 65535}, {u32, 0, 4294967295},
              {s8, -128, 127}, {s16, -32768, 32767},
              {s32, -2147483648, 2147483647}],
    lists:foreach(
      fun({D, Min, Max}) ->
              roundtrip(D, Min),
              roundtrip(D, Max),
              bad(D, Min - 1),
              bad(D, Max + 1)
      end, Bounds),
    %% A float with no fraction is the same integer, as JSON Schema's
    %% `integer` says; one with a fraction is not.
    ?assertEqual({ok, 3}, wasm_tools_json:native(u8, 3.0)),
    bad(u8, 3.5),
    bad(u8, <<"3">>),
    bad(u8, true).

sixty_four_bits(_) ->
    Safe = 9007199254740991,
    ?assertEqual({ok, Safe}, wasm_tools_json:value(u64, Safe)),
    ?assertEqual({ok, <<"9007199254740992">>}, wasm_tools_json:value(u64, Safe + 1)),
    ?assertEqual({ok, -Safe}, wasm_tools_json:value(s64, -Safe)),
    ?assertEqual({ok, <<"-9223372036854775808">>},
                 wasm_tools_json:value(s64, -9223372036854775808)),
    roundtrip(u64, 18446744073709551615),
    roundtrip(s64, -9223372036854775808),
    roundtrip(s64, 9223372036854775807),
    ?assertEqual({ok, 42}, wasm_tools_json:native(u64, <<"42">>)),
    bad(u64, <<"18446744073709551616">>),
    bad(u64, 18446744073709551616),
    bad(u64, <<"-1">>),
    bad(u64, <<"01">>),
    bad(u64, <<"1e3">>),
    bad(s64, <<"9223372036854775808">>),
    %% A float past 2^53 is not exact, so it is refused rather than guessed.
    bad(u64, 1.0e17),
    {ok, Schema} = wasm_tools_json:value_schema(u64),
    valid_schema(Schema),
    valid(<<"18446744073709551615">>, Schema),
    valid(1, Schema).

floats(_) ->
    roundtrip(f64, 1.5),
    roundtrip(f64, -0.0),
    roundtrip(f32, 0.5),
    ?assertEqual({ok, 2.0}, wasm_tools_json:native(f64, 2)),
    bad(f32, 1.0e39),
    bad(f64, <<"1.5">>),
    lists:foreach(
      fun(Special) ->
              {error, #{class := invalid, kind := unrepresentable}} =
                  wasm_tools_json:value(f64, Special)
      end, [infinity, neg_infinity, {nan, 0, 1}]).

chars_and_strings(_) ->
    roundtrip(char, $a),
    roundtrip(char, 16#1F600),
    ?assertEqual({ok, <<"é"/utf8>>}, wasm_tools_json:value(char, 16#E9)),
    bad(char, <<"ab">>),
    bad(char, <<>>),
    {error, #{class := invalid, kind := bad_value}} =
        wasm_tools_json:value(char, 16#D800),
    roundtrip(string, <<"hello, ", "wörld"/utf8>>),
    bad(string, <<16#FF>>),
    bad(string, 1).

bytes(_) ->
    ?assertEqual({ok, <<"aGk=">>}, wasm_tools_json:value({list, u8}, <<"hi">>)),
    ?assertEqual({ok, <<"hi">>}, wasm_tools_json:native({list, u8}, <<"aGk=">>)),
    roundtrip({list, u8}, <<0, 255, 10>>),
    bad({list, u8}, <<"not base64!">>),
    bad({list, u8}, [1, 2]),
    %% Any other list is an array.
    roundtrip({list, u32}, [1, 2, 3]),
    roundtrip({list, string}, []).

records(_) ->
    P = #{<<"name">> => <<"Ada">>, <<"age">> => 36, <<"email">> => none,
          <<"tags">> => [<<"a">>]},
    {ok, Json} = wasm_tools_json:value(?PERSON, P),
    %% An option field is written, as null.
    ?assertEqual(null, maps:get(<<"email">>, Json)),
    roundtrip(?PERSON, P),
    %% ... and may be left out on the way in.
    {ok, P2} = wasm_tools_json:native(?PERSON, maps:remove(<<"email">>, Json)),
    ?assertEqual(none, maps:get(<<"email">>, P2)),
    {ok, Schema} = wasm_tools_json:value_schema(?PERSON),
    ?assertEqual([<<"name">>, <<"age">>, <<"tags">>], maps:get(<<"required">>, Schema)),
    bad(?PERSON, maps:remove(<<"age">>, Json)),
    bad(?PERSON, Json#{<<"extra">> => 1}),
    bad(?PERSON, [Json]).

tuples(_) ->
    D = {tuple, [u32, string, bool]},
    {ok, Json} = wasm_tools_json:value(D, {1, <<"x">>, true}),
    ?assertEqual([1, <<"x">>, true], Json),
    roundtrip(D, {1, <<"x">>, true}),
    bad(D, [1, <<"x">>]),
    bad(D, [1, <<"x">>, true, 4]).

variants(_) ->
    ?assertEqual({ok, #{<<"tag">> => <<"circle">>, <<"val">> => 2.0}},
                 wasm_tools_json:value(?SHAPE, {<<"circle">>, 2.0})),
    ?assertEqual({ok, #{<<"tag">> => <<"point">>}},
                 wasm_tools_json:value(?SHAPE, {<<"point">>, undefined})),
    roundtrip(?SHAPE, {<<"rect">>, {3.0, 4.0}}),
    roundtrip(?SHAPE, {<<"point">>, undefined}),
    bad(?SHAPE, #{<<"tag">> => <<"square">>, <<"val">> => 1.0}),
    bad(?SHAPE, #{<<"tag">> => <<"circle">>}),
    bad(?SHAPE, #{<<"tag">> => <<"point">>, <<"val">> => 1}),
    bad(?SHAPE, #{<<"val">> => 1}).

enums_and_flags(_) ->
    roundtrip(?UNIT, <<"metric">>),
    bad(?UNIT, <<"kelvin">>),
    %% Flags come back in declaration order, whatever order they went in.
    ?assertEqual({ok, [<<"read">>, <<"exec">>]},
                 wasm_tools_json:native(?PERMS, [<<"exec">>, <<"read">>])),
    ?assertEqual({ok, [<<"read">>, <<"exec">>]},
                 wasm_tools_json:value(?PERMS, [<<"exec">>, <<"read">>])),
    roundtrip(?PERMS, []),
    bad(?PERMS, [<<"read">>, <<"read">>]),
    bad(?PERMS, [<<"admin">>]).

options(_) ->
    roundtrip({option, u32}, none),
    roundtrip({option, u32}, {some, 7}),
    ?assertEqual({ok, null}, wasm_tools_json:value({option, u32}, none)),
    ?assertEqual({ok, 7}, wasm_tools_json:value({option, u32}, {some, 7})),
    %% none and some(none) would both be null.
    {error, #{class := invalid, kind := nested_option}} =
        wasm_tools_json:value_schema({option, {option, u32}}),
    {error, #{kind := nested_option}} = wasm_tools_json:native({option, {option, u32}}, null).

results(_) ->
    D = {result, u32, string},
    ?assertEqual({ok, #{<<"ok">> => 1}}, wasm_tools_json:value(D, {ok, 1})),
    ?assertEqual({ok, #{<<"error">> => <<"no">>}}, wasm_tools_json:value(D, {error, <<"no">>})),
    roundtrip(D, {ok, 1}),
    roundtrip(D, {error, <<"no">>}),
    roundtrip({result, none, none}, {ok, undefined}),
    roundtrip({result, none, string}, {error, <<"e">>}),
    bad(D, #{<<"ok">> => 1, <<"error">> => <<"x">>}),
    bad(D, #{}),
    bad({result, none, none}, #{<<"ok">> => 1}).

function_results(_) ->
    Normalize = #{params => [{<<"p">>, ?PERSON}], result => {result, ?PERSON, ?VERR}},
    {ok, #{output := Out}} = wasm_tools_json:schema(Normalize),
    valid_schema(Out),
    {ok, PersonSchema} = wasm_tools_json:value_schema(?PERSON),
    %% The output of a function returning result<T, E> is T; E is reported apart.
    ?assertEqual(PersonSchema, maps:get(<<"result">>, maps:get(<<"properties">>, Out))),
    P = #{<<"name">> => <<"Ada">>, <<"age">> => 36, <<"email">> => none, <<"tags">> => []},
    {ok, #{<<"result">> := PJson} = Obj} = wasm_tools_json:output(Normalize, {ok, P}),
    valid(Obj, Out),
    ?assertEqual(<<"Ada">>, maps:get(<<"name">>, PJson)),
    ?assertEqual({guest_error, #{<<"tag">> => <<"too-old">>, <<"val">> => 200}},
                 wasm_tools_json:output(Normalize, {error, {<<"too-old">>, 200}})),
    Nothing = #{params => [], result => none},
    ?assertEqual({ok, #{input => #{<<"type">> => <<"object">>,
                                   <<"properties">> => #{},
                                   <<"additionalProperties">> => false},
                        output => undefined}}, wasm_tools_json:schema(Nothing)),
    ?assertEqual({ok, undefined}, wasm_tools_json:output(Nothing, undefined)),
    ?assertEqual({ok, #{}}, wasm_tools_json:args(Nothing, #{})).

unsupported(_) ->
    lists:foreach(
      fun(D) ->
              {error, #{class := invalid, kind := unsupported_type}} =
                  wasm_tools_json:value_schema(D),
              {error, #{kind := unsupported_type}} = wasm_tools_json:native(D, 1),
              {error, #{kind := unsupported_type}} = wasm_tools_json:value(D, 1)
      end,
      [{own, 0}, {borrow, 0}, handle, {stream, u8}, {future, u32}, error_context,
       {typeref, 3}]),
    %% Refused by type, not by value: an empty list of handles too.
    {error, #{kind := unsupported_type, ctx := #{path := [0]}}} =
        wasm_tools_json:native({list, {own, 0}}, []),
    {error, #{kind := unsupported_type, ctx := #{path := [<<"r">>]}}} =
        wasm_tools_json:args(#{params => [{<<"r">>, {own, 0}}], result => none}, #{}).

errors_point_at_the_value(_) ->
    Def = #{params => [{<<"p">>, ?PERSON}], result => none},
    Json = #{<<"p">> => #{<<"name">> => <<"Ada">>, <<"age">> => 300, <<"tags">> => []}},
    {error, #{class := argument, kind := bad_argument, msg := Msg,
              ctx := #{path := Path, expected := u8, got := 300}}} =
        wasm_tools_json:args(Def, Json),
    ?assertEqual([<<"p">>, <<"age">>], Path),
    ?assertEqual(<<"expected an integer from 0 to 255 at /p/age">>, Msg),
    {error, #{ctx := #{path := [<<"p">>, <<"tags">>, 1]}}} =
        wasm_tools_json:args(Def, #{<<"p">> => #{<<"name">> => <<"A">>, <<"age">> => 1,
                                                 <<"tags">> => [<<"x">>, 2]}}),
    {error, #{ctx := #{path := [<<"p">>, <<"name">>], got := missing}}} =
        wasm_tools_json:args(Def, #{<<"p">> => #{<<"age">> => 1, <<"tags">> => []}}),
    %% A large value is never copied into the error.
    {error, #{ctx := #{got := string}}} =
        wasm_tools_json:native(u8, binary:copy(<<"x">>, 100000)).

args_refuse_unknown(_) ->
    Def = #{params => [{<<"a">>, s32}], result => s32},
    {error, #{kind := bad_argument, ctx := #{path := [<<"b">>]}}} =
        wasm_tools_json:args(Def, #{<<"a">> => 1, <<"b">> => 2}),
    {error, #{kind := bad_argument, ctx := #{path := []}}} =
        wasm_tools_json:args(Def, [1]),
    {error, #{kind := bad_argument, ctx := #{path := [<<"a">>], got := missing}}} =
        wasm_tools_json:args(Def, #{}).

%% JSON in, the component, JSON out: the path an MCP call takes.
call_data_transform(_) ->
    {ok, _} = application:ensure_all_started(wasm),
    {ok, Bin} = file:read_file(fixture("data_transform")),
    Calls =
        [{<<"normalize">>, [{<<"p">>, ?PERSON}], {result, ?PERSON, ?VERR},
          #{<<"p">> => #{<<"name">> => <<"  Ada ">>, <<"age">> => 36,
                         <<"email">> => <<"ADA@x.org">>,
                         <<"tags">> => [<<"B">>, <<"a">>, <<"b">>]}},
          {ok, #{<<"result">> => #{<<"name">> => <<"Ada">>, <<"age">> => 36,
                                   <<"email">> => <<"ada@x.org">>,
                                   <<"tags">> => [<<"a">>, <<"b">>]}}}},
         {<<"normalize">>, [{<<"p">>, ?PERSON}], {result, ?PERSON, ?VERR},
          #{<<"p">> => #{<<"name">> => <<" ">>, <<"age">> => 1, <<"tags">> => []}},
          {guest_error, #{<<"tag">> => <<"empty-name">>}}},
         {<<"area">>, [{<<"s">>, ?SHAPE}, {<<"u">>, ?UNIT}], f64,
          #{<<"s">> => #{<<"tag">> => <<"rect">>, <<"val">> => [3, 4]},
            <<"u">> => <<"metric">>},
          {ok, #{<<"result">> => 12.0}}},
         {<<"summarize">>, [{<<"values">>, {list, f64}}], ?SUMMARY,
          %% Rust sums floats from -0.0, so an empty sum is -0.0, and JSON
          %% keeps the sign.
          #{<<"values">> => []},
          {ok, #{<<"result">> => #{<<"count">> => 0, <<"sum">> => -0.0,
                                   <<"min">> => null, <<"max">> => null}}}},
         {<<"checksum">>, [{<<"data">>, {list, u8}}], u64,
          #{<<"data">> => base64:encode(<<"hello">>)},
          {ok, #{<<"result">> => <<"11831194018420276491">>}}},
         {<<"grant">>, [{<<"current">>, ?PERMS}, {<<"extra">>, ?PERMS}], ?PERMS,
          #{<<"current">> => [<<"exec">>], <<"extra">> => [<<"read">>]},
          {ok, #{<<"result">> => [<<"read">>, <<"exec">>]}}},
         {<<"split">>, [{<<"input">>, string}, {<<"sep">>, char}], {list, string},
          #{<<"input">> => <<"a,b,,c">>, <<"sep">> => <<",">>},
          {ok, #{<<"result">> => [<<"a">>, <<"b">>, <<>>, <<"c">>]}}},
         {<<"reinterpret">>, [{<<"v">>, s64}], u64, #{<<"v">> => -1},
          {ok, #{<<"result">> => <<"18446744073709551615">>}}},
         {<<"swap">>, [{<<"t">>, {tuple, [u32, string, bool]}}],
          {tuple, [bool, string, u32]},
          #{<<"t">> => [7, <<"x">>, true]},
          {ok, #{<<"result">> => [true, <<"x">>, 7]}}}],
    lists:foreach(
      fun({Export, Params, Result, JsonArgs, Expected}) ->
              Def = #{params => Params, result => Result},
              {ok, #{input := In, output := Out}} = wasm_tools_json:schema(Def),
              valid(JsonArgs, In),
              {ok, Args} = wasm_tools_json:args(Def, JsonArgs),
              Ordered = [maps:get(N, Args) || {N, _} <- Params],
              {ok, Inst} = wasm_component:instantiate(Bin),
              {ok, Native} = wasm_component:call(Inst, Export,
                                                 {[D || {_, D} <- Params], Result},
                                                 Ordered),
              ok = wasm_component:destroy(Inst),
              Got = wasm_tools_json:output(Def, Native),
              ?assertEqual({Export, Expected}, {Export, Got}),
              case Got of
                  {ok, Obj} -> valid(Obj, Out);
                  {guest_error, _} -> ok
              end
      end, Calls).

%%% -------------------------------------------------------------- helpers ---

%% Native to JSON, through the encoder and the decoder, and back: the same
%% value, and JSON its schema accepts.
roundtrip(D, Native) ->
    {ok, Json} = wasm_tools_json:value(D, Native),
    Wire = json:decode(iolist_to_binary(json:encode(Json))),
    ?assertEqual({D, {ok, Native}}, {D, wasm_tools_json:native(D, Wire)}),
    {ok, Schema} = wasm_tools_json:value_schema(D),
    valid(Wire, Schema).

bad(D, Json) ->
    case wasm_tools_json:native(D, Json) of
        {error, #{class := argument, kind := bad_argument}} -> ok;
        Other -> ct:fail({accepted, D, Json, Other})
    end.

valid_schema(Schema) ->
    ?assertEqual(ok, barrel_mcp_jsonschema:validate_schema(Schema)).

valid(Json, Schema) ->
    ?assertEqual({ok, Json, Schema},
                 case barrel_mcp_jsonschema:validate(Json, Schema) of
                     ok -> {ok, Json, Schema};
                     Error -> Error
                 end).

%% The fixtures sit next to this suite's source, in the repository.
fixture(Name) ->
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    filename:join([filename:dirname(Source), "fixtures", "component",
                   Name ++ ".component.wasm"]).
