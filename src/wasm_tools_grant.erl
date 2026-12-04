-module(wasm_tools_grant).
-moduledoc """
Grants, revokes and the ceiling: how an installed component's capabilities
change while it is loaded, and the most they may ever be.

This module is internal: you reach it through `wasm_tools:grant/3`,
`revoke/3`, `reset/2` and a registry's `ceiling`, and it can change in any
release.

It works on capabilities and limits as you write them at load
(`wasm_tools_policy`), never on a built policy: the registry applies a change
here, builds the new policy from the result, and checks it against the
ceiling before anything is swapped. A change is one term:

| grant | revoke | changes |
| --- | --- | --- |
| `{filesystem, Guest, HostDir, read_only \| read_write}` | `{filesystem, Guest}` | the mount at `Guest` |
| `{env, Name, Value}` | `{env, Name}` | one variable |
| `{config, Key, Value}` | `{config, Key}` | one `wasi:config/store` value |
| `{http, Host}` | `{http, Host}` | one host of the `http` list |
| `{network, Grant}` | `network` | the whole erlang_wasm network grant |
| `{limits, Limits}` | `limits` | the limits, back to `untrusted` on revoke |

The ceiling names what grants may reach, and only that: a key it leaves out
allows nothing of that kind.

| key | value | allows |
| --- | --- | --- |
| `filesystem` | `[Dir \| {Dir, read_only}]` | a mount of a host directory inside one of these, read-only where it says so |
| `env` | `[Name]` | these variables |
| `config` | `[Key]` | these configuration keys |
| `http` | `[Host \| <<"*.domain">>]` | these hosts, or any name under a wildcard |
| `network` | `any` | any erlang_wasm network grant |
| `limits` | a limits map | limits no higher than these; `infinity` only where it says `infinity` |
""".

-export([grant/2, revoke/2, within/3]).

-export_type([grant/0, revoke/0, ceiling/0]).

-type grant() :: {filesystem, binary(), file:filename_all(), read_only | read_write}
               | {env, binary(), binary()}
               | {config, binary(), binary()}
               | {http, binary() | {binary(), inet:port_number()}}
               | {network, map()}
               | {limits, wasm_tools_policy:limits()}.
-type revoke() :: {filesystem, binary()} | {env, binary()} | {config, binary()}
                | {http, binary() | {binary(), inet:port_number()}}
                | network | limits.
-type ceiling() :: #{filesystem => [file:filename_all() | {file:filename_all(), read_only}],
                     env => [binary()], config => [binary()],
                     http => [binary()], network => any,
                     limits => #{atom() => non_neg_integer() | infinity}}.
-type error() :: #{class := invalid, kind := atom(), msg := binary(), ctx := map()}.

-doc """
`{Capabilities, Limits}` with `Grant` applied. A grant of a kind that is
already there replaces it: the mount at the same guest path, the variable or
key of the same name, the same host, the network grant, the limits.
""".
-spec grant(grant() | term(), {map(), wasm_tools_policy:limits()}) ->
          {ok, {map(), wasm_tools_policy:limits()}} | {error, error()}.
