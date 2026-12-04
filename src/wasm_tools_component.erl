-module(wasm_tools_component).
-moduledoc """
Read, load and hold a component, and name its exports as tools.

This module is internal: you reach it through `wasm_tools`, and it can change
in any release. The README lists the supported API.

`inspect/1` and `load/2` read the bytes in a process of their own, with a size
cap, a heap limit and a timeout, so a hostile or broken component cannot hurt
the caller. They take the component's interface from erlang_wasm's
`wasm_component:describe/1`: nothing guest-side runs.

A loaded component is a value. `load/2` also starts a *holder*: a small process
that keeps the component's compiled code in erlang_wasm's module cache
(`wasm_component:hold/1`), so each call does not compile it again, and that
belongs to the process that loaded it, as an ETS table does. The holder stops
on `unload/1` or when its owner exits; after that a call answers
`#{class := link, kind := unloaded}`.

Naming, from the export alone:

| export | tool name |
| --- | --- |
| `add`, a function of the world | `add` |
| `example:calc/ops@1.0.0#add`, in an interface | `ops_add` |

A name matches `^[A-Za-z0-9_-]{1,64}$`. Exports whose names collide (two
interfaces named `ops`) get no name: a native call reaches them by their
export name, and a registry or MCP names them among the exports you select.
Exports that cannot be called with a fresh instance per call are listed with
`callable => {false, Why}`: resource constructors and methods (a handle dies
with its instance), async functions, and any signature holding a resource, a
stream, a future or an error context.
""".

-include_lib("kernel/include/file.hrl").

-export([inspect/1, load/2, unload/1, rehold/2, with_policy/3, base_name/1, select/3,
         is_component/1,
         from_holder/1,
         holder/1, digest/1,
         defs/1, def/2,
         tool/3, policy/1, observer/1]).

-export_type([component/0, def/0, source/0]).

-type source() :: {file, file:filename_all()} | {binary, binary()}.

-type def() :: #{name := binary() | undefined, export := binary(),
                 interface := binary() | none, func := binary(),
                 kind := func | constructor | method | static,
                 params := [{binary(), term()}], result := term(),
                 callable := true | {false, atom()},
                 meta := map()}.

-opaque component() :: #{'$wasm_tools' := component,
                         digest := binary(), size := non_neg_integer(),
                         prepared := wasm_component:prepared(),
                         defs := [def()],
                         imports := [map()],
                         policy := wasm_tools_policy:policy(),
                         host := map(),
                         holder := pid(),
                         observer := wasm_tools_call:observer() | undefined,
                         image => wasm_component:image(),
                         snapshot_key => binary()}.

-type error() :: #{class := atom(), kind := atom(), msg := binary(), ctx := map()}.

%% The node-wide cap on a module's bytes in erlang_wasm (`max_module_bytes').
-define(MAX_BYTES, 64 * 1024 * 1024).
%% Reading a component: its own heap bound (words) and deadline.
-define(READ_HEAP, 64 * 1024 * 1024).
-define(READ_TIMEOUT, 60000).
-define(NAME_RE, "^[A-Za-z0-9_-]{1,64}$").

%%% -------------------------------------------------------------- inspect ---

