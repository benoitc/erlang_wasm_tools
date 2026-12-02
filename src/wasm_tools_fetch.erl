-module(wasm_tools_fetch).
-moduledoc """
How a registry gets the bytes of a component you install from a URL or an OCI
registry.

wasm_tools makes no network request itself: it has no HTTP client and wants
none. You write a fetcher, a module with `fetch/2`, and start the registry
with `fetch => Module`; `wasm_tools:install/3` then accepts
`{url, URL}` and `{oci, Reference}` and asks your module for the bytes, in the
process that calls `install/3`. Without a fetcher those sources are refused
with `#{class := invalid, kind := no_fetcher}`.

`fetch(Source, Opts)` answers the bytes and what it learned on the way:
`source`, the source as it should be recorded (for example with the digest an
OCI tag resolved to), and `policy`, the policy a publisher shipped with the
component, if any, as its raw bytes. wasm_tools records the policy and never
applies it: what a component may reach is still only what you grant.
`Opts` is the `fetch_opts` given to `install/3`, `#{}` by default.

The bytes are checked as any others: against `sha256` when you give one, and
against the size limit.
""".

-export_type([source/0, info/0]).

-type source() :: {url, binary()} | {oci, binary()}.
-type info() :: #{source => term(), policy => binary()}.

-callback fetch(source(), Opts :: map()) ->
    {ok, binary(), info()} | {error, wasm_tools:error()}.
