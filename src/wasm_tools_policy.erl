-module(wasm_tools_policy).
-moduledoc """
Capabilities and limits: what a component may reach, and how much it may use.

You give them when you load a component. This module checks them once, then
turns them into what erlang_wasm takes at each call: the WASI 0.2 imports
(`wasi_preview2:command/1`), the instance limits (`wasm_component:instantiate/3`),
and the deadline and heap bound the runner process enforces.

Nothing is granted unless you name it:

| capability | value | the guest gets |
| --- | --- | --- |
| `filesystem` | `[{GuestPath, HostDir, read_only \| read_write}]` | those directories as WASI preopens, and nothing else |
| `env` | `[{Name, Value}]` or `#{Name => Value}`, binaries | exactly those variables, never the node's |
| `network` | an erlang_wasm network grant (`wasi_net`) | wasi:sockets and wasi:http to the addresses and ports it names |
| `http` | `[Host]`, names | refused for now: granting by host name needs erlang_wasm's separate HTTP grant |

Clocks and random numbers are always available: erlang_wasm gives them to every
WASI 0.2 component and has no switch for them. Standard output and error are
discarded.

Limits use erlang_wasm's names (`fuel`, `timeout`, `max_depth`,
`max_memory_pages`, `max_host_calls`, `max_heap_words`). `untrusted` (the
default) and `trusted` are erlang_wasm's presets (`wasm_limits:untrusted/0`,
`trusted/0`: no fuel ceiling, no timeout, no memory bound); a map is merged over
`untrusted`. A `timeout` of `infinity` needs
the `trusted` preset. At a call, limits can only be lowered (`clamp/2`).
""".

-export([new/2, wasi_imports/1, instance_opts/1, limits/1, timeout/1,
         heap_words/1, clamp/2, open_world/1]).

-export_type([policy/0, capabilities/0, limits/0]).

-type capabilities() :: #{filesystem => [{binary(), file:filename_all(),
                                          read_only | read_write}],
                          env => [{binary(), binary()}] | #{binary() => binary()},
                          network => map(),
                          http => [binary()]}.

-type limits() :: untrusted | trusted | #{atom() => term()}.

-opaque policy() :: #{wasi := map(), limits := map(), trusted := boolean(),
                      open_world := boolean()}.

-type error() :: #{class := invalid, kind := atom(), msg := binary(), ctx := map()}.

%% The limits erlang_wasm applies to an instance; `timeout' and
%% `max_heap_words' are the runner's.
-define(INSTANCE_LIMITS, [fuel, max_depth, max_memory_pages, max_host_calls]).
-define(LIMIT_KEYS, [timeout, max_heap_words | ?INSTANCE_LIMITS]).

%%% ---------------------------------------------------------------- build ---

-doc """
Check capabilities and limits, once, at load.

Anything can be passed, as they may come from configuration: what does not
have the shapes `capabilities()` and `limits()` describe is an error value.
""".
-spec new(capabilities() | term(), limits() | term()) ->
          {ok, policy()} | {error, error()}.
new(Caps, Limits) when is_map(Caps) ->
    try
        {Trusted, L} = limits_of(Limits),
        Wasi = wasi_opts(Caps),
        {ok, #{wasi => Wasi, limits => L, trusted => Trusted,
               open_world => maps:is_key(network, Wasi)}}
    catch
        throw:{policy_error, E} -> {error, E}
    end;
