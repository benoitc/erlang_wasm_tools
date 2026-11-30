-module(wasm_tools_host).
-moduledoc """
Host interfaces: the functions your application gives a component.

A component may import an interface of its own, such as `example:app/kv`, and
expect the application to implement it. You give one handler per interface
when you load the component:

```erlang
{ok, App} = wasm_tools:load({file, "app.wasm"},
                            #{host => #{<<"example:app/kv">> => my_kv_host}}).
```

A handler is a module with this behaviour, or a fun of the same arity:

```erlang
-module(my_kv_host).
-behaviour(wasm_tools_host).
-export([handle/3]).

handle(<<"get">>, [Key], #{context := #{tenant := T}}) -> my_store:get(T, Key);
handle(<<"put">>, [Key, Value], #{context := #{tenant := T}}) -> my_store:put(T, Key, Value).
```

- `Func` is the function's WIT name, a binary; nothing a guest names becomes
  an atom. `Args` are native values, in parameter order, and the return value
  is the native value of the function's result (erlang_wasm checks it, and a
  value that does not fit its type traps the call).
- The types come from the component's own import declaration: you write no
  descriptor.
- `Ctx` holds `context`, the `context` option of the call, `tool`, the tool
  called, `interface`, and `deadline`, the call's deadline in
  `erlang:monotonic_time(millisecond)`, or `infinity`.
- A handler runs in the call's runner process, so it stops with the call. Work
  it hands to other processes is its own to stop.
- An exception in a handler traps the call (`#{class := trap, kind :=
  host_error}`).
- An interface is named as the component imports it, with or without its
  version. Only the interfaces you name are given; a component that imports
  another one does not load.
""".

-export([check/1, provides/3, imports/3, host_key/1]).

-export_type([handler/0, host/0]).

-type handler() :: module() | fun((binary(), [term()], map()) -> term()).
-type host() :: #{binary() => handler()}.

-callback handle(Func :: binary(), Args :: [term()], Ctx :: map()) -> term().

-doc false.
%% Check the `host` option of a load: interface names and handlers.
-spec check(term()) -> {ok, host()} | {error, map()}.
check(Host) when is_map(Host) ->
    try
        {ok, maps:from_list([{key(I), handler(I, H)} || {I, H} <- maps:to_list(Host)])}
    catch
        throw:{host_error, E} -> {error, E}
    end;
check(Other) ->
    {error, err(<<"host is a map from interface name to handler">>, #{got => Other})}.

key(Iface) when is_binary(Iface), Iface =/= <<>> ->
    host_key(Iface);
key(Iface) ->
    throw({host_error, err(<<"an interface name is a binary">>, #{interface => Iface})}).

handler(_Iface, Fun) when is_function(Fun, 3) ->
    Fun;
handler(Iface, Mod) when is_atom(Mod) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, handle, 3) of
        true -> Mod;
        false -> throw({host_error, err(<<"a handler module exports handle/3">>,
                                        #{interface => Iface, handler => Mod})})
    end;
handler(Iface, Other) ->
    throw({host_error, err(<<"a handler is a module or a fun of arity 3">>,
                           #{interface => Iface, handler => Other})}).

-doc false.
-spec provides(host(), binary(), binary()) -> boolean().
provides(Host, Key, _Func) ->
    maps:is_key(Key, Host).

-doc false.
%% The import map of one call: every function the component imports from an
%% interface of `Host', wrapped with the type the component declares for it.
-spec imports(host(), [map()], map()) -> map().
imports(Host, ImportDescs, Ctx) ->
    maps:from_list(
      [{{Key, F}, wasm_component:import_fun({[D || {_, D} <- Params], Result},
                                            bind(H, F, Ctx#{interface => Key}))}
       || #{name := Name, funcs := Fs} <- ImportDescs,
          Key <- [host_key(Name)],
          {ok, H} <- [maps:find(Key, Host)],
          #{func := F, params := Params, result := Result} <- Fs]).

-doc false.
%% The key erlang_wasm gives an imported interface: its name without the
%% version, except a WASI 0.3 interface, keyed `Iface@0.3' (erlang_wasm's
%% `docs/components.md', "Supply the imports it needs").
-spec host_key(binary()) -> binary().
host_key(Name) ->
    case binary:split(Name, <<"@">>) of
        [Iface, <<"0.3", _/binary>>] -> <<Iface/binary, "@0.3">>;
        [Iface, _Version] -> Iface;
        [Iface] -> Iface
    end.

bind(Mod, Func, Ctx) when is_atom(Mod) ->
    fun(Args) -> Mod:handle(Func, Args, Ctx) end;
bind(Fun, Func, Ctx) ->
    fun(Args) -> Fun(Func, Args, Ctx) end.

err(Msg, Ctx) ->
    #{class => invalid, kind => bad_host, msg => Msg, ctx => Ctx}.
