-module(wasm_tools_manage).
-moduledoc """
The MCP management tools: Wassette's built-in tools, served from a registry.

This module is internal: you reach it through
`wasm_tools_mcp:register_management/2`, and it can change in any release.

An MCP client that knows Wassette finds the same twelve tools, with the same
names and input schemas, and gets the same JSON text back. What differs is what
they may do, which the host decides when it registers them:

| tool | does | bounded by |
| --- | --- | --- |
| `load-component` | installs the component at `path`, replacing one with the same id, and exposes its tools | `sources` |
| `unload-component` | uninstalls a component and takes its tools out of MCP | |
| `list-components` | the installed components, with their tools' schemas | |
| `search-components` | the host's `catalog`, ranked as Wassette ranks its own | |
| `get-policy` | where a component came from, and what it may reach | |
| `grant-storage-permission` | mounts `fs://Dir` at the same path, read-only or read/write | the ceiling's `filesystem` |
| `grant-network-permission` | adds a host to the component's `http` list | the ceiling's `http` |
| `grant-environment-variable-permission` | sets a variable, its value from the host's `env` fun | the ceiling's `env` |
| `revoke-storage-permission`, `revoke-network-permission`, `revoke-environment-variable-permission` | take one of those back | |
| `reset-permission` | no capability and the `untrusted` limits | |

- **Paths.** `load-component` takes `file:///abs/path.wasm`, `oci://Ref` or
  `https://URL`. The path must match one of the `sources` patterns, and has no
  `..` segment, `%` or `\\`. An OCI reference or a URL needs the registry's
  fetcher.
- **Secrets.** A variable's value comes from the host, never from the client,
  and `get-policy` gives variable and configuration names, never values.
- **Errors** are tool errors (`isError: true`) whose text is JSON:
  `{"status": "error", "kind": ..., "message": ...}`.
- **Tools of loaded components** are exposed in the management tools' scope
  by `load-component`. Components that come back from the store when the
  registry starts are exposed as any tool, with `wasm_tools_mcp:register/2`.
""".

-export([names/1, check_opts/1, register_owned/3, handle/2]).

-define(TOOLS, [<<"load-component">>, <<"unload-component">>, <<"list-components">>,
                <<"search-components">>, <<"get-policy">>,
                <<"grant-storage-permission">>, <<"grant-network-permission">>,
                <<"grant-environment-variable-permission">>,
                <<"revoke-storage-permission">>, <<"revoke-network-permission">>,
                <<"revoke-environment-variable-permission">>, <<"reset-permission">>]).
-define(TIMEOUT, 120000).

-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

%%% ------------------------------------------------------------- register ---

-doc false.
-spec names(all | [binary()]) -> {ok, [binary()]} | {error, error()}.
names(all) ->
    {ok, ?TOOLS};
