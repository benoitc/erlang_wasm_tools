-module(wasm_tools_store).
-moduledoc """
Where a registry keeps the components you install, so they come back after a
restart.

You need this when you write your own store, to keep components in a database
or an object store; `wasm_tools_store_dir` keeps them in a directory and is
what most applications use. A registry started with
`store => {Module, Opts}` calls these four callbacks, always from its own
process, with the `Opts` you gave:

- `list(Opts)`: the ids of the stored components.
- `get(Id, Opts)`: one component: its `bytes` and its `meta`.
- `put(Id, Entry, Opts)`: store a component, or only its `meta` when `Entry`
  has no `bytes` (a grant changes the meta, never the bytes).
- `delete(Id, Opts)`: forget it. Deleting what is not there is `ok`.

`meta` is a map of plain Erlang terms: the source, the digest, when it was
installed, its capabilities and limits, its `meta` (titles and descriptions)
and the exports picked. Capabilities can hold the values of environment
variables and configuration keys, so a store must keep them where only the
node's user can read them.

A failing callback answers `{error, Reason}`; the registry turns it into
`#{class := store, kind := store_failed}` and changes nothing it has not
stored.
""".

-export_type([entry/0, id/0]).

-type id() :: binary().
-type entry() :: #{meta := map(), bytes => binary()}.

-callback list(Opts :: term()) -> {ok, [id()]} | {error, term()}.
-callback get(id(), Opts :: term()) -> {ok, entry()} | {error, term()}.
-callback put(id(), entry(), Opts :: term()) -> ok | {error, term()}.
-callback delete(id(), Opts :: term()) -> ok | {error, term()}.
