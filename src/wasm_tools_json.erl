-module(wasm_tools_json).
-moduledoc """
JSON Schema for a component function, and JSON values to native values and back.

A component function's types are Component Model descriptors, the terms
erlang_wasm's `wasm_component:call/4` takes (`s32`, `{list, string}`,
`{record, [{Name, Desc}]}`, ...). This module turns them into JSON Schema 2020-12
and converts between JSON terms, as OTP's `json` module decodes them (maps with
binary keys, lists, binaries, numbers, `true`, `false`, `null`), and the native
values erlang_wasm passes and returns. Nothing here runs guest code, and the
native API never calls it: JSON is only for consumers that need it, such as MCP.

| WIT | JSON Schema | JSON value |
| --- | --- | --- |
| `bool` | `boolean` | `true` |
| `s8` to `s32`, `u8` to `u32` | `integer` with `minimum` and `maximum` | `42` |
| `s64`, `u64` | `anyOf`: an integer in range, or a decimal string | a number up to 2^53-1 in magnitude, a string beyond |
| `f32`, `f64` | `number` | NaN and the infinities have no JSON form and are refused |
| `char` | a `string` of one character | `"a"` |
| `string` | `string` | `"text"` |
| `list<u8>` | `string` with `contentEncoding: base64` | `"aGk="` |
| `list<T>` | `array` | `[1, 2]` |
| record | `object`; every field required except an option | every field written, `none` as `null` |
| tuple | `array` with `prefixItems`, fixed length | `[1, "a"]` |
| variant | `oneOf` objects with a `tag` and, for a case with a payload, a `val` | `{"tag": "circle", "val": 2.0}` |
| enum | `string` with `enum` | `"red"` |
| flags | `array` of distinct names | `["read", "write"]`, in declaration order |
| `option<T>` | `anyOf [T, null]` | `null` for `none` |
| `result<T, E>` | `oneOf` `{"ok": T}` and `{"error": E}` | `{"ok": 1}`; a missing arm is `null` |

`option<option<T>>` is refused: both `none` and `some(none)` would be `null`.
Resources, streams, futures and error contexts are refused: a handle means
nothing outside the instance that made it.

A function is a map `#{params := [{Name, Desc}], result := Desc | none}`. Its
input is an object of its parameters; its output is an object
`{"result": V}`, because MCP wants structured content to be an object. A
function returning `result<T, E>` has `T` as its output and its `error` value
reported apart (`output/2`).

Errors are values, never raised: `#{class, kind, msg, ctx}`. A JSON value that
does not fit is `#{class := argument, kind := bad_argument}` with `ctx` holding
`path`, the JSON pointer segments to the value, `expected`, the descriptor, and
`got`, the value when it is a number, a boolean or `null`, and its JSON type
otherwise.
""".

-export([schema/1, value_schema/1, args/2, native/2, value/2, output/2]).

-export_type([desc/0, definition/0, json/0, error/0]).

-doc "A Component Model value type, as erlang_wasm's `wasm_component:call/4` takes it.".
-type desc() :: u8 | u16 | u32 | u64 | s8 | s16 | s32 | s64
              | f32 | f64 | bool | char | string
              | {list, desc()}
              | {record, [{binary(), desc()}]}
              | {tuple, [desc()]}
              | {enum, [binary()]}
              | {variant, [{binary(), desc() | none}]}
              | {option, desc()}
              | {result, desc() | none, desc() | none}
              | {flags, [binary()]}
              | term().

-doc "One function: its named parameters and its result.".
-type definition() :: #{params := [{binary(), desc()}],
                        result := desc() | none,
                        atom() => term()}.

-doc "A JSON term, as OTP's `json:decode/1` returns it.".
-type json() :: null | boolean() | number() | binary() | [json()]
              | #{binary() => json()}.

-type error() :: #{class := argument | invalid, kind := atom(),
                   msg := binary(), ctx := map()}.

%% 2^53 - 1: the largest integer every JSON reader holds exactly.
-define(SAFE_INT, 9007199254740991).
%% The largest finite f32.
-define(F32_MAX, 3.4028234663852886e38).

%%% ------------------------------------------------------------- schemas ---

