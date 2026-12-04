# Install components

This page shows how to install components into a registry so they come back
after a restart, and how to change what one may reach while it is loaded. Read
it when you build a host: a service that keeps a set of components as tools,
adds and removes them while it runs, and grants each only what it needs, as
Wassette does. To load a component for your own code, [Call a
component](call-a-component.md) is enough.

An installed component has an id. Its tools are named `Id_tool`, so two
components never collide, and a store keeps its bytes and what it was granted.

## Install one

<!-- check: run -->
```erlang
{ok, _} = application:ensure_all_started(wasm_tools),
Store = filename:join("_build", "install_doc"),
_ = file:del_dir_r(Store),
{ok, Host} = wasm_tools:start_link(#{store => {wasm_tools_store_dir, #{dir => Store}}}),
unlink(Host),
{ok, #{id := <<"calculator">>}} =
    wasm_tools:install(Host, {file, "test/fixtures/component/calculator.component.wasm"}, #{}),
wasm_tools:call(Host, <<"calculator_add">>, #{<<"a">> => 20, <<"b">> => 22}).
%% => {ok, 42}
```

- The id comes from the file name, without `.wasm` (and `.component` before
  it). Give `id` to choose it; an id is 1 to 32 of `a-z`, `0-9`, `_` and `-`.
- `install/3` takes the options of `load/2` (`capabilities`, `limits`, `meta`,
  `sha256`, `snapshot`) and of `add/3` (`exports`). With `snapshot => true` the
  image is taken again at each start and after each grant.
- An id already installed is refused; `replace => true` replaces it, under the
  same tool names.
- Without `store`, a registry keeps its components for its own life only.

## Get them back after a restart

<!-- check: run -->
```erlang
ok = wasm_tools:stop(Host),
{ok, Host2} = wasm_tools:start_link(#{store => {wasm_tools_store_dir, #{dir => Store}}}),
unlink(Host2),
[Id || #{id := Id} <- element(2, wasm_tools:components(Host2))].
%% => [<<"calculator">>]
```

- The store keeps `Id.wasm` and `Id.term`, readable by the node's user only.
  A component that no longer loads is left out, and your observer hears of it;
  with `strict => true`, the registry does not start.
- To keep components elsewhere, a database for one, implement
  `wasm_tools_store`.

## Change what a component may reach

<!-- check: run -->
```erlang
{ok, _} = wasm_tools:install(Host2, {file, "test/fixtures/component/erlang_wasm/wasienv.component.wasm"},
                             #{id => <<"env">>}),
{ok, []} = wasm_tools:call(Host2, <<"env_env">>, #{}),
{ok, _} = wasm_tools:grant(Host2, <<"env">>, {env, <<"MODE">>, <<"test">>}),
wasm_tools:call(Host2, <<"env_env">>, #{}).
%% => {ok, [{<<"MODE">>, <<"test">>}]}
```

| grant | revoke |
| --- | --- |
| `{filesystem, Guest, HostDir, read_only \| read_write}` | `{filesystem, Guest}` |
| `{env, Name, Value}` | `{env, Name}` |
| `{config, Key, Value}` | `{config, Key}` |
| `{http, Host}` | `{http, Host}` |
| `{network, Grant}` | `network` |
| `{limits, Limits}` | `limits` |

- The next call has the change; a call already running keeps what it started
  with. Nothing is decoded or compiled again.
- `reset/2` takes everything back. `policy/2` reads what a component has.
- A revoke that leaves the component without an import it needs, such as the
  last `config` value of a component that reads `wasi:config/store`, is
  refused with `kind := missing_import`, and the component keeps what it had.
- The change is stored, and your observer gets `[wasm_tools, policy, changed]`.

## Bound what can be granted

A registry's `ceiling` is the most any install or grant may give. Set one when
grants come from somewhere you trust less than your own code, such as an
administrator's tool or an MCP client.

<!-- check: run -->
```erlang
{ok, Bounded} = wasm_tools:start_link(#{ceiling => #{env => [<<"MODE">>],
                                                    http => [<<"*.example.org">>]}}),
unlink(Bounded),
{ok, _} = wasm_tools:install(Bounded, {file, "test/fixtures/component/erlang_wasm/wasienv.component.wasm"},
                             #{id => <<"env">>}),
{ok, _} = wasm_tools:grant(Bounded, <<"env">>, {http, <<"api.example.org">>}),
{error, #{kind := beyond_ceiling}} =
    wasm_tools:grant(Bounded, <<"env">>, {http, <<"api.other.com">>}),
wasm_tools:grant(Bounded, <<"env">>, {env, <<"SECRET">>, <<"x">>}).
%% => {error, #{class := invalid, kind := beyond_ceiling}}
```

- A key the ceiling leaves out allows nothing of that kind: here no mount, no
  network grant, and no variable but `MODE`. `limits` gives maxima; keys a
  component's limits leave out count at their `untrusted` value.
- The registry keeps the components it restores within the ceiling too, so
  lowering it applies at the next start.
- A host directory with a `..` segment is never inside the ceiling's
  directories.
- The [MCP management tools](mcp.md#let-clients-load-components-and-grant-them)
  need a ceiling: it is what keeps a client's grants in bounds.

## Install from a URL or an OCI registry

wasm_tools makes no network request. Write a fetcher, a module with
`fetch/2` (`wasm_tools_fetch`), and start the registry with `fetch => Module`:
`install/3` then takes `{url, URL}` and `{oci, Reference}`, and asks your
module for the bytes. An OCI reference gets its id as Wassette gives it: the
repository, `/` made `_` (`ghcr.io/microsoft/time-server-js:latest` is
`microsoft_time-server-js`). A policy the publisher shipped is recorded, as
`publisher_policy`, and never applied.

## Provision a list

`provision/3` installs a list of entries, each a map with `source` and the
options of `install/3`, replacing what is there under the same id: what a host
does at start from its own manifest.

<!-- check: run -->
```erlang
{ok, #{installed := Installed, failed := []}} =
    wasm_tools:provision(Host2, [#{source => {file, "test/fixtures/component/calculator.component.wasm"}},
                                 #{source => {file, "test/fixtures/component/erlang_wasm/wasienv.component.wasm"},
                                   id => <<"env">>,
                                   capabilities => #{env => #{<<"MODE">> => <<"prod">>}}}],
                         #{on_error => continue}),
Installed.
%% => [<<"calculator">>, <<"env">>]
```

- `on_error => stop`, the default, ends at the first entry that fails and
  answers `kind := provisioning_failed`, with the report so far in `ctx`.
- erlang_wasm loads at most 50 modules a second on a node; an entry it refuses
  for that waits for the next second, up to five seconds, rather than fail.

<!-- check: run -->
```erlang
ok = wasm_tools:uninstall(Host2, <<"env">>),
ok = wasm_tools:stop(Host2), ok = wasm_tools:stop(Bounded).
```
