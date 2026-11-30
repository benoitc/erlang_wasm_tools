# Components copied from erlang_wasm

These seven components are copied unchanged from erlang_wasm's
`test/fixtures/component/` at commit `fea406d` (Apache-2.0, same author), with
their WIT. Their Rust sources and build script stay in erlang_wasm
(`scripts/build-component-fixture.sh`); copy them again from there if they change.

| file | what it gives the tests |
| --- | --- |
| `vectors.component.wasm` | one echo function per WIT value type |
| `counter.component.wasm` | an exported resource: constructor, method, destructor, so not callable per call |
| `hostcall.component.wasm` | an import of `example:host/clock` with flat arguments |
| `asyncval.component.wasm` | async functions over `future<u32>` and `stream<u8>`, not callable in 0.1 |
| `wasienv.component.wasm` | wasi:cli/environment: the variables, arguments and working directory the host gives |
| `wasitcp.component.wasm` | wasi:sockets TCP: `echo-to` connects to an address and port and echoes a message |
| `wasifs.component.wasm` | wasi:filesystem through the first preopened directory: read, list, write, remove |