new(Caps, _Limits) ->
    {error, err(bad_capability, <<"capabilities must be a map">>, #{got => Caps})}.

wasi_opts(Caps) ->
    case maps:keys(Caps) -- [filesystem, env, network, http] of
        [] -> ok;
        [K | _] -> fail(bad_capability, <<"no such capability">>, #{capability => K})
    end,
    case maps:find(http, Caps) of
        {ok, _} ->
            fail(unsupported_capability,
                 <<"granting HTTP by host name needs erlang_wasm's HTTP grant, "
                   "not released yet; grant addresses with network">>,
                 #{capability => http});
        error ->
            ok
    end,
    Fs = mounts(maps:get(filesystem, Caps, [])),
    Env = env(maps:get(env, Caps, [])),
    Net = case maps:find(network, Caps) of
              {ok, Grant} -> #{network => network(Grant)};
              error -> #{}
          end,
    Net#{preopens => Fs, env => Env}.

mounts(Mounts) when is_list(Mounts) ->
    Checked = [mount(M) || M <- Mounts],
    Names = [N || {N, _, _} <- Checked],
    case Names -- lists:usort(Names) of
        [] -> Checked;
        [Dup | _] -> fail(bad_capability, <<"a guest path is mounted twice">>,
                          #{capability => filesystem, guest_path => Dup})
    end;
mounts(Other) ->
    fail(bad_capability, <<"filesystem must be a list of mounts">>,
         #{capability => filesystem, got => Other}).

mount({Guest, Host, Mode} = M) when is_binary(Guest), Guest =/= <<>>,
                                    (Mode =:= read_only orelse Mode =:= read_write) ->
    case filelib:is_dir(Host) of
        true -> {Guest, Host, Mode =:= read_write};
        false -> fail(bad_capability, <<"the host directory does not exist">>,
                      #{capability => filesystem, mount => M})
    end;
mount(M) ->
    fail(bad_capability,
         <<"a mount is {GuestPath, HostDir, read_only | read_write}">>,
         #{capability => filesystem, mount => M}).

env(Env) when is_map(Env) ->
    env(lists:sort(maps:to_list(Env)));
env(Env) when is_list(Env) ->
    Checked = [var(V) || V <- Env],
    Names = [N || {N, _} <- Checked],
    case Names -- lists:usort(Names) of
        [] -> Checked;
        [Dup | _] -> fail(bad_capability, <<"a variable is given twice">>,
                          #{capability => env, name => Dup})
    end;
env(Other) ->
    fail(bad_capability, <<"env must be a list or a map of binaries">>,
         #{capability => env, got => Other}).

var({Name, Value} = V) when is_binary(Name), Name =/= <<>>, is_binary(Value) ->
    case binary:match(Name, <<"=">>) of
        nomatch -> V;
        _ -> fail(bad_capability, <<"a variable name cannot hold '='">>,
                  #{capability => env, name => Name})
    end;
var(V) ->
    fail(bad_capability, <<"a variable is {Name, Value}, both binaries">>,
         #{capability => env, got => V}).

%% erlang_wasm reads the grant when it builds the imports, and raises on one it
%% cannot read; building them here once turns that into a value at load.
network(Grant) when is_map(Grant) ->
    try wasi_preview2:command(#{network => Grant}) of
        _ -> Grant
    catch
        error:{bad_net_grant, Why} ->
            fail(bad_capability, <<"the network grant cannot be read">>,
                 #{capability => network, reason => Why})
    end;
network(Other) ->
    fail(bad_capability, <<"network must be an erlang_wasm network grant (a map)">>,
         #{capability => network, got => Other}).

limits_of(untrusted) ->
    {false, wasm_limits:untrusted()};
limits_of(trusted) ->
    {true, wasm_limits:trusted()};
limits_of(Map) when is_map(Map) ->
    case maps:keys(Map) -- ?LIMIT_KEYS of
        [] -> ok;
        [K | _] -> fail(bad_limit, <<"no such limit">>, #{limit => K})
    end,
    case wasm_limits:validate(Map) of
        ok -> ok;
        {error, {invalid_limits, Keys}} ->
            fail(bad_limit, <<"a limit has a value it cannot have">>, #{limits => Keys})
    end,
    case maps:get(timeout, Map, 1000) of
        infinity -> fail(bad_limit, <<"a timeout of infinity needs the trusted limits">>,
                         #{limit => timeout});
        _ -> ok
    end,
    {false, maps:merge(wasm_limits:untrusted(), Map)};
limits_of(Other) ->
    fail(bad_limit, <<"limits are untrusted, trusted or a map">>, #{got => Other}).

%%% ---------------------------------------------------------------- use ---

-doc """
The WASI 0.2 imports for one call, built in the process that will own the
instance.
""".
-spec wasi_imports(policy()) -> map().
wasi_imports(#{wasi := Opts}) ->
    wasi_preview2:command(Opts).

-doc "The options for `wasm_component:instantiate/3`: the instance limits.".
-spec instance_opts(policy()) -> map().
instance_opts(#{limits := L}) ->
    maps:put(resource_closer, fun wasi_preview2:close_resource/1,
             maps:with(?INSTANCE_LIMITS, L)).

-doc "Every limit, the instance's and the runner's.".
-spec limits(policy()) -> map().
limits(#{limits := L}) -> L.

-doc "The deadline of a call, in milliseconds.".
-spec timeout(policy()) -> timeout().
timeout(#{limits := L}) -> maps:get(timeout, L).

-doc "The heap bound of the runner process, in words.".
-spec heap_words(policy()) -> pos_integer() | infinity.
heap_words(#{limits := L}) -> maps:get(max_heap_words, L, infinity).

-doc """
The policy for one call, with the limits it asks for: each the smaller of the
two, so a call can lower a limit and never raise one.
""".
-spec clamp(policy(), map()) -> {ok, policy()} | {error, error()}.
clamp(Policy, Call) when map_size(Call) =:= 0 ->
    {ok, Policy};
clamp(#{limits := L} = Policy, Call) when is_map(Call) ->
    case maps:keys(Call) -- ?LIMIT_KEYS of
        [] ->
            case wasm_limits:validate(Call) of
                ok ->
                    Lowered = maps:map(fun(K, V) -> lower(V, maps:get(K, L, infinity)) end,
                                       Call),
                    {ok, Policy#{limits := maps:merge(L, Lowered)}};
                {error, {invalid_limits, Keys}} ->
                    {error, err(bad_limit, <<"a limit has a value it cannot have">>,
                                  #{limits => Keys})}
            end;
        [K | _] ->
            {error, err(bad_limit, <<"no such limit">>, #{limit => K})}
    end;
clamp(_Policy, Call) ->
    {error, err(bad_limit, <<"call limits must be a map">>, #{got => Call})}.

lower(infinity, B) -> B;
lower(A, infinity) -> A;
lower(A, B) -> min(A, B).

-doc "Whether the component may reach the network, for MCP's `openWorldHint`.".
-spec open_world(policy()) -> boolean().
open_world(#{open_world := O}) -> O.

%%% -------------------------------------------------------------- errors ---

-spec fail(atom(), binary(), map()) -> no_return().
fail(Kind, Msg, Ctx) ->
    throw({policy_error, err(Kind, Msg, Ctx)}).

err(Kind, Msg, Ctx) ->
    #{class => invalid, kind => Kind, msg => Msg, ctx => Ctx}.
