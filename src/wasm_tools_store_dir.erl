-module(wasm_tools_store_dir).
-moduledoc """
A store in a directory: each installed component as two files.

Start a registry with `store => {wasm_tools_store_dir, #{dir => Dir}}`. For a
component `Id` the directory holds `Id.wasm`, its bytes, and `Id.term`, its
meta as one Erlang term you can read with `file:consult/1`. Each file is
written to a temporary name and renamed, so a crash leaves the old file or the
new one, never half of one. The directory is made readable by the node's user
only (0700), and each file too (0600): the meta can hold the values of
environment variables and configuration keys you granted.

Ids are what `wasm_tools` makes them, `[a-z0-9_-]` only, so they are safe file
names.
""".

-behaviour(wasm_tools_store).

-export([list/1, get/2, put/3, delete/2]).

-spec list(#{dir := file:filename_all()}) -> {ok, [binary()]} | {error, term()}.
list(#{dir := Dir} = Opts) ->
    case ensure(Opts) of
        ok ->
            case file:list_dir(Dir) of
                {ok, Files} ->
                    {ok, lists:sort([list_to_binary(filename:rootname(F))
                                     || F <- Files, filename:extension(F) =:= ".term"])};
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

-spec get(binary(), #{dir := file:filename_all()}) ->
          {ok, wasm_tools_store:entry()} | {error, term()}.
get(Id, Opts) ->
    case file:consult(path(Id, ".term", Opts)) of
        {ok, [Meta]} when is_map(Meta) ->
            case file:read_file(path(Id, ".wasm", Opts)) of
                {ok, Bytes} -> {ok, #{meta => Meta, bytes => Bytes}};
                {error, _} = E -> E
            end;
        {ok, _} ->
            {error, {bad_meta, Id}};
        {error, _} = E ->
            E
    end.

-spec put(binary(), wasm_tools_store:entry(), #{dir := file:filename_all()}) ->
          ok | {error, term()}.
put(Id, #{meta := Meta} = Entry, Opts) ->
    case ensure(Opts) of
        ok ->
            Bytes = case Entry of
                        #{bytes := B} -> write(path(Id, ".wasm", Opts), B);
                        #{} -> ok
                    end,
            case Bytes of
                ok -> write(path(Id, ".term", Opts),
                            unicode:characters_to_binary(io_lib:format("~tp.~n", [Meta])));
                {error, _} = E -> E
            end;
        {error, _} = E ->
            E
    end.

-spec delete(binary(), #{dir := file:filename_all()}) -> ok | {error, term()}.
delete(Id, Opts) ->
    Results = [file:delete(path(Id, Ext, Opts)) || Ext <- [".term", ".wasm"]],
    case [E || {error, R} = E <- Results, R =/= enoent] of
        [] -> ok;
        [E | _] -> E
    end.

%%% --------------------------------------------------------------- helpers ---

ensure(#{dir := Dir}) ->
    case filelib:ensure_path(Dir) of
        ok -> file:change_mode(Dir, 8#700);
        {error, _} = E -> E
    end.

path(Id, Ext, #{dir := Dir}) ->
    filename:join(Dir, <<Id/binary, (list_to_binary(Ext))/binary>>).

write(Path, Bin) ->
    Tmp = <<(iolist_to_binary(Path))/binary, ".tmp">>,
    case file:write_file(Tmp, Bin) of
        ok ->
            case file:change_mode(Tmp, 8#600) of
                ok -> file:rename(Tmp, Path);
                {error, _} = E -> _ = file:delete(Tmp), E
            end;
        {error, _} = E ->
            E
    end.
