-module(wasm_tools_install).
-moduledoc """
Installing a component into a registry, and provisioning a list of them.

This module is internal: you reach it through `wasm_tools:install/3` and
`provision/3`, and it can change in any release.

An install has two halves. This module does the slow one in the process that
calls it: get the bytes (a file, a binary, or the registry's fetcher for a URL
or an OCI reference), name the component, and load it, which decodes and
compiles it. The registry then does the quick one in its own process
(`wasm_tools_installed`): check the ceiling, store the component, and add
its tools under its id. A download or a compile never holds the registry up.

A component's id names its tools (`Id_tool`) and its files in a store. It is
the `id` option, or it is made from the source as Wassette makes it, then
kept to `[a-z0-9_-]` and 32 characters:

| source | id |
| --- | --- |
| `{file, "/x/fetch_rs.wasm"}` | the file name without `.wasm` (and `.component` before it): `fetch_rs` |
| `{url, <<"https://h/p/time.wasm">>}` | the last path segment, the same way: `time` |
| `{oci, <<"ghcr.io/microsoft/time-server-js:latest">>}` | the repository, `/` made `_`: `microsoft_time-server-js` |
| `{binary, Bytes}` | none: give `id` |
""".

-export([install/3, provision/3, id_of/1]).

-type source() :: wasm_tools_component:source() | wasm_tools_fetch:source().
-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