-doc """
The input and output JSON Schemas of a function.

`output` is `undefined` for a function without a result.
""".
-spec schema(definition()) ->
          {ok, #{input := map(), output := map() | undefined}} | {error, error()}.
schema(#{params := Params, result := Result}) ->
    capture(fun() ->
                    #{input => input_schema(Params),
                      output => output_schema(Result)}
            end).

-doc "The JSON Schema of one value type.".
-spec value_schema(desc()) -> {ok, map()} | {error, error()}.
value_schema(Desc) ->
    capture(fun() -> s(Desc, []) end).

input_schema(Params) ->
    Props = maps:from_list([{Name, s(D, [Name])} || {Name, D} <- Params]),
    Required = [Name || {Name, D} <- Params, not is_option(D)],
    object(Props, Required).

output_schema(none) ->
    undefined;
output_schema({result, Ok, _Err}) ->
    wrap(arm_schema(Ok, [<<"result">>]));
output_schema(Desc) ->
    wrap(s(Desc, [<<"result">>])).

wrap(Schema) ->
    object(#{<<"result">> => Schema}, [<<"result">>]).

object(Props, Required) ->
    Base = #{<<"type">> => <<"object">>, <<"properties">> => Props,
             <<"additionalProperties">> => false},
    case Required of
        [] -> Base;
        _ -> Base#{<<"required">> => Required}
    end.

s(bool, _) ->
    #{<<"type">> => <<"boolean">>};
s(D, _) when D =:= s64; D =:= u64 ->
    {Min, Max} = range(D),
    Pattern = case D of
                  s64 -> <<"^-?(0|[1-9][0-9]*)$">>;
                  u64 -> <<"^(0|[1-9][0-9]*)$">>
              end,
    #{<<"anyOf">> => [#{<<"type">> => <<"integer">>,
                        <<"minimum">> => Min, <<"maximum">> => Max},
                      #{<<"type">> => <<"string">>, <<"pattern">> => Pattern}]};
s(D, _) when D =:= u8; D =:= u16; D =:= u32; D =:= s8; D =:= s16; D =:= s32 ->
    {Min, Max} = range(D),
    #{<<"type">> => <<"integer">>, <<"minimum">> => Min, <<"maximum">> => Max};
s(D, _) when D =:= f32; D =:= f64 ->
    #{<<"type">> => <<"number">>};
s(char, _) ->
    #{<<"type">> => <<"string">>, <<"minLength">> => 1, <<"maxLength">> => 1};
s(string, _) ->
    #{<<"type">> => <<"string">>};
s({list, u8}, _) ->
    #{<<"type">> => <<"string">>, <<"contentEncoding">> => <<"base64">>};
s({list, D}, Path) ->
    #{<<"type">> => <<"array">>, <<"items">> => s(D, Path ++ [0])};
s({record, Fields}, Path) when is_list(Fields), Fields =/= [] ->
    Props = maps:from_list([{F, s(D, Path ++ [F])} || {F, D} <- Fields]),
    object(Props, [F || {F, D} <- Fields, not is_option(D)]);
s({tuple, Ds}, Path) when is_list(Ds), Ds =/= [] ->
    N = length(Ds),
    Items = [s(D, Path ++ [I]) || {I, D} <- enumerate(Ds)],
    #{<<"type">> => <<"array">>, <<"prefixItems">> => Items, <<"items">> => false,
      <<"minItems">> => N, <<"maxItems">> => N};
s({variant, Cases}, Path) when is_list(Cases), Cases =/= [] ->
    #{<<"oneOf">> => [case_schema(C, Path) || C <- Cases]};
s({enum, Names}, _) when is_list(Names), Names =/= [] ->
    #{<<"type">> => <<"string">>, <<"enum">> => Names};
s({flags, Names}, _) when is_list(Names), Names =/= [] ->
    #{<<"type">> => <<"array">>,
      <<"items">> => #{<<"type">> => <<"string">>, <<"enum">> => Names},
      <<"uniqueItems">> => true};
s({option, {option, _}} = D, Path) ->
    unsupported(D, Path, nested_option);
