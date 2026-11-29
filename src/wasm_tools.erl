-module(wasm_tools).
-moduledoc """
Load WebAssembly components and call their exports as tools.

You give `wasm_tools` a component, the `.wasm` file a Component Model toolchain
builds (`cargo build --target wasm32-wasip2`, `wasm-tools component new`, and
others). It reads the component's own types, so you never write a signature:
each exported function becomes a tool you call with native Erlang values, and
that you can describe with a JSON Schema or expose through MCP.

Use it instead of erlang_wasm's `wasm_component` directly when you want the
types read for you, a fresh instance per call with a deadline and a cancel,
capabilities granted by name, or several components managed together. Use
`wasm_component` when you need the instance itself: resources across calls,
streams, or control over instantiation.

The design is in `docs/design.md`.
""".