names(Names) when is_list(Names), Names =/= [] ->
    case [N || N <- Names, not lists:member(N, ?TOOLS)] of
        [] -> {ok, lists:usort(Names)};
        Unknown -> {error, err(invalid, bad_option, <<"not a management tool">>,
                               #{names => Unknown})}
    end;
names(Other) ->
    {error, err(invalid, bad_option, <<"tools is all or a list of management tools">>,
                #{got => Other})}.

-doc false.
%% The registration options, checked once so a call never meets a bad one.
-spec check_opts(map()) -> {ok, map()} | {error, error()}.
check_opts(Opts) ->
    maybe
        {ok, Sources} ?= sources(maps:get(sources, Opts, undefined)),
        ok ?= check(env, fun(F) -> is_function(F, 2) end, Opts,
                    <<"env is a fun of the component id and the variable name">>),
        ok ?= check(catalog, fun is_list/1, Opts, <<"catalog is a list of maps">>),
        ok ?= check(load_opts, fun is_map/1, Opts, <<"load_opts is a map">>),
        ok ?= check(timeout, fun(T) -> is_integer(T) andalso T > 0 end, Opts,
                    <<"timeout is a number of milliseconds">>),
        {ok, Opts#{sources := Sources}}
    end.

sources([_ | _] = Patterns) ->
    case [P || P <- Patterns, not valid_pattern(P)] of
        [] -> {ok, Patterns};
        Bad -> {error, err(invalid, bad_option,
                           <<"a source pattern is a URI, ending with /* to allow what is under it">>,
                           #{sources => Bad})}
    end;
sources(Other) ->
    {error, err(invalid, bad_option,
                <<"the management tools need a list of sources load-component may use">>,
                #{got => Other})}.

valid_pattern(P) when is_binary(P), byte_size(P) > 0 ->
    case binary:split(P, <<"*">>, [global]) of
        [_] -> true;
        [Prefix, <<>>] -> byte_size(Prefix) > 1 andalso binary:last(Prefix) =:= $/;
        _ -> false
    end;
valid_pattern(_) ->
    false.

check(Key, Valid, Opts, Msg) ->
    case maps:find(Key, Opts) of
        error -> ok;
        {ok, V} ->
            case Valid(V) of
                true -> ok;
                false -> {error, err(invalid, bad_option, Msg, #{Key => V})}
            end
    end.

-doc false.
%% Called from the registry, which owns the tools.
-spec register_owned([binary()], atom() | binary() | undefined, map()) ->
          {ok, [binary()]} | {error, error()}.
register_owned(Names, Scope, Opts) ->
    Timeout = maps:get(timeout, Opts, ?TIMEOUT),
    Entries = [{wasm_tools_mcp:reg_name(Scope, N), ?MODULE, handle,
                (definition(N))#{owner => self(), data => {manage, self(), N},
                                 timeout => Timeout, validate_input => false}}
               || N <- Names],
    case wasm_tools_mcp:reg_entries(Entries) of
        ok -> {ok, Names};
        {error, _} = E -> E
    end.

%%% ---------------------------------------------------------- definitions ---

definition(<<"load-component">>) ->
    def(<<"Dynamically loads a new tool or component from either the filesystem or OCI registries.">>,
        #{<<"path">> => str()}, [<<"path">>], destructive);
definition(<<"unload-component">>) ->
    def(<<"Unloads a tool or component.">>, #{<<"id">> => str()}, [<<"id">>], destructive);
definition(<<"list-components">>) ->
    def(<<"Lists all currently loaded components or tools.">>, #{}, [], read_only);
definition(<<"search-components">>) ->
    def(<<"Lists all known components that can be fetched and loaded. Optionally filter by a search query.">>,
        #{<<"query">> => str(<<"Optional search query to filter components by name, description, or URI">>)},
        [], read_only);
definition(<<"get-policy">>) ->
    def(<<"Gets the policy information for a specific component">>,
        #{<<"component_id">> => str(<<"ID of the component to get policy for">>)},
        [<<"component_id">>], read_only);
definition(<<"grant-storage-permission">>) ->
    details(<<"Grants read-only or read/write storage access to a component. Write-only access is not supported.">>,
            <<"grant storage permission to">>,
            #{<<"uri">> => str(<<"URI of the storage resource to grant access to. e.g. fs:///tmp/test">>),
              <<"access">> =>
                  #{<<"type">> => <<"array">>,
                    <<"contains">> => #{<<"const">> => <<"read">>},
                    <<"items">> => #{<<"type">> => <<"string">>,
                                     <<"enum">> => [<<"read">>, <<"write">>]},
                    <<"description">> =>
                        <<"Use ['read'] for read-only access or ['read', 'write'] for read/write access; write-only access is not supported.">>}},
            [<<"uri">>, <<"access">>]);
definition(<<"grant-network-permission">>) ->
    details(<<"Grants network access permission to a component, allowing it to make network requests to specific hosts.">>,
            <<"grant network permission to">>,
            #{<<"host">> => str(<<"Host to grant network access to">>)}, [<<"host">>]);
definition(<<"grant-environment-variable-permission">>) ->
    details(<<"Grants environment variable access permission to a component, allowing it to access specific environment variables.">>,
            <<"grant environment variable permission to">>,
            #{<<"key">> => str(<<"Environment variable key to grant access to">>)}, [<<"key">>]);
definition(<<"revoke-storage-permission">>) ->
    details(<<"Revokes all storage access permissions from a component for the specified URI path, removing both read and write access to that location.">>,
            <<"revoke storage permission from">>,
            #{<<"uri">> => str(<<"URI of the storage resource to revoke all access from. e.g. fs:///tmp/test">>)},
            [<<"uri">>]);
definition(<<"revoke-network-permission">>) ->
    details(<<"Revokes network access permission from a component, removing its ability to make network requests to specific hosts.">>,
            <<"revoke network permission from">>,
            #{<<"host">> => str(<<"Host to revoke network access from">>)}, [<<"host">>]);
definition(<<"revoke-environment-variable-permission">>) ->
    details(<<"Revokes environment variable access permission from a component, removing its ability to access specific environment variables.">>,
            <<"revoke environment variable permission from">>,
            #{<<"key">> => str(<<"Environment variable key to revoke access from">>)}, [<<"key">>]);
definition(<<"reset-permission">>) ->
    def(<<"Resets all permissions for a component, removing all granted permissions and returning it to the default state.">>,
        #{<<"component_id">> => str(<<"ID of the component to reset permissions for">>)},
        [<<"component_id">>], destructive).

details(Description, Verb, Props, Required) ->
    def(Description,
        #{<<"component_id">> => str(<<"ID of the component to ", Verb/binary>>),
          <<"details">> => #{<<"type">> => <<"object">>, <<"properties">> => Props,
                             <<"required">> => Required,
                             <<"additionalProperties">> => false}},
        [<<"component_id">>, <<"details">>], destructive).

def(Description, Props, Required, Hint) ->
    #{description => Description,
      input_schema => #{<<"type">> => <<"object">>, <<"properties">> => Props,
                        <<"required">> => Required},
      annotations => case Hint of
                         read_only -> #{<<"readOnlyHint">> => true,
                                        <<"openWorldHint">> => false};
                         destructive -> #{<<"readOnlyHint">> => false,
                                          <<"destructiveHint">> => true,
                                          <<"openWorldHint">> => false}
                     end}.

str() -> #{<<"type">> => <<"string">>}.
str(Description) -> #{<<"type">> => <<"string">>, <<"description">> => Description}.

%%% -------------------------------------------------------------- handler ---

-doc false.
%% barrel_mcp's handler for every management tool.
-spec handle(map(), map()) -> term().
handle(Args, #{tool_data := {manage, Registry, Name}}) when is_map(Args) ->
    try
        case is_process_alive(Registry) of
            true ->
                #{management := Opts, ceiling := Ceiling} =
                    wasm_tools_registry:config(Registry),
                reply(run(Name, Args, Registry, Opts#{ceiling => Ceiling}), Args);
            false ->
                reply({error, err(link, unknown_tool, <<"the tools' registry stopped">>, #{})},
                      Args)
        end
    catch
        exit:{noproc, _} ->
            reply({error, err(link, unknown_tool, <<"the tools' registry stopped">>, #{})},
                  Args)
    end;
handle(_Args, _Ctx) ->
    reply({error, err(invalid, bad_argument, <<"arguments are an object">>, #{})}, #{}).

run(<<"load-component">>, Args, Reg, Opts) ->
    maybe
        {ok, Path} ?= arg(<<"path">>, Args),
        {ok, Source} ?= source(Path, maps:get(sources, Opts)),
        {ok, Id} ?= id(Source),
        Status = case wasm_tools:component(Reg, Id) of
                     {ok, _} -> <<"component reloaded successfully">>;
                     {error, _} -> <<"component loaded successfully">>
                 end,
        Install = (maps:get(load_opts, Opts, #{}))#{id => Id, replace => true},
        {ok, #{tools := Tools}} ?= wasm_tools:install(Reg, Source, Install),
        ok ?= expose(Reg, Id, Tools, maps:get(scope, Opts, undefined)),
        {ok, #{<<"status">> => Status, <<"id">> => Id, <<"tools">> => Tools}}
    end;
run(<<"unload-component">>, Args, Reg, _Opts) ->
    maybe
        {ok, Id} ?= arg(<<"id">>, Args),
        ok ?= wasm_tools:uninstall(Reg, Id),
        {ok, #{<<"status">> => <<"component unloaded successfully">>, <<"id">> => Id}}
    end;
run(<<"list-components">>, _Args, Reg, _Opts) ->
    {ok, Comps} = wasm_tools:components(Reg),
    Listed = [#{<<"id">> => Id, <<"tools_count">> => length(Tools),
                <<"schema">> => #{<<"tools">> => tools(Reg, Tools)}}
              || #{id := Id, tools := Tools} <- Comps],
    {ok, #{<<"components">> => Listed, <<"total">> => length(Listed)}};
run(<<"search-components">>, Args, _Reg, Opts) ->
    Catalog = [entry(E) || E <- maps:get(catalog, Opts, []), is_map(E)],
    Found = case maps:get(<<"query">>, Args, undefined) of
                Q when is_binary(Q) -> search(Q, Catalog);
                _ -> Catalog
            end,
    {ok, #{<<"status">> => <<"Component list found">>, <<"components">> => Found}};
run(<<"get-policy">>, Args, Reg, _Opts) ->
    maybe
        {ok, Id} ?= arg(<<"component_id">>, Args),
        {ok, Info} ?= wasm_tools:component(Reg, Id),
        {ok, #{<<"status">> => <<"policy found">>, <<"component_id">> => Id,
               <<"policy_info">> => #{<<"source_uri">> => uri(maps:get(source, Info)),
                                      <<"digest">> => maps:get(digest, Info),
                                      <<"created_at">> => maps:get(installed_at, Info)},
               <<"rules">> => rules(Info)}}
    end;
run(<<"grant-", Kind/binary>>, Args, Reg, Opts) ->
    maybe
        {ok, Id, Details} ?= with_details(Args),
        {ok, Grant} ?= grant(Kind, Id, Details, Opts),
        {ok, _} ?= wasm_tools:grant(Reg, Id, Grant),
        {ok, #{<<"status">> => <<"permission granted successfully">>,
               <<"component_id">> => Id, <<"permission_type">> => display(Kind),
               <<"details">> => Details}}
    end;
run(<<"revoke-", Kind/binary>>, Args, Reg, _Opts) ->
    maybe
        {ok, Id, Details} ?= with_details(Args),
        {ok, What} ?= revoke(Kind, Details),
        {ok, _} ?= wasm_tools:revoke(Reg, Id, What),
        {ok, #{<<"status">> => <<"permission revoked">>, <<"component_id">> => Id,
               <<"permission_type">> => display(Kind), <<"details">> => Details}}
    end;
run(<<"reset-permission">>, Args, Reg, _Opts) ->
    maybe
        {ok, Id} ?= arg(<<"component_id">>, Args),
        {ok, _} ?= wasm_tools:reset(Reg, Id),
        {ok, #{<<"status">> => <<"permissions reset successfully">>,
               <<"component_id">> => Id}}
    end.

reply({ok, Json}, _Args) ->
    [text(Json)];
reply({error, #{kind := Kind, msg := Msg}}, Args) ->
    Base = #{<<"status">> => <<"error">>, <<"kind">> => atom_to_binary(Kind),
             <<"message">> => Msg},
    Json = case [V || K <- [<<"component_id">>, <<"id">>, <<"path">>],
                      V <- [maps:get(K, Args, undefined)], is_binary(V)] of
               [V | _] -> Base#{<<"id">> => V};
               [] -> Base
           end,
    {tool_error, [text(Json)]}.

text(Json) ->
    #{<<"type">> => <<"text">>, <<"text">> => iolist_to_binary(json:encode(Json))}.

%%% --------------------------------------------------------------- loading ---

%% A Wassette path made a wasm_tools source, if the host allows it.
source(Path, Patterns) ->
    maybe
        ok ?= plain(Path),
        true ?= lists:any(fun(P) -> matches(Path, P) end, Patterns),
        case Path of
            <<"file://", File/binary>> when binary_part(File, 0, 1) =:= <<"/">> ->
                {ok, {file, File}};
            <<"oci://", Ref/binary>> when Ref =/= <<>> -> {ok, {oci, Ref}};
            <<"https://", _/binary>> -> {ok, {url, Path}};
            _ -> {error, bad_source(Path)}
        end
    else
        false -> {error, err(invalid, source_not_allowed,
                             <<"this host does not load components from there">>,
                             #{path => Path})};
        {error, _} = E -> E
    end.

%% No segment that a file system or an HTTP client would resolve, and no
%% escape that would hide one.
plain(Path) ->
    Dots = lists:any(fun(S) -> S =:= <<"..">> orelse S =:= <<".">> end,
                     binary:split(Path, <<"/">>, [global])),
    case Dots orelse binary:match(Path, [<<"%">>, <<"\\">>]) =/= nomatch of
        true -> {error, bad_source(Path)};
        false -> ok
    end.

matches(Path, Pattern) ->
    case binary:split(Pattern, <<"*">>) of
        [Prefix, <<>>] -> binary:longest_common_prefix([Path, Prefix]) =:= byte_size(Prefix);
        [Exact] -> Path =:= Exact
    end.

bad_source(Path) ->
    err(invalid, bad_source,
        <<"a path is file:///abs/path, oci://ref or https://url, without . or .. segments">>,
        #{path => Path}).

id(Source) ->
    case wasm_tools_install:id_of(Source) of
        undefined -> {error, err(invalid, bad_id, <<"no id can be made from this path">>,
                                 #{source => Source})};
        Id -> {ok, Id}
    end.

%% The new tools, in MCP; a component whose tools cannot be exposed is not
%% left installed.
expose(Reg, Id, Tools, Scope) ->
    case wasm_tools_registry:mcp_register(Reg, Tools, Scope) of
        {ok, _} ->
            ok;
        {error, _} = E ->
            _ = wasm_tools:uninstall(Reg, Id),
            E
    end.

tools(Reg, Names) ->
    [tool(Name, Def) || Name <- Names, {ok, Def} <- [wasm_tools:describe(Reg, Name)]].

tool(Name, Def) ->
    Meta = maps:get(meta, Def, #{}),
    Base = #{<<"name">> => Name,
             <<"description">> => maps:get(description, Meta,
                                           <<"Calls ", (maps:get(export, Def))/binary,
                                             " of a WebAssembly component">>)},
    case wasm_tools_json:schema(Def) of
        {ok, #{input := In, output := undefined}} -> Base#{<<"inputSchema">> => In};
        {ok, #{input := In, output := Out}} -> Base#{<<"inputSchema">> => In,
                                                     <<"outputSchema">> => Out};
        {error, _} -> Base
    end.

%%% ---------------------------------------------------------------- search ---

entry(E) ->
    maps:from_list([{atom_to_binary(K), V} || K <- [name, description, uri],
                                              V <- [field(K, E)], is_binary(V)]).

field(K, E) ->
    maps:get(K, E, maps:get(atom_to_binary(K), E, undefined)).

%% Wassette's ranking: the name counts most, then the description, then the
%% URI; entries that match no term are left out.
search(Query, Catalog) ->
    case string:lexemes(string:lowercase(Query), " \t\n") of
        [] -> Catalog;
        Terms ->
            Scored = [{score(E, Terms), I, E} || {I, E} <- lists:enumerate(Catalog)],
            [E || {S, _, E} <- lists:sort(fun({S1, I1, _}, {S2, I2, _}) ->
                                                  {S1, -I1} >= {S2, -I2}
                                          end, Scored),
                  S > 0]
    end.

score(E, Terms) ->
    Name = lower(<<"name">>, E),
    Desc = lower(<<"description">>, E),
    Uri = lower(<<"uri">>, E),
    lists:sum([name_score(Name, T) + desc_score(Desc, T) + contains(Uri, T, 5)
               || T0 <- Terms, T <- [iolist_to_binary(T0)]]).

name_score(Name, Name) -> 100;
name_score(Name, T) ->
    case prefix(Name, T) of
        true -> 50;
        false -> contains(Name, T, 20)
    end.

desc_score(Desc, T) ->
    case prefix(Desc, T) of
        true -> 15;
        false -> contains(Desc, T, 10)
    end.

prefix(S, T) -> binary:longest_common_prefix([S, T]) =:= byte_size(T).

contains(S, T, Points) ->
    case binary:match(S, T) of
        nomatch -> 0;
        _ -> Points
    end.

lower(K, E) -> string:lowercase(maps:get(K, E, <<>>)).

%%% ---------------------------------------------------------------- grants ---

with_details(Args) ->
    maybe
        {ok, Id} ?= arg(<<"component_id">>, Args),
        case maps:get(<<"details">>, Args, undefined) of
            D when is_map(D) -> {ok, Id, D};
            _ -> {error, missing(<<"details">>)}
        end
    end.

grant(<<"storage-permission">>, _Id, Details, _Opts) ->
    maybe
        {ok, Dir} ?= storage(Details),
        {ok, Mode} ?= access(maps:get(<<"access">>, Details, undefined)),
        {ok, {filesystem, Dir, Dir, Mode}}
    end;
grant(<<"network-permission">>, _Id, Details, _Opts) ->
    maybe
        {ok, Host} ?= arg(<<"host">>, Details),
        {ok, {http, host(Host)}}
    end;
grant(<<"environment-variable-permission">>, Id, Details, Opts) ->
    maybe
        {ok, Key} ?= arg(<<"key">>, Details),
        %% The ceiling first, so the host's secrets are not even looked up for
        %% a variable the component may never have.
        true ?= lists:member(Key, maps:get(env, maps:get(ceiling, Opts), [])),
        {ok, Value} ?= env_value(maps:get(env, Opts, undefined), Id, Key),
        {ok, {env, Key, Value}}
    else
        false -> {error, err(invalid, beyond_ceiling,
                             <<"the registry's ceiling does not allow this">>,
                             #{capability => env})};
        {error, _} = E -> E
    end;
grant(Kind, _Id, _Details, _Opts) ->
    {error, err(invalid, bad_grant, <<"not a permission">>, #{kind => Kind})}.

revoke(<<"storage-permission">>, Details) ->
    maybe
        {ok, Dir} ?= storage(Details),
        {ok, {filesystem, Dir}}
    end;
revoke(<<"network-permission">>, Details) ->
    maybe
        {ok, Host} ?= arg(<<"host">>, Details),
        {ok, {http, host(Host)}}
    end;
revoke(<<"environment-variable-permission">>, Details) ->
    maybe
        {ok, Key} ?= arg(<<"key">>, Details),
        {ok, {env, Key}}
    end;
revoke(Kind, _Details) ->
    {error, err(invalid, bad_grant, <<"not a permission">>, #{kind => Kind})}.

storage(Details) ->
    case arg(<<"uri">>, Details) of
        {ok, <<"fs://", Dir/binary>> = Uri} ->
            case Dir of
                <<"/", _/binary>> ->
                    case lists:member(<<"..">>, binary:split(Dir, <<"/">>, [global])) of
                        false -> {ok, Dir};
                        true -> {error, bad_uri(Uri)}
                    end;
                _ -> {error, bad_uri(Uri)}
            end;
        {ok, Uri} ->
            {error, bad_uri(Uri)};
        {error, _} = E ->
            E
    end.

bad_uri(Uri) ->
    err(invalid, bad_argument, <<"a storage uri is fs:///absolute/path, without ..">>,
        #{uri => Uri}).

access(Access) when is_list(Access) ->
    case lists:usort(Access) of
        [<<"read">>] -> {ok, read_only};
        [<<"read">>, <<"write">>] -> {ok, read_write};
        _ -> {error, err(invalid, bad_argument,
                         <<"access is [\"read\"] or [\"read\", \"write\"]">>,
                         #{access => Access})}
    end;
access(_) ->
    {error, missing(<<"access">>)}.

%% `host:port' names one port of the host; a bare name, any port.
host(Host) ->
    case binary:split(Host, <<":">>, [global]) of
        [Name, Port] ->
            try binary_to_integer(Port) of
                P when P > 0, P < 65536 -> {Name, P};
                _ -> Host
            catch
                error:badarg -> Host
            end;
        _ ->
            Host
    end.

env_value(undefined, _Id, Key) ->
    {error, no_value(Key)};
env_value(Fun, Id, Key) ->
    try Fun(Id, Key) of
        {ok, V} when is_binary(V) -> {ok, V};
        _ -> {error, no_value(Key)}
    catch
        _:_ -> {error, no_value(Key)}
    end.

no_value(Key) ->
    err(invalid, no_value, <<"the host has no value for this variable">>, #{key => Key}).

display(<<"storage-permission">>) -> <<"storage">>;
display(<<"network-permission">>) -> <<"network">>;
display(<<"environment-variable-permission">>) -> <<"environment variable">>;
display(Other) -> Other.

%%% ---------------------------------------------------------------- policy ---

%% What a component may reach, without the values of its variables and
%% configuration keys.
rules(#{capabilities := Caps, limits := Limits}) ->
    #{<<"storage">> => [#{<<"uri">> => <<"fs://", (bin(Host))/binary>>,
                          <<"guest">> => bin(Guest),
                          <<"access">> => case Mode of
                                              read_only -> [<<"read">>];
                                              read_write -> [<<"read">>, <<"write">>]
                                          end}
                        || {Guest, Host, Mode} <- maps:get(filesystem, Caps, [])],
      <<"network">> => [case H of
                            {Name, Port} -> <<(bin(Name))/binary, ":",
                                              (integer_to_binary(Port))/binary>>;
                            Name -> bin(Name)
                        end || H <- maps:get(http, Caps, [])],
      <<"environment">> => keys(maps:get(env, Caps, #{})),
      <<"config">> => keys(maps:get(config, Caps, #{})),
      <<"sockets">> => maps:is_key(network, Caps),
      <<"limits">> => limits(Limits)}.

keys(M) when is_map(M) -> lists:sort(maps:keys(M));
keys(L) when is_list(L) -> lists:sort([K || {K, _} <- L]).

limits(L) when is_atom(L) -> atom_to_binary(L);
limits(L) when is_map(L) ->
    maps:from_list([{atom_to_binary(K), case V of
                                            infinity -> <<"infinity">>;
                                            _ -> V
                                        end} || {K, V} <- maps:to_list(L)]).

uri({file, Path}) -> <<"file://", (bin(Path))/binary>>;
uri({oci, <<"oci://", _/binary>> = Ref}) -> Ref;
uri({oci, Ref}) -> <<"oci://", Ref/binary>>;
uri({url, Url}) -> Url;
uri(B) when is_binary(B) -> B;
uri(A) when is_atom(A) -> atom_to_binary(A);
uri(_) -> null.

bin(B) when is_binary(B) -> B;
bin(L) -> unicode:characters_to_binary(L).

%%% --------------------------------------------------------------- helpers ---

arg(Key, Map) ->
    case maps:get(Key, Map, undefined) of
        V when is_binary(V), V =/= <<>> -> {ok, V};
        _ -> {error, missing(Key)}
    end.

missing(Key) ->
    err(invalid, bad_argument, <<"missing or empty argument: ", Key/binary>>, #{}).

err(Class, Kind, Msg, Ctx) ->
    #{class => Class, kind => Kind, msg => Msg, ctx => Ctx}.
