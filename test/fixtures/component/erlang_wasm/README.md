# Components copied from erlang_wasm

These eight components are copied unchanged from erlang_wasm's
`test/fixtures/component/` (Apache-2.0, same author), with their WIT: seven at
commit `fea406d`, and `configget` at the 0.17.0 release (`e0ed91a`), with its
text source. The Rust sources and build scripts stay in erlang_wasm
(`scripts/build-component-fixture.sh`, and
`scripts/build-wat-component-fixtures.sh` for `configget`); copy them again
from there if they change.

| file | what it gives the tests |
| --- | --- |
| `vectors.component.wasm` | one echo function per WIT value type |
| `counter.component.wasm` | an exported resource: constructor, method, destructor, so not callable per call |
| `hostcall.component.wasm` | an import of `example:host/clock` with flat arguments |
| `asyncval.component.wasm` | async functions over `future<u32>` and `stream<u8>`, not callable in 0.1 |
| `wasienv.component.wasm` | wasi:cli/environment: the variables, arguments and working directory the host gives |
| `wasitcp.component.wasm` | wasi:sockets TCP: `echo-to` connects to an address and port and echoes a message |
| `wasifs.component.wasm` | wasi:filesystem through the first preopened directory: read, list, write, remove |
| `configget.component.wasm` | wasi:config/store 0.2.0-rc.1: `present` reads `hello`, `missing` reads a key never given; 1 for a value, 0 for none |
