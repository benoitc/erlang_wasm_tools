-module(wasm_tools_policy).
-moduledoc """
Capabilities and limits: what a component may reach, and how much it may use.

This module is internal: you reach it through `wasm_tools`, and it can change
in any release. The README lists the supported API.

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
| `http` | `[Host \| {Host, Port}]` | outbound wasi:http to those hosts, and no sockets and no name lookups |
| `config` | `[{Key, Value}]` or `#{Key => Value}`, UTF-8 binaries | `wasi:config/store` answering those values, and absent for any other key |

Without `config`, a component that imports `wasi:config/store` does not load:
`load/2` refuses it with `kind := missing_import`.

An `http` host is a name (`<<"api.example.com">>`), a wildcard for its
subdomains (`<<"*.example.org">>`, which does not match `example.org`
itself), or a literal address (`<<"127.0.0.1">>`). Without a port it is
reachable on its scheme's default port, 80 or 443. A name that resolves to a
loopback, private, link-local, metadata or other non-public address is
refused; only a literal address you list reaches such an address. erlang_wasm
resolves the name once and connects to the address it checked, and does not
follow redirects: a request to a new location is checked again. `authorize/2`
says what a policy decides for a request; `wasm_tools:authorize/2` asks it for a
loaded component.

Without `network`, the wasi:sockets interfaces are still given, under a grant
that refuses everything: no address, no name lookup, and no TCP or UDP socket
can even be created. A component built with a toolchain that links sockets by
default (CPython's, for one) then loads without being given any network, as
erlang_wasm already does for the filesystem and HTTP.

Clocks and random numbers are always available: erlang_wasm gives them to every
WASI 0.2 component and has no switch for them. Standard output and error are
discarded.

Limits use erlang_wasm's names (`fuel`, `timeout`, `max_depth`,
`max_memory_pages`, `max_host_calls`, `max_heap_words`). `untrusted` (the
default) and `trusted` are erlang_wasm's presets (`wasm_limits:untrusted/0`,
`trusted/0`: no fuel ceiling, no timeout, no memory bound); a map is merged over
`untrusted`. A `timeout` of `infinity` needs
the `trusted` preset. At a call, limits can only be lowered (`clamp/2`).

One limit is wasm_tools' own: `min_heap_words`, the heap a call's process
starts with, 32768 words (256 KiB) by default. A fresh process that
instantiates a component otherwise grows its heap step by step, and that
growth is much of the cost of a call: with the default a small call is about
a fifth faster, and calls per second rise too. 32768 rather than 16384 keeps a
call that passes a small record from collecting once (`data_transform`, about
a third faster). A component that passes large
records gains more from a larger floor (65536 words made one 30% faster
again), at the price of memory each running call holds, which lowers
throughput under many concurrent calls. `docs/benchmarks.md` has the numbers;
`0` turns the floor off.
""".

-export([new/2, wasi_imports/1, wasi_imports/2, instance_opts/1, limits/1, timeout/1,
         snapshot_key/1, host_remake/1,
         heap_words/1, min_heap_words/1, clamp/2, open_world/1, authorize/2]).

-export_type([policy/0, capabilities/0, limits/0]).

-type capabilities() :: #{filesystem => [{binary(), file:filename_all(),
                                          read_only | read_write}],
                          env => [{binary(), binary()}] | #{binary() => binary()},
                          network => map(),
                          http => [binary() | {binary(), inet:port_number()}],
                          config => [{binary(), binary()}] | #{binary() => binary()}}.

-type limits() :: untrusted | trusted | #{atom() => term()}.

-opaque policy() :: #{wasi := map(), limits := map(), trusted := boolean(),
                      open_world := boolean(), http := [rule()]}.

-type rule() :: {name | suffix, binary(), inet:port_number() | default}
              | {ip, inet:ip_address(), inet:port_number() | default}.

-type error() :: #{class := invalid, kind := atom(), msg := binary(), ctx := map()}.

%% The limits erlang_wasm applies to an instance; `timeout' and
%% `max_heap_words' are the runner's.
-define(INSTANCE_LIMITS, [fuel, max_depth, max_memory_pages, max_host_calls]).
-define(LIMIT_KEYS, [timeout, max_heap_words, min_heap_words | ?INSTANCE_LIMITS]).
%% wasm_tools' own: the heap a runner starts with, in words (256 KiB).
-define(MIN_HEAP_WORDS, 32768).
%% The wasi:sockets interfaces, with nothing allowed: they link, and every
%% operation is refused, a socket cannot even be created.
-define(NO_NETWORK, #{connect => [], listen => [], resolve => deny,
                      tcp => false, udp => false}).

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
        {Wasi, Rules} = wasi_opts(Caps),
        {ok, #{wasi => Wasi, limits => L, trusted => Trusted,
               open_world => maps:is_key(network, Caps) orelse Rules =/= [],
               http => Rules}}
    catch
        throw:{policy_error, E} -> {error, E}
    end;
