-module(example_custom_host).
-moduledoc """
A component that uses a key-value store your application provides, per tenant.

This module is the host interface: it implements `example:app/kv` with an ETS
table, and reads the tenant from the call's context. The component only sees
`get` and `put`.

    rebar3 as test shell
    1> example_custom_host:run().
""".
-behaviour(wasm_tools_host).
-export([run/0, handle/3]).

-define(PATH, "test/fixtures/component/custom_host.component.wasm").

run() ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    _ = ets:new(?MODULE, [named_table, public]),
    true = ets:insert(?MODULE, {{<<"acme">>, <<"plan">>}, <<"gold">>}),
    {ok, App} = wasm_tools:load({file, ?PATH}, #{host => #{<<"example:app/kv">> => ?MODULE}}),
    Acme = #{context => #{tenant => <<"acme">>}},
    Globex = #{context => #{tenant => <<"globex">>}},
    {ok, First} = wasm_tools:call(App, <<"run">>, #{<<"key">> => <<"plan">>}, Acme),
    {ok, Again} = wasm_tools:call(App, <<"run">>, #{<<"key">> => <<"plan">>}, Acme),
    {ok, Other} = wasm_tools:call(App, <<"run">>, #{<<"key">> => <<"plan">>}, Globex),
    io:format("acme: ~s, then ~s; globex: ~s~n", [First, Again, Other]),
    ok = wasm_tools:unload(App),
    true = ets:delete(?MODULE),
    ok.

%% The host interface: `Func' is the WIT name, `Args' the native values.
handle(<<"get">>, [Key], #{context := #{tenant := Tenant}}) ->
    case ets:lookup(?MODULE, {Tenant, Key}) of
        [{_, Value}] -> {some, Value};
        [] -> none
    end;
handle(<<"put">>, [Key, Value], #{context := #{tenant := Tenant}}) ->
    true = ets:insert(?MODULE, {{Tenant, Key}, Value}),
    undefined.