-define(MAX_ID, 32).
%% How many times provisioning waits 100 ms for the node's load rate.
-define(LOAD_TRIES, 50).
%% The load options an install keeps; everything else in `Opts' is the
%% install's own.
-define(LOAD_OPTS, [capabilities, limits, meta, sha256, max_bytes, snapshot]).

-doc """
Install the component at `Source` into `Registry`. Options: `id`,
`capabilities`, `limits` and `meta` as for `wasm_tools:load/2`, `exports` as
for `wasm_tools:add/3`, `sha256`, `max_bytes`, `replace` (`false` by
default) and `fetch_opts`, given to the fetcher.
""".
-spec install(wasm_tools_registry:registry(), source(), map()) ->
          {ok, #{id := binary(), tools := [binary()]}} | {error, error()}.
install(Registry, Source, Opts) when is_map(Opts) ->
    maybe
        #{fetch := Fetch} = wasm_tools_registry:config(Registry),
        {ok, Id} ?= id(Source, Opts),
        {ok, Bytes, Info} ?= bytes(Source, Fetch, Opts),
        {ok, C} ?= wasm_tools_component:load({binary, Bytes}, maps:with(?LOAD_OPTS, Opts)),
        Meta = meta(Id, Source, Info, C, byte_size(Bytes), Opts),
        Result = wasm_tools_registry:install(Registry, Id, C, Bytes, Meta,
                                             maps:get(replace, Opts, false) =:= true),
        ok = wasm_tools_component:unload(C),
        Result
    end;
install(_Registry, _Source, Opts) ->
    {error, err(invalid, bad_option, <<"install options must be a map">>, #{got => Opts})}.

-doc """
Install each entry, replacing a component already there under the same id.
An entry is a map with `source` and any option of `install/3`. With
`on_error => stop` (the default) the first failure ends it and the answer is
`{error, Error}`, whose `ctx` holds the report so far; with `continue`, every
entry is tried and the answer is `{ok, Report}`, failures included.
`Report` is `#{installed => [Id], failed => [#{source, error}]}`. An entry
the node refuses for its load rate waits for the next second, up to five
seconds, rather than fail.
""".
-spec provision(wasm_tools_registry:registry(), [map()], map()) ->
          {ok, map()} | {error, error()}.
provision(Registry, Entries, Opts) when is_list(Entries), is_map(Opts) ->
    Stop = maps:get(on_error, Opts, stop) =:= stop,
    provision(Registry, Entries, Stop, #{installed => [], failed => []});
provision(_Registry, Entries, _Opts) ->
    {error, err(invalid, bad_option, <<"provision takes a list of entries">>,
                #{got => Entries})}.

provision(_Registry, [], _Stop, Report) ->
    {ok, done(Report)};
provision(Registry, [#{source := Source} = Entry | Rest], Stop, Report) ->
    Opts = (maps:remove(source, Entry))#{replace => true},
    case install_waiting(Registry, Source, Opts, ?LOAD_TRIES) of
        {ok, #{id := Id}} ->
            provision(Registry, Rest, Stop,
                      Report#{installed := [Id | maps:get(installed, Report)]});
        {error, E} ->
            failed(Registry, Rest, Stop, Report, Source, E)
    end;
provision(Registry, [Entry | Rest], Stop, Report) ->
    failed(Registry, Rest, Stop, Report, Entry,
           err(invalid, bad_option, <<"an entry is a map with a source">>, #{got => Entry})).

failed(Registry, Rest, Stop, Report, Source, E) ->
    Report1 = Report#{failed := [#{source => kind(Source), error => E}
                                 | maps:get(failed, Report)]},
    case Stop of
        true -> {error, err(invalid, provisioning_failed,
                            <<"an entry could not be installed">>, done(Report1))};
        false -> provision(Registry, Rest, Stop, Report1)
    end.

%% erlang_wasm loads at most so many modules a second on a node. A list is
%% installed at once, often at start, so an entry waits for the next second
%% rather than fail for it, as a registry restoring its store does.
install_waiting(Registry, Source, Opts, Tries) ->
    case install(Registry, Source, Opts) of
        {error, #{class := overloaded, kind := load_rate_exceeded}} when Tries > 1 ->
            timer:sleep(100),
            install_waiting(Registry, Source, Opts, Tries - 1);
        Result ->
            Result
    end.

done(#{installed := I, failed := F}) ->
    #{installed => lists:reverse(I), failed => lists:reverse(F)}.

%%% ------------------------------------------------------------------- ids ---

id(Source, #{id := Id}) ->
    case is_binary(Id) andalso valid_id(Id) of
        true -> {ok, Id};
        false -> {error, err(invalid, bad_id,
                             <<"an id is 1 to 32 of a-z, 0-9, _ and -">>, #{id => Id,
                                                                          source => Source})}
    end;
id(Source, _Opts) ->
    case id_of(Source) of
        undefined -> {error, err(invalid, bad_id, <<"give this source an id">>,
                                 #{source => kind(Source)})};
        Id -> {ok, Id}
    end.

-doc "The id an install gives a source when no `id` is given, or `undefined`.".
-spec id_of(source()) -> binary() | undefined.
id_of({file, Path}) ->
    sanitize(stem(unicode:characters_to_binary(filename:basename(Path))));
id_of({url, Url}) when is_binary(Url) ->
    [Path | _] = binary:split(Url, [<<"?">>, <<"#">>]),
    sanitize(stem(lists:last(binary:split(Path, <<"/">>, [global]))));
id_of({oci, Ref}) when is_binary(Ref) ->
    sanitize(binary:replace(repository(Ref), <<"/">>, <<"_">>, [global]));
id_of(_Source) ->
    undefined.

stem(Name) ->
    strip(strip(Name, <<".wasm">>), <<".component">>).

strip(Name, Ext) ->
    N = byte_size(Name) - byte_size(Ext),
    case N > 0 andalso binary:part(Name, N, byte_size(Ext)) =:= Ext of
        true -> binary:part(Name, 0, N);
        false -> Name
    end.

%% `[oci://][registry/]repository[:tag][@digest]', the registry dropped when
%% the first segment names a host, as a registry does.
repository(Ref0) ->
    Ref = case Ref0 of
              <<"oci://", R/binary>> -> R;
              R -> R
          end,
    [NoDigest | _] = binary:split(Ref, <<"@">>),
    Segments = binary:split(NoDigest, <<"/">>, [global]),
    Repo = case Segments of
               [First | [_ | _] = Rest] ->
                   case binary:match(First, [<<".">>, <<":">>]) =/= nomatch
                        orelse First =:= <<"localhost">> of
                       true -> Rest;
                       false -> Segments
                   end;
               _ -> Segments
           end,
    Last = lists:last(Repo),
    Name = hd(binary:split(Last, <<":">>)),
    iolist_to_binary(lists:join(<<"/">>, lists:droplast(Repo) ++ [Name])).

sanitize(Name) ->
    Clean = << <<(clean(C))>> || <<C>> <= string:lowercase(Name) >>,
    Id = binary:part(Clean, 0, min(byte_size(Clean), ?MAX_ID)),
    case valid_id(Id) of
        true -> Id;
        false -> undefined
    end.

clean(C) when C >= $a, C =< $z; C >= $0, C =< $9; C =:= $_; C =:= $- -> C;
clean(_) -> $_.

valid_id(Id) ->
    byte_size(Id) >= 1 andalso byte_size(Id) =< ?MAX_ID
        andalso lists:all(fun(C) -> clean(C) =:= C end, binary_to_list(Id)).

%%% ----------------------------------------------------------------- bytes ---

bytes({file, Path}, _Fetch, Opts) ->
    Max = maps:get(max_bytes, Opts, 64 * 1024 * 1024),
    case filelib:file_size(Path) of
        Size when Size > Max ->
            {error, err(invalid, too_large, <<"the component is larger than max_bytes">>,
                        #{size => Size, max_bytes => Max})};
        _ ->
            case file:read_file(Path) of
                {ok, Bin} -> {ok, Bin, #{}};
                {error, Reason} -> {error, err(invalid, unreadable,
                                               <<"the component file cannot be read">>,
                                               #{path => Path, reason => Reason})}
            end
    end;
bytes({binary, Bin}, _Fetch, _Opts) when is_binary(Bin) ->
    {ok, Bin, #{}};
bytes({Kind, _} = Source, undefined, _Opts) when Kind =:= url; Kind =:= oci ->
    {error, err(invalid, no_fetcher,
                <<"the registry has no fetcher for URLs and OCI references">>,
                #{source => Source})};
bytes({Kind, Ref} = Source, Fetch, Opts) when (Kind =:= url orelse Kind =:= oci),
                                               is_binary(Ref) ->
    try Fetch:fetch(Source, maps:get(fetch_opts, Opts, #{})) of
        {ok, Bin, Info} when is_binary(Bin), is_map(Info) -> {ok, Bin, Info};
        {error, #{class := _, kind := _}} = E -> E;
        Other -> {error, err(invalid, fetch_failed, <<"the fetcher failed">>,
                             #{source => Source, got => Other})}
    catch
        Class:Reason -> {error, err(invalid, fetch_failed, <<"the fetcher failed">>,
                                    #{source => Source, class => Class, reason => Reason})}
    end;
bytes(Source, _Fetch, _Opts) ->
    {error, err(invalid, bad_source,
                <<"a source is {file, Path}, {binary, Bytes}, {url, URL} or {oci, Ref}">>,
                #{source => kind(Source)})}.

%%% ------------------------------------------------------------------ meta ---

%% What the store keeps of an install, in plain terms. The bytes of a
%% `{binary, _}' source are never copied into it: they are stored once, as
%% the component's bytes.
meta(Id, Source, Info, Component, Size, Opts) ->
    Meta = #{id => Id,
             source => maps:get(source, Info, recorded(Source)),
             digest => wasm_tools_component:digest(Component),
             size => Size,
             installed_at => erlang:system_time(second),
             capabilities => maps:get(capabilities, Opts, #{}),
             limits => maps:get(limits, Opts, untrusted),
             meta => maps:get(meta, Opts, #{}),
             exports => maps:get(exports, Opts, all),
             snapshot => maps:get(snapshot, Opts, false) =:= true},
    case Info of
        #{policy := Policy} when is_binary(Policy) -> Meta#{publisher_policy => Policy};
        #{} -> Meta
    end.

recorded({binary, _}) -> binary;
recorded({file, Path}) -> {file, unicode:characters_to_binary(Path)};
recorded(Source) -> Source.

kind({binary, _}) -> binary;
kind(Source) -> Source.

err(Class, Kind, Msg, Ctx) ->
    #{class => Class, kind => Kind, msg => Msg, ctx => Ctx}.