new(Caps, _Limits) ->
    {error, err(bad_capability, <<"capabilities must be a map">>, #{got => Caps})}.

wasi_opts(Caps) ->
    case maps:keys(Caps) -- [filesystem, env, network, http, config] of
        [] -> ok;
        [K | _] -> fail(bad_capability, <<"no such capability">>, #{capability => K})
    end,
    Fs = mounts(maps:get(filesystem, Caps, [])),
    Env = env(maps:get(env, Caps, [])),
    Net = case maps:find(network, Caps) of
              {ok, Grant} -> #{network => network(Grant)};
              error -> #{network => ?NO_NETWORK}
          end,
    {Http, Rules} = case maps:find(http, Caps) of
                        {ok, Hosts} -> http(Hosts);
                        error -> {#{}, []}
                    end,
    %% Without the option erlang_wasm gives no wasi:config/store, so a
    %% component that imports it is refused at load, as before 0.17.
    Config = case maps:find(config, Caps) of
                 {ok, Values} -> #{config => config(Values)};
                 error -> #{}
             end,
    {maps:merge(maps:merge(Net, Config), Http#{preopens => Fs, env => Env}), Rules}.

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

%% erlang_wasm raises on a key or value that is not UTF-8, when it builds the
%% imports; checked here, it is a value at load.
config(Values) when is_map(Values) ->
    config(lists:sort(maps:to_list(Values)));
config(Values) when is_list(Values) ->
    Checked = [entry(E) || E <- Values],
    Keys = [K || {K, _} <- Checked],
    case Keys -- lists:usort(Keys) of
        [] -> maps:from_list(Checked);
        [Dup | _] -> fail(bad_capability, <<"a key is given twice">>,
                          #{capability => config, key => Dup})
    end;
config(Other) ->
    fail(bad_capability, <<"config must be a list or a map of binaries">>,
         #{capability => config, got => Other}).

entry({Key, Value} = E) when is_binary(Key), is_binary(Value) ->
    case utf8(Key) andalso utf8(Value) of
        true -> E;
        false -> fail(bad_capability, <<"a key and its value are UTF-8">>,
                      #{capability => config, key => Key})
    end;
entry(E) ->
    fail(bad_capability, <<"a value is {Key, Value}, both binaries">>,
         #{capability => config, got => E}).

utf8(Bin) ->
    unicode:characters_to_binary(Bin, utf8, utf8) =:= Bin.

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

%% Every public address on every port, for wasi:http alone; the hook narrows
%% it to the hosts and ports named, and refuses non-public addresses.
http(Hosts) when is_list(Hosts), Hosts =/= [] ->
    Rules = [rule(H) || H <- Hosts],
    Opts = #{http => #{connect => [{tcp, <<"0.0.0.0/0">>, any}, {tcp, <<"::/0">>, any}]},
             http_authorize => fun(Request) -> decide(Rules, Request) end},
    try wasi_preview2:command(Opts) of
        _ -> {Opts, Rules}
    catch
        error:Why ->
            fail(bad_capability, <<"the http grant cannot be built">>,
                 #{capability => http, reason => Why})
    end;
http(Other) ->
    fail(bad_capability, <<"http must be a non-empty list of hosts">>,
         #{capability => http, got => Other}).

rule({Host, Port}) when is_binary(Host), is_integer(Port), Port > 0, Port < 65536 ->
    rule(Host, Port);
rule(Host) when is_binary(Host) ->
    rule(Host, default);
rule(Other) ->
    fail(bad_capability, <<"an http host is Host or {Host, Port}, Host a binary">>,
         #{capability => http, got => Other}).

rule(Host, Port) ->
    case parse_ip(Host) of
        {ok, Ip} ->
            {ip, Ip, Port};
        error ->
            case Host of
                <<"*.", Domain/binary>> ->
                    hostname(Domain, Host),
                    {suffix, <<".", (lower(Domain))/binary>>, Port};
                _ ->
                    hostname(Host, Host),
                    {name, lower(Host), Port}
            end
    end.

hostname(Name, Entry) ->
    Label = "[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?",
    case byte_size(Name) =< 253 andalso
         re:run(Name, "^" ++ Label ++ "(\\." ++ Label ++ ")*$", [{capture, none}]) =:= match of
        true -> ok;
        false -> fail(bad_capability, <<"not a host name">>,
                      #{capability => http, host => Entry})
    end.

-doc """
What the `http` capability of `Policy` decides for one request: `Request` is
`#{scheme, host, port}`, as before a name is resolved, or the same with
`address`, as once an address has passed. `deny` for a policy without `http`.
""".
-spec authorize(policy(), map()) -> allow | deny.
authorize(#{http := Rules}, Request) ->
    decide(Rules, Request).

decide([], _Request) ->
    deny;
decide(Rules, #{address := Address, scheme := Scheme, port := Port}) ->
    A = unmap(Address),
    case public(A) of
        true -> allow;
        false -> any([R || {ip, Ip, _} = R <- Rules, Ip =:= A], Scheme, Port)
    end;
decide(Rules, #{host := Host, scheme := Scheme, port := Port}) when is_binary(Host) ->
    H = lower(Host),
    Matching = case parse_ip(H) of
                   {ok, Ip} -> [R || {ip, I, _} = R <- Rules, I =:= Ip];
                   error -> [R || R <- Rules, matches(R, H)]
               end,
    any(Matching, Scheme, Port);
decide(_Rules, _Request) ->
    deny.

matches({name, Name, _}, Host) -> Name =:= Host;
matches({suffix, Suffix, _}, Host) ->
    S = byte_size(Suffix),
    byte_size(Host) > S andalso binary:part(Host, byte_size(Host) - S, S) =:= Suffix;
matches({ip, _, _}, _Host) -> false.

any(Rules, Scheme, Port) ->
    case lists:any(fun({_, _, P}) -> port_ok(P, Scheme, Port) end, Rules) of
        true -> allow;
        false -> deny
    end.

port_ok(default, <<"http">>, 80) -> true;
port_ok(default, <<"https">>, 443) -> true;
port_ok(default, _Scheme, _Port) -> false;
port_ok(Port, _Scheme, Port) -> true;
port_ok(_, _Scheme, _Port) -> false.

parse_ip(Host) ->
    Bare = string:trim(binary_to_list(Host), both, "[]"),
    case inet:parse_strict_address(Bare) of
        {ok, Ip} -> {ok, unmap(Ip)};
        {error, _} -> error
    end.

lower(B) -> string:lowercase(B).

%% An IPv4 address written in IPv6 (::ffff:a.b.c.d) is that IPv4 address.
unmap({0, 0, 0, 0, 0, 16#FFFF, Hi, Lo}) ->
    {Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255};
unmap(Ip) ->
    Ip.

%% Whether an address is on the public internet: not loopback, private,
%% shared, link-local (cloud metadata lives there), documentation, multicast
%% or otherwise reserved.
public({0, _, _, _}) -> false;
public({10, _, _, _}) -> false;
public({100, B, _, _}) when B >= 64, B =< 127 -> false;
public({127, _, _, _}) -> false;
public({169, 254, _, _}) -> false;
public({172, B, _, _}) when B >= 16, B =< 31 -> false;
public({192, 0, 0, _}) -> false;
public({192, 0, 2, _}) -> false;
public({192, 168, _, _}) -> false;
public({198, B, _, _}) when B =:= 18; B =:= 19 -> false;
public({198, 51, 100, _}) -> false;
public({203, 0, 113, _}) -> false;
public({A, _, _, _}) when A >= 224 -> false;
public({_, _, _, _}) -> true;
public({0, 0, 0, 0, 0, 0, 0, _}) -> false;
public({16#64, 16#FF9B, _, _, _, _, _, _}) -> false;
public({16#100, 0, 0, 0, _, _, _, _}) -> false;
public({16#2001, 16#DB8, _, _, _, _, _, _}) -> false;
public({A, _, _, _, _, _, _, _}) when A band 16#FE00 =:= 16#FC00 -> false;
public({A, _, _, _, _, _, _, _}) when A band 16#FFC0 =:= 16#FE80 -> false;
public({A, _, _, _, _, _, _, _}) when A band 16#FF00 =:= 16#FF00 -> false;
public({_, _, _, _, _, _, _, _}) -> true.

limits_of(untrusted) ->
    {false, with_floor(wasm_limits:untrusted())};
limits_of(trusted) ->
    {true, with_floor(wasm_limits:trusted())};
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
    case floor_ok(Map) of
        true -> ok;
        false -> fail(bad_limit, <<"min_heap_words is a non-negative integer">>,
                      #{limits => [min_heap_words]})
    end,
    case maps:get(timeout, Map, 1000) of
        infinity -> fail(bad_limit, <<"a timeout of infinity needs the trusted limits">>,
                         #{limit => timeout});
        _ -> ok
    end,
    {false, maps:merge(with_floor(wasm_limits:untrusted()), Map)};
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

-doc """
The WASI 0.2 imports for one call, as `wasi_imports/1`, with `OnDeny` called
with each wasi:http request the policy refuses: `#{scheme, host, port}`, with
`address` when the refusal is of the address a name resolved to. Without
`http` and `network`, every request is refused, and each is reported. With
`network` alone, its grant decides wasi:http and its refusals are not seen
here. `undefined` reports nothing.
""".
-spec wasi_imports(policy(), fun((map()) -> term()) | undefined) -> map().
wasi_imports(#{wasi := Opts}, undefined) ->
    wasi_preview2:command(Opts);
wasi_imports(#{wasi := Opts, http := [_ | _] = Rules}, OnDeny) ->
    wasi_preview2:command(Opts#{http_authorize => reporting(Rules, OnDeny)});
wasi_imports(#{wasi := Opts, open_world := false}, OnDeny) ->
    wasi_preview2:command(Opts#{http_authorize => reporting([], OnDeny)});
wasi_imports(#{wasi := Opts}, _OnDeny) ->
    wasi_preview2:command(Opts).

%% `decide/2', telling `OnDeny' what it refuses. With no rules it refuses
%% everything, as the grant without `http' and `network' already does.
reporting(Rules, OnDeny) ->
    fun(Request) ->
            case decide(Rules, Request) of
                allow -> allow;
                deny -> OnDeny(Request), deny
            end
    end.

-doc "The options for `wasm_component:instantiate/3`: the instance limits.".
-spec instance_opts(policy()) -> map().
instance_opts(#{limits := L}) ->
    maps:put(resource_closer, fun wasi_preview2:close_resource/1,
             maps:with(?INSTANCE_LIMITS, L)).

-doc """
What an image of a component captured under this policy depends on: its WASI
options, hashed. An image restores only under a policy with the same key, so a
grant that changes them needs a new capture.
""".
-spec snapshot_key(policy()) -> binary().
snapshot_key(#{wasi := Opts}) ->
    crypto:hash(sha256, term_to_binary(Opts, [deterministic])).

-doc """
The `host_remake` of a restore under this policy: it opens again, for the new
instance, the standard streams and directories the guest took while it was
captured.
""".
-spec host_remake(policy()) -> fun((term()) -> {ok, atom(), term()} | {error, atom()}).
host_remake(#{wasi := Opts}) ->
    wasi_preview2:host_remake(Opts).

-doc "Every limit, the instance's and the runner's.".
-spec limits(policy()) -> map().
limits(#{limits := L}) -> L.

-doc "The deadline of a call, in milliseconds.".
-spec timeout(policy()) -> timeout().
timeout(#{limits := L}) -> maps:get(timeout, L).

-doc "The heap bound of the runner process, in words.".
-spec heap_words(policy()) -> pos_integer() | infinity.
heap_words(#{limits := L}) -> maps:get(max_heap_words, L, infinity).

-doc "The heap the runner process starts with, in words; never above its bound.".
-spec min_heap_words(policy()) -> non_neg_integer().
min_heap_words(#{limits := L}) ->
    Floor = maps:get(min_heap_words, L, 0),
    case maps:get(max_heap_words, L, infinity) of
        infinity -> Floor;
        Max -> min(Floor, Max)
    end.

with_floor(Limits) ->
    Limits#{min_heap_words => ?MIN_HEAP_WORDS}.

floor_ok(#{min_heap_words := W}) -> is_integer(W) andalso W >= 0;
floor_ok(_) -> true.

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
            case wasm_limits:validate(Call) =:= ok andalso floor_ok(Call) of
                true ->
                    Lowered = maps:map(fun(K, V) -> lower(V, maps:get(K, L, infinity)) end,
                                       Call),
                    {ok, Policy#{limits := maps:merge(L, Lowered)}};
                false ->
                    {error, err(bad_limit, <<"a limit has a value it cannot have">>,
                                #{limits => maps:keys(Call)})}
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