grant({filesystem, Guest, Host, Mode}, {Caps, Limits}) when is_binary(Guest) ->
    Mounts = [M || {G, _, _} = M <- maps:get(filesystem, Caps, []), G =/= Guest],
    {ok, {Caps#{filesystem => Mounts ++ [{Guest, Host, Mode}]}, Limits}};
grant({env, Name, Value}, {Caps, Limits}) when is_binary(Name) ->
    {ok, {Caps#{env => (as_map(maps:get(env, Caps, #{})))#{Name => Value}}, Limits}};
grant({config, Key, Value}, {Caps, Limits}) when is_binary(Key) ->
    {ok, {Caps#{config => (as_map(maps:get(config, Caps, #{})))#{Key => Value}}, Limits}};
grant({http, Host}, {Caps, Limits}) ->
    Hosts = maps:get(http, Caps, []),
    {ok, {Caps#{http => (Hosts -- [Host]) ++ [Host]}, Limits}};
grant({network, Grant}, {Caps, Limits}) ->
    {ok, {Caps#{network => Grant}, Limits}};
grant({limits, New}, {Caps, _Limits}) ->
    {ok, {Caps, New}};
grant(Other, _) ->
    {error, err(bad_grant, <<"not a grant">>, #{got => Other})}.

-doc "`{Capabilities, Limits}` without what `Revoke` names; revoking what is not there is not an error.".
-spec revoke(revoke() | term(), {map(), wasm_tools_policy:limits()}) ->
          {ok, {map(), wasm_tools_policy:limits()}} | {error, error()}.
revoke({filesystem, Guest}, {Caps, Limits}) ->
    {ok, {prune(filesystem, [M || {G, _, _} = M <- maps:get(filesystem, Caps, []),
                                  G =/= Guest], Caps), Limits}};
revoke({env, Name}, {Caps, Limits}) ->
    {ok, {prune(env, maps:remove(Name, as_map(maps:get(env, Caps, #{}))), Caps), Limits}};
revoke({config, Key}, {Caps, Limits}) ->
    {ok, {prune(config, maps:remove(Key, as_map(maps:get(config, Caps, #{}))), Caps),
          Limits}};
revoke({http, Host}, {Caps, Limits}) ->
    {ok, {prune(http, maps:get(http, Caps, []) -- [Host], Caps), Limits}};
revoke(network, {Caps, Limits}) ->
    {ok, {maps:remove(network, Caps), Limits}};
revoke(limits, {Caps, _Limits}) ->
    {ok, {Caps, untrusted}};
revoke(Other, _) ->
    {error, err(bad_grant, <<"not something a component can be refused">>, #{got => Other})}.

-doc """
Whether capabilities and limits stay within a ceiling. `undefined`, no
ceiling, allows everything: the Erlang API is trusted, and a ceiling is for
grants that come from elsewhere, such as an MCP client.
""".
-spec within(map(), wasm_tools_policy:limits(), ceiling() | undefined) ->
          ok | {error, error()}.
within(_Caps, _Limits, undefined) ->
    ok;
within(Caps, Limits, Ceiling) when is_map(Ceiling) ->
    Checks = [fun() -> mounts(maps:get(filesystem, Caps, []),
                              maps:get(filesystem, Ceiling, [])) end,
              fun() -> names(env, maps:keys(as_map(maps:get(env, Caps, #{}))),
                             maps:get(env, Ceiling, [])) end,
              fun() -> names(config, maps:keys(as_map(maps:get(config, Caps, #{}))),
                             maps:get(config, Ceiling, [])) end,
              fun() -> hosts(maps:get(http, Caps, []), maps:get(http, Ceiling, [])) end,
              fun() -> network(maps:is_key(network, Caps), maps:get(network, Ceiling, none)) end,
              fun() -> limits(Limits, maps:get(limits, Ceiling, undefined)) end],
    first_error(Checks).

%%% ---------------------------------------------------------------- checks ---

first_error([]) -> ok;
first_error([Check | Rest]) ->
    case Check() of
        ok -> first_error(Rest);
        {error, _} = E -> E
    end.

mounts([], _Allowed) -> ok;
mounts([{_Guest, Host, Mode} | Rest], Allowed) ->
    case lists:any(fun(A) -> mount_allowed(Host, Mode, A) end, Allowed) of
        true -> mounts(Rest, Allowed);
        false -> beyond(filesystem, #{host => Host, mode => Mode})
    end;
mounts([Other | _], _Allowed) ->
    beyond(filesystem, #{mount => Other}).

mount_allowed(Host, Mode, {Dir, read_only}) ->
    Mode =:= read_only andalso inside(Host, Dir);
mount_allowed(Host, _Mode, Dir) ->
    inside(Host, Dir).

%% Whether `Path' is `Dir' or below it, compared by path segments after
%% making both absolute, so `/srv/data2' is not inside `/srv/data'. A `..'
%% segment would climb out of `Dir' once the file system resolves it, so a
%% path with one is never inside.
inside(Path, Dir) ->
    P = filename:split(filename:absname(Path)),
    D = filename:split(filename:absname(Dir)),
    not lists:member("..", P) andalso not lists:member(<<"..">>, P)
        andalso lists:prefix(D, P).

names(_Kind, [], _Allowed) -> ok;
names(Kind, [Name | Rest], Allowed) ->
    case lists:member(Name, Allowed) of
        true -> names(Kind, Rest, Allowed);
        false -> beyond(Kind, #{name => Name})
    end.

hosts([], _Allowed) -> ok;
hosts([Entry | Rest], Allowed) ->
    Host = case Entry of {H, _Port} -> H; H -> H end,
    case is_binary(Host) andalso
         lists:any(fun(A) -> host_allowed(string:lowercase(Host), string:lowercase(A)) end,
                   Allowed) of
        true -> hosts(Rest, Allowed);
        false -> beyond(http, #{host => Entry})
    end.

%% A host is allowed by the same name, or by a wildcard it falls under; a
%% wildcard asked for is allowed only by a wildcard at least as wide.
host_allowed(Host, Host) -> true;
host_allowed(<<"*.", Sub/binary>>, <<"*.", Domain/binary>>) ->
    under(Sub, Domain);
host_allowed(<<"*.", _/binary>>, _Allowed) -> false;
host_allowed(Host, <<"*.", Domain/binary>>) ->
    under(Host, Domain) andalso Host =/= Domain;
host_allowed(_Host, _Allowed) -> false.

under(Name, Domain) ->
    Name =:= Domain orelse
        binary:longest_common_suffix([Name, <<".", Domain/binary>>])
            =:= byte_size(Domain) + 1.

network(false, _Allowed) -> ok;
network(true, any) -> ok;
network(true, _Allowed) -> beyond(network, #{}).

limits(_Limits, undefined) -> ok;
limits(untrusted, Max) -> over(wasm_limits:untrusted(), Max);
limits(trusted, Max) -> over(wasm_limits:trusted(), Max);
%% A map is merged over `untrusted' when a policy is built, so the keys it
%% leaves out count at their untrusted value.
limits(Limits, Max) when is_map(Limits), is_map(Max) ->
    over(maps:merge(wasm_limits:untrusted(), Limits), Max);
limits(Other, _Max) ->
    {error, err(bad_grant, <<"limits are untrusted, trusted or a map">>, #{got => Other})}.

over(Limits, Max) ->
    Over = [K || {K, V} <- maps:to_list(Limits), maps:is_key(K, Max),
                 not at_most(V, maps:get(K, Max))],
    case Over of
        [] -> ok;
        [K | _] -> beyond(limits, #{limit => K, asked => maps:get(K, Limits),
                                    ceiling => maps:get(K, Max)})
    end.

at_most(_V, infinity) -> true;
at_most(infinity, _Max) -> false;
at_most(V, Max) when is_integer(V), is_integer(Max) -> V =< Max;
at_most(_V, _Max) -> false.

beyond(Kind, Ctx) ->
    {error, err(beyond_ceiling, <<"the registry's ceiling does not allow this">>,
                Ctx#{capability => Kind})}.

%%% --------------------------------------------------------------- helpers ---

as_map(M) when is_map(M) -> M;
as_map(L) when is_list(L) -> maps:from_list(L).

%% A capability left empty is dropped, so a revoked component's policy reads
%% as if it had never been granted that kind.
prune(Kind, Empty, Caps) when Empty =:= []; Empty =:= #{} -> maps:remove(Kind, Caps);
prune(Kind, Value, Caps) -> Caps#{Kind => Value}.

err(Kind, Msg, Ctx) ->
    #{class => invalid, kind => Kind, msg => Msg, ctx => Ctx}.