s({option, D}, Path) ->
    #{<<"anyOf">> => [s(D, Path), #{<<"type">> => <<"null">>}]};
s({result, Ok, Err}, Path) ->
    #{<<"oneOf">> => [object(#{<<"ok">> => arm_schema(Ok, Path ++ [<<"ok">>])},
                             [<<"ok">>]),
                      object(#{<<"error">> => arm_schema(Err, Path ++ [<<"error">>])},
                             [<<"error">>])]};
s(D, Path) ->
    unsupported(D, Path, unsupported_type).

case_schema({Name, none}, _Path) ->
    object(#{<<"tag">> => #{<<"const">> => Name}}, [<<"tag">>]);
case_schema({Name, D}, Path) ->
    object(#{<<"tag">> => #{<<"const">> => Name},
             <<"val">> => s(D, Path ++ [<<"val">>])},
           [<<"tag">>, <<"val">>]).

arm_schema(none, _Path) -> #{<<"type">> => <<"null">>};
arm_schema(D, Path) -> s(D, Path).

%%% ------------------------------------------------------- JSON to native ---

-doc """
A function's arguments, from a JSON object keyed by parameter name, as the
native map `wasm_tools:call/3` takes.

A missing `option` parameter is `none`; any other missing parameter, and any
key that is not a parameter, is an error.
""".
-spec args(definition(), json()) -> {ok, #{binary() => term()}} | {error, error()}.
args(#{params := Params}, Json) ->
    capture(fun() ->
                    _ = [check(D, [Name]) || {Name, D} <- Params],
                    Obj = expect_object(Json, {record, Params}, []),
                    fields(Params, Obj, [], parameter)
            end).

-doc "A native value of type `Desc`, from its JSON form.".
-spec native(desc(), json()) -> {ok, term()} | {error, error()}.
native(Desc, Json) ->
    capture(fun() -> check(Desc, []), n(Desc, Json, []) end).

n(bool, V, _) when is_boolean(V) ->
    V;
n(D, V, Path) when D =:= u8; D =:= u16; D =:= u32; D =:= s8; D =:= s16; D =:= s32 ->
    in_range(D, integer_value(D, V, Path), V, Path);
n(D, V, Path) when D =:= s64; D =:= u64 ->
    I = case V of
            B when is_binary(B) -> decimal(D, B, Path);
            _ -> integer_value(D, V, Path)
        end,
    in_range(D, I, V, Path);
n(f64, V, Path) when is_number(V) ->
    to_float(f64, V, Path);
n(f32, V, Path) when is_number(V) ->
    F = to_float(f32, V, Path),
    case abs(F) =< ?F32_MAX of
        true -> F;
        false -> bad(f32, V, Path)
    end;
n(char, V, Path) when is_binary(V) ->
    case unicode:characters_to_list(V) of
        [C] when is_integer(C) -> C;
        _ -> bad(char, V, Path)
    end;
n(string, V, Path) when is_binary(V) ->
    case unicode:characters_to_binary(V) of
        V -> V;
        _ -> bad(string, V, Path)
    end;
n({list, u8} = D, V, Path) when is_binary(V) ->
    try base64:decode(V)
    catch _:_ -> bad(D, V, Path)
    end;
%% Bytes are a base64 string and nothing else, as the schema says: an array
%% of numbers would be a second way to write the same value.
n({list, u8} = D, V, Path) ->
    bad(D, V, Path);
n({list, D}, V, Path) when is_list(V) ->
    [n(D, E, Path ++ [I]) || {I, E} <- enumerate(V)];
n({record, Fields} = D, V, Path) ->
    fields(Fields, expect_object(V, D, Path), Path, field);
n({tuple, Ds} = D, V, Path) when is_list(V) ->
    case length(V) =:= length(Ds) of
        true -> list_to_tuple([n(Di, E, Path ++ [I])
                               || {I, {Di, E}} <- enumerate(lists:zip(Ds, V))]);
        false -> bad(D, V, Path)
    end;
n({variant, Cases} = D, V, Path) ->
    Obj = expect_object(V, D, Path),
    Tag = maps:get(<<"tag">>, Obj, undefined),
    case lists:keyfind(Tag, 1, Cases) of
        {Tag, none} ->
            only_keys(Obj, [<<"tag">>], D, Path),
            {Tag, undefined};
        {Tag, Payload} ->
            only_keys(Obj, [<<"tag">>, <<"val">>], D, Path),
            case maps:find(<<"val">>, Obj) of
                {ok, P} -> {Tag, n(Payload, P, Path ++ [<<"val">>])};
                error -> bad(Payload, missing, Path ++ [<<"val">>])
            end;
        false ->
            bad(D, Tag, Path ++ [<<"tag">>])
    end;
n({enum, Names} = D, V, Path) when is_binary(V) ->
    case lists:member(V, Names) of
        true -> V;
        false -> bad(D, V, Path)
    end;
n({flags, Names} = D, V, Path) when is_list(V) ->
    Unknown = [F || F <- V, not lists:member(F, Names)],
    Distinct = length(lists:usort(V)) =:= length(V),
    case Unknown =:= [] andalso Distinct of
        true -> [F || F <- Names, lists:member(F, V)];
        false -> bad(D, V, Path)
    end;
n({option, {option, _}} = D, _V, Path) ->
    unsupported(D, Path, nested_option);
n({option, _}, null, _) ->
    none;
n({option, D}, V, Path) ->
    {some, n(D, V, Path)};
n({result, Ok, Err} = D, V, Path) ->
    case expect_object(V, D, Path) of
        #{<<"ok">> := P} = Obj when map_size(Obj) =:= 1 ->
            {ok, arm(Ok, P, Path ++ [<<"ok">>])};
        #{<<"error">> := P} = Obj when map_size(Obj) =:= 1 ->
            {error, arm(Err, P, Path ++ [<<"error">>])};
        _ ->
            bad(D, V, Path)
    end;
n(D, V, Path) ->
    case supported(D) of
        true -> bad(D, V, Path);
        false -> unsupported(D, Path, unsupported_type)
    end.

arm(none, null, _Path) -> undefined;
arm(none, V, Path) -> bad(none, V, Path);
arm(D, V, Path) -> n(D, V, Path).

%% The members of a record, or the parameters of a function, read from an
%% object: every one present or an option, no other key.
fields(Fields, Obj, Path, What) ->
    Known = [F || {F, _} <- Fields],
    case [K || K <- maps:keys(Obj), not lists:member(K, Known)] of
        [] -> ok;
        [Extra | _] -> throw_error(argument, bad_argument, Path ++ [Extra],
                                   <<"no such ", (atom_to_binary(What))/binary>>,
                                   #{expected => none, got => present})
    end,
    maps:from_list(
      [{F, case maps:find(F, Obj) of
               {ok, V} -> n(D, V, Path ++ [F]);
               error ->
                   case is_option(D) of
                       true -> none;
                       false -> bad(D, missing, Path ++ [F])
                   end
           end} || {F, D} <- Fields]).

only_keys(Obj, Allowed, D, Path) ->
    case [K || K <- maps:keys(Obj), not lists:member(K, Allowed)] of
        [] -> ok;
        _ -> bad(D, Obj, Path)
    end.

expect_object(V, _D, _Path) when is_map(V) -> V;
expect_object(V, D, Path) -> bad(D, V, Path).

%% An integer, or a float with no fraction small enough to be exact.
integer_value(_D, V, _Path) when is_integer(V) ->
    V;
integer_value(D, V, Path) when is_float(V) ->
    case abs(V) =< ?SAFE_INT andalso V == trunc(V) of
        true -> trunc(V);
        false -> bad(D, V, Path)
    end;
integer_value(D, V, Path) ->
    bad(D, V, Path).

decimal(D, B, Path) ->
    Pattern = case D of
                  s64 -> "^-?(0|[1-9][0-9]*)$";
                  u64 -> "^(0|[1-9][0-9]*)$"
              end,
    case re:run(B, Pattern, [{capture, none}]) of
        match -> binary_to_integer(B);
        nomatch -> bad(D, B, Path)
    end.

in_range(D, I, Orig, Path) ->
    {Min, Max} = range(D),
    case I >= Min andalso I =< Max of
        true -> I;
        false -> bad(D, Orig, Path)
    end.

to_float(_D, V, _Path) when is_float(V) ->
    V;
to_float(D, V, Path) ->
    try float(V)
    catch error:badarg -> bad(D, V, Path)
    end.

%%% ------------------------------------------------------- native to JSON ---

-doc "The JSON form of a native value of type `Desc`.".
-spec value(desc(), term()) -> {ok, json()} | {error, error()}.
value(Desc, Native) ->
    capture(fun() -> check(Desc, []), j(Desc, Native, []) end).

-doc """
A function's result as the JSON object its output schema describes.

`{ok, undefined}` for a function without a result. When the function returns
`result<T, E>`, an `ok` is `{ok, #{<<"result">> => T}}` and an `error` is
`{guest_error, E}`, so a caller such as MCP can report it as a tool error.
""".
-spec output(definition(), term()) ->
          {ok, #{binary() => json()} | undefined} | {guest_error, json()}
          | {error, error()}.
output(#{result := none}, _Native) ->
    {ok, undefined};
output(#{result := Desc} = Def, Native) ->
    case capture(fun() -> check(Desc, [<<"result">>]) end) of
        {ok, _} -> output_checked(Def, Native);
        {error, _} = E -> E
    end.

output_checked(#{result := {result, Ok, Err}}, Native) ->
    Path = [<<"result">>],
    case Native of
        {ok, V} ->
            capture(fun() -> #{<<"result">> => j_arm(Ok, V, Path)} end);
        {error, V} ->
            case capture(fun() -> j_arm(Err, V, Path) end) of
                {ok, Json} -> {guest_error, Json};
                {error, _} = E -> E
            end;
        _ ->
            {error, bad_value({result, Ok, Err}, Native, Path)}
    end;
output_checked(#{result := Desc}, Native) ->
    capture(fun() -> #{<<"result">> => j(Desc, Native, [<<"result">>])} end).

j(bool, V, _) when is_boolean(V) ->
    V;
j(D, V, Path) when D =:= s64; D =:= u64 ->
    I = in_range_value(D, V, Path),
    case abs(I) =< ?SAFE_INT of
        true -> I;
        false -> integer_to_binary(I)
    end;
j(D, V, Path) when D =:= u8; D =:= u16; D =:= u32; D =:= s8; D =:= s16; D =:= s32 ->
    in_range_value(D, V, Path);
j(D, V, _) when (D =:= f32 orelse D =:= f64), is_float(V) ->
    V;
j(D, V, Path) when D =:= f32; D =:= f64 ->
    case V of
        _ when V =:= infinity; V =:= neg_infinity; element(1, V) =:= nan ->
            throw_error(invalid, unrepresentable, Path,
                        <<"has no JSON form (NaN or an infinity)">>, #{});
        _ ->
            throw({json_error, bad_value(D, V, Path)})
    end;
j(char, C, Path) when is_integer(C) ->
    try <<C/utf8>>
    catch error:badarg -> throw({json_error, bad_value(char, C, Path)})
    end;
j(string, V, _) when is_binary(V) ->
    V;
j({list, u8}, V, _) when is_binary(V) ->
    base64:encode(V);
j({list, u8} = D, V, Path) ->
    throw({json_error, bad_value(D, V, Path)});
j({list, D}, V, Path) when is_list(V) ->
    [j(D, E, Path ++ [I]) || {I, E} <- enumerate(V)];
j({record, Fields} = D, V, Path) when is_map(V) ->
    maps:from_list(
      [{F, case maps:find(F, V) of
               {ok, Fv} -> j(Fd, Fv, Path ++ [F]);
               error -> throw({json_error, bad_value(D, V, Path)})
           end} || {F, Fd} <- Fields]);
j({tuple, Ds} = D, V, Path) when is_tuple(V) ->
    case tuple_size(V) =:= length(Ds) of
        true -> [j(Di, E, Path ++ [I])
                 || {I, {Di, E}} <- enumerate(lists:zip(Ds, tuple_to_list(V)))];
        false -> throw({json_error, bad_value(D, V, Path)})
    end;
j({variant, Cases} = D, {Name, Payload} = V, Path) ->
    case lists:keyfind(Name, 1, Cases) of
        {Name, none} -> #{<<"tag">> => Name};
        {Name, Pd} -> #{<<"tag">> => Name,
                        <<"val">> => j(Pd, Payload, Path ++ [<<"val">>])};
        false -> throw({json_error, bad_value(D, V, Path)})
    end;
j({enum, Names} = D, V, Path) when is_binary(V) ->
    case lists:member(V, Names) of
        true -> V;
        false -> throw({json_error, bad_value(D, V, Path)})
    end;
j({flags, Names} = D, V, Path) when is_list(V) ->
    case [F || F <- V, not lists:member(F, Names)] of
        [] -> [F || F <- Names, lists:member(F, V)];
        _ -> throw({json_error, bad_value(D, V, Path)})
    end;
j({option, {option, _}} = D, _V, Path) ->
    unsupported(D, Path, nested_option);
j({option, _}, none, _) ->
    null;
j({option, D}, {some, V}, Path) ->
    j(D, V, Path);
j({result, Ok, _}, {ok, V}, Path) ->
    #{<<"ok">> => j_arm(Ok, V, Path ++ [<<"ok">>])};
j({result, _, Err}, {error, V}, Path) ->
    #{<<"error">> => j_arm(Err, V, Path ++ [<<"error">>])};
j(D, V, Path) ->
    case supported(D) of
        true -> throw({json_error, bad_value(D, V, Path)});
        false -> unsupported(D, Path, unsupported_type)
    end.

j_arm(none, _V, _Path) -> null;
j_arm(D, V, Path) -> j(D, V, Path).

in_range_value(D, V, Path) when is_integer(V) ->
    {Min, Max} = range(D),
    case V >= Min andalso V =< Max of
        true -> V;
        false -> throw({json_error, bad_value(D, V, Path)})
    end;
in_range_value(D, V, Path) ->
    throw({json_error, bad_value(D, V, Path)}).

%%% -------------------------------------------------------------- helpers ---

%% Refuse a type with no JSON form before looking at any value, so that an
%% empty list of resources is refused like a full one.
check({option, {option, _}} = D, Path) ->
    unsupported(D, Path, nested_option);
check({option, D}, Path) ->
    check(D, Path);
check({list, D}, Path) ->
    check(D, Path ++ [0]);
check({record, Fields}, Path) when is_list(Fields), Fields =/= [] ->
    _ = [check(D, Path ++ [F]) || {F, D} <- Fields],
    ok;
check({tuple, Ds}, Path) when is_list(Ds), Ds =/= [] ->
    _ = [check(D, Path ++ [I]) || {I, D} <- enumerate(Ds)],
    ok;
check({variant, Cases}, Path) when is_list(Cases), Cases =/= [] ->
    _ = [check(D, Path ++ [<<"val">>]) || {_, D} <- Cases, D =/= none],
    ok;
check({result, Ok, Err}, Path) ->
    _ = [check(D, Path ++ [Arm]) || {Arm, D} <- [{<<"ok">>, Ok}, {<<"error">>, Err}],
                                    D =/= none],
    ok;
check({Tag, Names}, _Path) when (Tag =:= enum orelse Tag =:= flags),
                                is_list(Names), Names =/= [] ->
    ok;
check(D, Path) ->
    case is_atom(D) andalso supported(D) of
        true -> ok;
        false -> unsupported(D, Path, unsupported_type)
    end.

range(u8) -> {0, 16#FF};
range(u16) -> {0, 16#FFFF};
range(u32) -> {0, 16#FFFFFFFF};
range(u64) -> {0, 16#FFFFFFFFFFFFFFFF};
range(s8) -> {-16#80, 16#7F};
range(s16) -> {-16#8000, 16#7FFF};
range(s32) -> {-16#80000000, 16#7FFFFFFF};
range(s64) -> {-16#8000000000000000, 16#7FFFFFFFFFFFFFFF}.

is_option({option, _}) -> true;
is_option(_) -> false.

%% The descriptors that have a JSON form, so that a value which does not fit
%% one of them is a bad value, not an unsupported type.
supported(D) when is_atom(D) ->
    lists:member(D, [bool, u8, u16, u32, u64, s8, s16, s32, s64, f32, f64,
                     char, string]);
supported({Tag, _}) ->
    lists:member(Tag, [list, record, tuple, variant, enum, flags, option]);
supported({result, _, _}) ->
    true;
supported(_) ->
    false.

enumerate(L) ->
    lists:zip(lists:seq(0, length(L) - 1), L).

capture(Fun) ->
    try {ok, Fun()}
    catch throw:{json_error, Error} -> {error, Error}
    end.

-spec bad(desc() | none, term(), list()) -> no_return().
bad(D, V, Path) ->
    throw_error(argument, bad_argument, Path,
                <<"expected ", (expected(D))/binary>>,
                #{expected => D, got => got(V)}).

bad_value(D, V, Path) ->
    error_map(invalid, bad_value, Path,
              <<"the value does not match its type, expected ", (expected(D))/binary>>,
              #{expected => D, got => got(V)}).

-spec unsupported(desc(), list(), nested_option | unsupported_type) -> no_return().
unsupported(D, Path, Kind) ->
    Msg = case Kind of
              nested_option -> <<"an option of an option has no JSON form">>;
              unsupported_type -> <<"this type has no JSON form">>
          end,
    throw_error(invalid, Kind, Path, Msg, #{type => D}).

-spec throw_error(argument | invalid, atom(), list(), binary(), map()) -> no_return().
throw_error(Class, Kind, Path, Msg, Ctx) ->
    throw({json_error, error_map(Class, Kind, Path, Msg, Ctx)}).

error_map(Class, Kind, Path, Msg, Ctx) ->
    #{class => Class, kind => Kind,
      msg => <<Msg/binary, " at ", (pointer(Path))/binary>>,
      ctx => Ctx#{path => Path}}.

%% An RFC 6901 JSON pointer to the value.
pointer([]) ->
    <<"/">>;
pointer(Path) ->
    iolist_to_binary([[$/, segment(S)] || S <- Path]).

segment(I) when is_integer(I) ->
    integer_to_binary(I);
segment(B) when is_binary(B) ->
    binary:replace(binary:replace(B, <<"~">>, <<"~0">>, [global]),
                   <<"/">>, <<"~1">>, [global]);
segment(Other) ->
    iolist_to_binary(io_lib:format("~p", [Other])).

got(V) when is_number(V); is_boolean(V); V =:= null; V =:= missing -> V;
got(V) when is_binary(V) -> string;
got(V) when is_list(V) -> array;
got(V) when is_map(V) -> object;
got(_) -> other.

expected(D) when D =:= u8; D =:= u16; D =:= u32; D =:= u64;
                 D =:= s8; D =:= s16; D =:= s32; D =:= s64 ->
    {Min, Max} = range(D),
    iolist_to_binary(["an integer from ", integer_to_binary(Min), " to ",
                      integer_to_binary(Max)]);
expected(f32) -> <<"a number that fits a 32-bit float">>;
expected(f64) -> <<"a number">>;
expected(bool) -> <<"true or false">>;
expected(char) -> <<"a string of one character">>;
expected(string) -> <<"a string">>;
expected({list, u8}) -> <<"a base64 string">>;
expected({list, _}) -> <<"an array">>;
expected({record, _}) -> <<"an object">>;
expected({tuple, Ds}) ->
    <<"an array of ", (integer_to_binary(length(Ds)))/binary, " items">>;
expected({variant, Cases}) ->
    <<"an object whose tag is one of: ", (names([N || {N, _} <- Cases]))/binary>>;
expected({enum, Names}) -> <<"one of: ", (names(Names))/binary>>;
expected({flags, Names}) -> <<"an array of distinct names from: ", (names(Names))/binary>>;
expected({option, D}) -> <<"null or ", (expected(D))/binary>>;
expected({result, _, _}) -> <<"an object with one key, ok or error">>;
expected(none) -> <<"null">>;
expected(_) -> <<"a value of a type with no JSON form">>.

names(Names) ->
    iolist_to_binary(lists:join(<<", ">>, Names)).