-doc """
What a component exports and imports, read without running guest code.

`#{digest, size, exports, imports}`: each export with its tool `name`
(`undefined` when it collides), `export`, `interface`, `func`, `kind`,
`params`, `result` and `callable`; each import with its `interface`, `funcs`
and `provider`: `wasi` (the WASI 0.2 host provides it), `network` (wasi:sockets,
always given, reaching nothing without the `network` capability), `config`
(wasi:config/store, given only with the `config` capability) or `application`
(a host interface you give at load).
""".
-spec inspect(source()) -> {ok, map()} | {error, error()}.
inspect(Source) ->
    case read(Source, #{}) of
        {ok, #{digest := Digest, size := Size, description := Desc}} ->
            #{exports := Exports, imports := Imports} = Desc,
            {ok, #{digest => Digest, size => Size,
                   exports => [maps:remove(meta, D) || D <- defs_of(Exports, #{})],
                   imports => [#{interface => I, funcs => [F || #{func := F} <- Fs],
                                 provider => provider(I)}
                               || #{name := I, funcs := Fs} <- Imports]}};
        {error, _} = E ->
            E
    end.

%%% ----------------------------------------------------------------- load ---

-doc """
Load a component: read it, check its imports against what the policy and the
host interfaces provide, and start its holder.

Options: `capabilities` and `limits` (`wasm_tools_policy`), `host` (host
interfaces, `wasm_tools_host`), `meta` (per tool name or export name: `title`,
`description`, `annotations`), `owner` (the process the holder belongs to,
the caller by default), `observer`, `sha256` (the expected digest, hex),
`max_bytes`, and `snapshot`: the holder instantiates the component once,
captures it, and owns the image; each call restores it (`wasm_tools_call`).
""".
-spec load(source(), map()) -> {ok, component()} | {error, error()}.
load(Source, Opts) when is_map(Opts) ->
    T0 = erlang:monotonic_time(),
    Observer = maps:get(observer, Opts, undefined),
    case wasm_tools_policy:new(maps:get(capabilities, Opts, #{}),
                               maps:get(limits, Opts, untrusted)) of
        {ok, Policy} ->
            case host_handlers(maps:get(host, Opts, #{})) of
                {ok, Host} ->
                    Result = load_checked(Source, Opts, Policy, Host, Observer),
                    notify_load(Observer, T0, Result),
                    Result;
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end;
load(_Source, Opts) ->
    {error, err(invalid, bad_option, <<"load options must be a map">>, #{got => Opts})}.

load_checked(Source, Opts, Policy, Host, Observer) ->
    case read(Source, Opts) of
        {ok, #{prepared := Prepared, description := Desc, digest := Digest,
               size := Size}} ->
            #{exports := Exports, imports := Imports} = Desc,
            case missing_imports(Imports, Policy, Host) of
                [] ->
                    Meta = maps:get(meta, Opts, #{}),
                    Owner = maps:get(owner, Opts, self()),
                    case start_holder(Prepared, Owner) of
                        {ok, Holder} ->
                            C = #{'$wasm_tools' => component, digest => Digest,
                                  size => Size, prepared => Prepared,
                                  defs => defs_of(Exports, Meta),
                                  imports => Imports, policy => Policy,
                                  host => Host, holder => Holder,
                                  observer => Observer},
                            Holder ! {component, C},
                            case maps:get(snapshot, Opts, false) of
                                true ->
                                    case captured(C) of
                                        {ok, _} = Ok -> Ok;
                                        {error, _} = E -> unload(C), E
                                    end;
                                false ->
                                    {ok, C}
                            end;
                        {error, _} = E ->
                            E
                    end;
                Missing ->
                    {error, err(link, missing_import,
                                <<"the component imports what neither WASI nor a "
                                  "host interface provides">>,
                                #{missing => Missing})}
            end;
        {error, _} = E ->
            E
    end.

-doc "Stop a component's holder. Calls to it then answer `unloaded`.".
-spec unload(component()) -> ok.
unload(#{holder := Holder}) ->
    Ref = monitor(process, Holder),
    Holder ! {stop, self()},
    receive {'DOWN', Ref, process, Holder, _} -> ok end.

-doc """
The same component, with a holder of its own that belongs to `Owner`: what a
registry keeps, so it does not depend on whoever loaded the component.
""".
-spec rehold(component(), pid()) -> {ok, component()} | {error, error()}.
rehold(#{holder := Holder, prepared := Prepared} = C, Owner) ->
    case is_process_alive(Holder) of
        true ->
            case start_holder(Prepared, Owner) of
                {ok, New} ->
                    Held = C#{holder := New},
                    New ! {component, Held},
                    %% The new holder holds the image once it has read that
                    %% message: wait for it, so the old holder may go.
                    {ok, _} = from_holder(New),
                    {ok, Held};
                {error, _} = E ->
                    E
            end;
        false ->
            {error, err(link, unloaded, <<"the component was unloaded">>, #{})}
    end.

-doc """
The same component, on the same holder, under the policy that `Capabilities`
and `Limits` make: what a grant or a revoke swaps in. Nothing is decoded or
compiled again; the imports are checked against the new policy, so a revoke
that takes away what the component imports is refused with `missing_import`.
""".
-spec with_policy(component(), map(), wasm_tools_policy:limits()) ->
          {ok, component()} | {error, error()}.
with_policy(#{holder := Holder, imports := Imports, host := Host} = C, Caps, Limits) ->
    case wasm_tools_policy:new(Caps, Limits) of
        {ok, Policy} ->
            case missing_imports(Imports, Policy, Host) of
                [] when is_map_key(image, C) ->
                    %% An image is valid only under the policy it was
                    %% captured with.
                    captured(C#{policy := Policy});
                [] ->
                    New = C#{policy := Policy},
                    Holder ! {component, New},
                    {ok, New};
                Missing ->
                    {error, err(link, missing_import,
                                <<"the component imports what the new policy no longer "
                                  "provides">>, #{missing => Missing})}
            end;
        {error, _} = E ->
            E
    end.

-doc """
The tool name an export gets from itself alone, before collisions are looked
at: `undefined` when it is not a valid name.
""".
-spec base_name(def()) -> binary() | undefined.
base_name(Def) ->
    tool_name(Def).

-doc "Whether a term is a loaded component.".
-spec is_component(term()) -> boolean().
is_component(#{'$wasm_tools' := component}) -> true;
is_component(_) -> false.

-doc """
The component a holder keeps, so that a small reference (its pid) can stand
for the whole component, as MCP's tool data does. `unloaded` once the holder
has stopped.
""".
-spec from_holder(pid()) -> {ok, component()} | {error, error()}.
from_holder(Holder) when is_pid(Holder) ->
    Ref = monitor(process, Holder),
    Holder ! {get, self(), Ref},
    receive
        {Ref, C} ->
            erlang:demonitor(Ref, [flush]),
            {ok, C};
        {'DOWN', Ref, process, Holder, _} ->
            {error, err(link, unloaded, <<"the component was unloaded">>, #{})}
    end.

-spec holder(component()) -> pid().
holder(#{holder := H}) -> H.

-spec digest(component()) -> binary().
digest(#{digest := D}) -> D.

-spec policy(component()) -> wasm_tools_policy:policy().
policy(#{policy := P}) -> P.

-spec observer(component()) -> wasm_tools_call:observer() | undefined.
observer(#{observer := O}) -> O.

-doc "Every export of a component, as a definition.".
-spec defs(component()) -> [def()].
defs(#{defs := Defs}) -> Defs.

-doc "The definition of one export, by tool name or by export name.".
-spec def(component(), binary()) -> {ok, def()} | {error, error()}.
def(#{defs := Defs}, Name) when is_binary(Name) ->
    case [D || #{name := N} = D <- Defs, N =:= Name] of
        [D] -> {ok, D};
        [] ->
            case [D || #{export := E} = D <- Defs, E =:= Name] of
                [D] -> {ok, D};
                [] -> {error, err(link, unknown_tool, <<"the component has no such tool">>,
                                  #{tool => Name})}
            end
    end;
def(_Component, Name) ->
    {error, err(link, unknown_tool, <<"a tool name is a binary">>, #{tool => Name})}.

-doc """
What `wasm_tools_call` needs to call one export: the prepared component, the
definition, the policy, and the host imports of the call.
""".
-spec tool(component(), def(), binary()) ->
          {ok, wasm_tools_call:tool()} | {error, error()}.
tool(#{holder := Holder} = C, Def, Name) ->
    case is_process_alive(Holder) of
        true -> callable_tool(C, Def, Name);
        false -> {error, err(link, unloaded, <<"the component was unloaded">>, #{})}
    end.

callable_tool(_C, #{callable := {false, Why}, export := Export}, _Name) ->
    {error, err(invalid, not_callable,
                <<"this export cannot be called with a fresh instance per call">>,
                #{export => Export, reason => Why})};
callable_tool(#{prepared := Prepared, policy := Policy, host := Host,
                imports := Imports} = C, #{export := Export, params := Params,
                                           result := Result}, Name) ->
    Tool0 = #{prepared => Prepared, export => Export, params => Params,
              result => Result, policy => Policy, name => Name},
    Tool = case C of
               #{image := Image, snapshot_key := Key} ->
                   Tool0#{image => Image, snapshot_key => Key};
               #{} ->
                   Tool0
           end,
    case maps:size(Host) of
        0 -> {ok, Tool};
        _ -> {ok, Tool#{imports => fun(Ctx) -> wasm_tools_host:imports(Host, Imports, Ctx) end}}
    end.

%%% ---------------------------------------------------------------- read ---

%% Read and describe the bytes in a process of their own.
read(Source, Opts) ->
    case bytes(Source, maps:get(max_bytes, Opts, ?MAX_BYTES)) of
        {ok, Bin} ->
            Digest = sha256(Bin),
            case maps:find(sha256, Opts) of
                {ok, Expected} when is_binary(Expected) ->
                    case string:lowercase(Expected) =:= Digest of
                        true -> describe(Bin, Digest);
                        false -> {error, err(invalid, digest_mismatch,
                                             <<"the component is not the one expected">>,
                                             #{expected => Expected, got => Digest})}
                    end;
                {ok, Other} ->
                    {error, err(invalid, bad_option, <<"sha256 is a hex binary">>,
                                #{got => Other})};
                error ->
                    describe(Bin, Digest)
            end;
        {error, _} = E ->
            E
    end.

bytes({file, Path}, Max) ->
    %% The size first, so an oversized file is never read into memory.
    case file:read_file_info(Path) of
        {ok, #file_info{size = Size}} when Size > Max ->
            {error, too_large(Size, Max)};
        {ok, _} ->
            case file:read_file(Path) of
                {ok, Bin} -> {ok, Bin};
                {error, Why} -> {error, unreadable(Path, Why)}
            end;
        {error, Why} ->
            {error, unreadable(Path, Why)}
    end;
bytes({binary, Bin}, Max) when is_binary(Bin), byte_size(Bin) > Max ->
    {error, too_large(byte_size(Bin), Max)};
bytes({binary, Bin}, _Max) when is_binary(Bin) ->
    {ok, Bin};
bytes(Other, _Max) ->
    {error, err(invalid, bad_source, <<"a source is {file, Path} or {binary, Bytes}">>,
                #{got => Other})}.

describe(Bin, Digest) ->
    Self = self(),
    {Pid, Ref} = spawn_opt(fun() -> Self ! {self(), described, prepare(Bin)} end,
                           [monitor, {max_heap_size, #{size => ?READ_HEAP, kill => true,
                                                       error_logger => false}}]),
    receive
        {Pid, described, {ok, Prepared, Desc}} ->
            erlang:demonitor(Ref, [flush]),
            {ok, #{prepared => Prepared, description => Desc, digest => Digest,
                   size => byte_size(Bin)}};
        {Pid, described, {error, E}} ->
            erlang:demonitor(Ref, [flush]),
            {error, invalid(E)};
        {'DOWN', Ref, process, Pid, killed} ->
            {error, err(exhaustion, heap_limit,
                        <<"reading the component used more memory than allowed">>, #{})};
        {'DOWN', Ref, process, Pid, Other} ->
            {error, err(invalid, malformed, <<"the component cannot be read">>,
                        #{reason => Other})}
    after ?READ_TIMEOUT ->
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> ok end,
        {error, err(timeout, deadline, <<"reading the component took too long">>, #{})}
    end.

prepare(Bin) ->
    case wasm_component:describe(Bin) of
        {ok, Desc} ->
            case wasm_component:prepare(Bin) of
                {ok, Prepared} -> {ok, Prepared, Desc};
                {error, _} = E -> E
            end;
        {error, _} = E ->
            E
    end.

%% erlang_wasm's decode errors, in wasm_tools' class for an unusable component.
invalid(#{class := malformed, kind := Kind} = E) ->
    E#{class := invalid, kind := Kind};
invalid(#{class := _} = E) ->
    E;
%% erlang_wasm's module cache refuses a load for a while, or for lack of
%% room: the component is fine, the node is busy or full.
invalid({load_rate_exceeded, PerSecond}) ->
    err(overloaded, load_rate_exceeded,
        <<"the node loads no more modules this second; try again shortly">>,
        #{per_second => PerSecond});
invalid({too_many_modules, Max}) ->
    err(exhaustion, too_many_modules, <<"the node holds as many modules as it may">>,
        #{max => Max});
invalid({module_cache_full, Bytes}) ->
    err(exhaustion, module_cache_full, <<"the node's module cache is full">>,
        #{bytes => Bytes});
invalid(Kind) when is_atom(Kind) ->
    err(invalid, Kind, <<"the component cannot be used">>, #{});
invalid(Other) ->
    err(invalid, malformed, <<"the component cannot be used">>, #{reason => Other}).

sha256(Bin) ->
    binary:encode_hex(crypto:hash(sha256, Bin), lowercase).

too_large(Size, Max) ->
    err(invalid, too_large, <<"the component is larger than allowed">>,
        #{size => Size, max_bytes => Max}).

unreadable(Path, Why) ->
    err(invalid, unreadable, <<"the component cannot be read from its file">>,
        #{path => Path, reason => Why}).

%%% -------------------------------------------------------------- imports ---

%% Each imported function nobody provides, as `{Interface, Func}', matched by
%% erlang_wasm's import key (`wasm_tools_host:host_key/1').
missing_imports(Imports, Policy, Host) ->
    Wasi = maps:keys(wasm_tools_policy:wasi_imports(Policy)),
    [{I, F} || #{name := I, funcs := Fs} <- Imports, #{func := F} <- Fs,
               not lists:member({wasm_tools_host:host_key(I), F}, Wasi),
               not wasm_tools_host:provides(Host, wasm_tools_host:host_key(I), F)].

provider(Name) ->
    case wasm_tools_host:host_key(Name) of
        <<"wasi:sockets/", _/binary>> -> network;
        <<"wasi:config/", _/binary>> -> config;
        <<"wasi:", _/binary>> = Key ->
            Wasi = [I || {I, _} <- maps:keys(wasi_preview2:command(#{}))],
            case lists:member(Key, Wasi) of
                true -> wasi;
                false -> application
            end;
        _ -> application
    end.

host_handlers(Host) ->
    wasm_tools_host:check(Host).

%%% --------------------------------------------------------------- holder ---

start_holder(Prepared, Owner) ->
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() -> holder(Prepared, Owner, Self) end),
    receive
        {Pid, held} ->
            erlang:demonitor(Ref, [flush]),
            {ok, Pid};
        {'DOWN', Ref, process, Pid, {hold_failed, E}} ->
            {error, invalid(E)};
        {'DOWN', Ref, process, Pid, Other} ->
            {error, err(invalid, malformed, <<"the component cannot be loaded">>,
                        #{reason => Other})}
    end.

holder(Prepared, Owner, Loader) ->
    OwnerRef = monitor(process, Owner),
    case wasm_component:hold(Prepared) of
        ok ->
            Loader ! {self(), held},
            %% The loader sends the component once it is built; until then,
            %% a request for it waits in the mailbox. A component that
            %% `rehold/2' hands over already has an image: hold it here, as
            %% the holder it came from lets go of it.
            receive
                {component, C} ->
                    ok = keep_image(#{}, C),
                    hold(OwnerRef, C);
                {stop, _From} -> ok;
                {'DOWN', OwnerRef, process, _, _} -> ok
            end;
        {error, E} ->
            exit({hold_failed, E})
    end.

hold(OwnerRef, C) ->
    receive
        {get, From, Ref} -> From ! {Ref, C}, hold(OwnerRef, C);
        %% The same component under a new policy (`with_policy/3'), or with
        %% the image another holder captured (`rehold/2'): this holder keeps
        %% the image alive from now on.
        {component, New} ->
            ok = keep_image(C, New),
            hold(OwnerRef, New);
        %% Capture an image of the component: this process owns it, so it
        %% lives as long as the holder does.
        {capture, From, Ref, Of} ->
            Result = capture(Of),
            Next = case Result of
                       {ok, New} -> ok = keep_image(C, New), New;
                       {error, _} -> C
                   end,
            From ! {Ref, Result},
            hold(OwnerRef, Next);
        {stop, _From} -> ok;
        {'DOWN', OwnerRef, process, _, _} -> ok;
        _ -> hold(OwnerRef, C)
    end.

%%% ------------------------------------------------------------- snapshots ---

%% Ask the holder to capture `C' and wait, at most the policy's deadline: the
%% capture runs the component's start, which is guest code.
captured(#{holder := Holder, policy := Policy} = C) ->
    Ref = monitor(process, Holder),
    Holder ! {capture, self(), Ref, C},
    receive
        {Ref, Result} ->
            erlang:demonitor(Ref, [flush]),
            Result;
        {'DOWN', Ref, process, Holder, _} ->
            {error, err(link, unloaded, <<"the component was unloaded">>, #{})}
    after wasm_tools_policy:timeout(Policy) ->
        exit(Holder, kill),
        erlang:demonitor(Ref, [flush]),
        {error, err(timeout, deadline, <<"capturing the component ran past its deadline">>,
                    #{during => snapshot})}
    end.

%% In the holder: one instance under the policy, captured as it stands once
%% the component has started, then destroyed.
capture(#{prepared := Prepared, policy := Policy, host := Host} = C)
  when map_size(Host) =:= 0 ->
    Opts = (wasm_tools_policy:instance_opts(Policy))#{snapshotable => true},
    case wasm_component:instantiate(Prepared, wasm_tools_policy:wasi_imports(Policy), Opts) of
        {ok, Inst} ->
            Key = wasm_tools_policy:snapshot_key(Policy),
            Result = wasm_component:snapshot(
                       Inst, #{snapshot_hooks => wasi_preview2:snapshot_hooks(),
                               compatibility_key => Key}),
            _ = wasm_component:destroy(Inst, fun wasi_preview2:close_resource/1),
            case Result of
                {ok, Image} -> {ok, C#{image => Image, snapshot_key => Key}};
                {error, E} -> {error, not_snapshottable(E)}
            end;
        {error, E} ->
            {error, not_snapshottable(E)}
    end;
capture(_C) ->
    {error, err(invalid, not_snapshottable,
                <<"a component with host interfaces cannot be captured">>,
                #{reason => host_interfaces})}.

not_snapshottable(Reason) ->
    err(invalid, not_snapshottable, <<"the component cannot be captured">>,
        #{reason => Reason}).

%% Hold the image `New' has, if this holder does not already, and let go of the
%% one `Old' had.
keep_image(#{image := Same}, #{image := Same}) ->
    ok;
keep_image(Old, New) ->
    case New of
        #{image := Image} -> _ = wasm_component:acquire(Image), ok;
        #{} -> ok
    end,
    case Old of
        #{image := Prev} -> wasm_component:release(Prev);
        #{} -> ok
    end.

%%% ---------------------------------------------------------------- names ---

-doc """
The exports picked (`all` callable ones, or a list of export or tool names),
each with the name it gets under `Namespace` (`undefined` for none): the base
name prefixed with `Namespace_`. Names are computed among the exports picked;
two with the same name, or one with no valid name, are a `name_conflict`.
""".
-spec select(component(), all | [binary()], binary() | undefined) ->
          {ok, [{binary(), def()}]} | {error, error()}.
select(Component, Exports, Namespace) ->
    case selected(Component, Exports) of
        {ok, Defs} -> named(Defs, Namespace);
        {error, _} = E -> E
    end.

selected(Component, all) ->
    {ok, [D || #{callable := true} = D <- defs(Component)]};
selected(Component, Exports) when is_list(Exports), Exports =/= [] ->
    lists:foldr(
      fun(_, {error, _} = E) -> E;
         (Name, {ok, Acc}) ->
              case def(Component, Name) of
                  {ok, #{callable := true} = D} -> {ok, [D | Acc]};
                  {ok, #{callable := {false, Why}, export := Export}} ->
                      {error, err(invalid, not_callable, <<"this export cannot be a tool">>,
                                  #{export => Export, reason => Why})};
                  {error, _} = E -> E
              end
      end, {ok, []}, Exports);
selected(_Component, Other) ->
    {error, err(invalid, bad_option, <<"exports is a non-empty list of export or tool names">>,
                #{got => Other})}.

named(Defs, NS) ->
    Named = [{full_name(NS, tool_name(D)), D} || D <- Defs],
    Names = [N || {N, _} <- Named],
    Bad = [D || {undefined, D} <- Named],
    Dups = lists:usort(Names -- lists:usort(Names)),
    if
        Bad =/= [] ->
            {error, err(invalid, name_conflict, <<"an export has no valid tool name">>,
                        #{exports => [E || #{export := E} <- Bad]})};
        Dups =/= [] ->
            {error, err(invalid, name_conflict,
                        <<"two exports picked have the same tool name; pick one with exports">>,
                        #{names => Dups})};
        true ->
            {ok, [{N, D#{name := N}} || {N, D} <- Named]}
    end.

full_name(_NS, undefined) ->
    undefined;
full_name(undefined, Base) ->
    Base;
full_name(NS, Base) when is_binary(NS) ->
    Name = <<NS/binary, "_", Base/binary>>,
    case re:run(Name, ?NAME_RE, [{capture, none}]) of
        match -> Name;
        nomatch -> undefined
    end;
full_name(_NS, _Base) ->
    undefined.


defs_of(Exports, Meta) ->
    Named = [{tool_name(E), E} || E <- Exports],
    Names = [N || {N, E} <- Named, N =/= undefined, callable(E) =:= true],
    Taken = Names -- lists:usort(Names),
    [def(E, case lists:member(N, Taken) of
                true -> undefined;
                false -> N
            end, Meta)
     || {N, E} <- Named].

def(#{name := Export, interface := Iface, func := Func, kind := Kind,
      params := Params, result := Result} = E, Name, Meta) ->
    Callable = callable(E),
    #{name => case Callable of true -> Name; _ -> undefined end,
      export => Export, interface => Iface, func => Func, kind => Kind,
      params => Params, result => Result, callable => Callable,
      meta => maps:get(Name, Meta, maps:get(Export, Meta, #{}))}.

tool_name(#{interface := none, func := Func}) ->
    valid_name(Func);
tool_name(#{interface := Iface, func := Func}) ->
    [Local | _] = binary:split(lists:last(binary:split(Iface, <<"/">>, [global])),
                               <<"@">>),
    valid_name(<<Local/binary, "_", Func/binary>>).

valid_name(Name) ->
    case re:run(Name, ?NAME_RE, [{capture, none}]) of
        match -> Name;
        nomatch -> undefined
    end.

callable(#{kind := Kind}) when Kind =/= func -> {false, resource};
callable(#{async := true}) -> {false, async};
callable(#{result := {named, _}}) -> {false, named_results};
callable(#{params := Params, result := Result}) ->
    case lists:any(fun has_handle/1, [Result | [D || {_, D} <- Params]]) of
        true -> {false, handle};
        false -> true
    end.

%% Whether a type holds a value that only means something inside one instance.
has_handle({own, _}) -> true;
has_handle({borrow, _}) -> true;
has_handle(handle) -> true;
has_handle({stream, _}) -> true;
has_handle({future, _}) -> true;
has_handle(error_context) -> true;
has_handle({list, D}) -> has_handle(D);
has_handle({option, D}) -> has_handle(D);
has_handle({record, Fs}) -> lists:any(fun({_, D}) -> has_handle(D) end, Fs);
has_handle({tuple, Ds}) -> lists:any(fun has_handle/1, Ds);
has_handle({variant, Cs}) -> lists:any(fun({_, D}) -> has_handle(D) end, Cs);
has_handle({result, O, E}) -> has_handle(O) orelse has_handle(E);
has_handle(_) -> false.

%%% ------------------------------------------------------------- observer ---

notify_load(undefined, _T0, _Result) ->
    ok;
notify_load(Observer, T0, Result) ->
    {Meta, M} = case Result of
                    {ok, #{digest := D, size := S}} ->
                        {#{digest => D, class => ok, kind => ok}, #{size => S}};
                    {error, #{class := C, kind := K}} ->
                        {#{digest => undefined, class => C, kind => K}, #{}}
                end,
    wasm_tools_call:observe(Observer, [wasm_tools, load, stop],
                            M#{duration => erlang:monotonic_time() - T0}, Meta).

err(Class, Kind, Msg, Ctx) ->
    #{class => Class, kind => Kind, msg => Msg, ctx => Ctx}.
