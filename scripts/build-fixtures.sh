#!/usr/bin/env bash
# Build the test components in test/fixtures/component/ from their Rust sources.
# The built .component.wasm files are committed; run this after changing a
# source or a WIT file, then commit both.
#
# Two kinds, as in erlang_wasm's scripts/build-component-fixture.sh:
#   wasip2   -- built for wasm32-wasip2 with plain cargo, as a developer would.
#               The linker keeps only the WASI imports the code uses.
#     calculator   add, multiply over s32 (uses no WASI, so imports nothing)
#     http_client  fetch over outbound wasi:http (imports wasi:http, io, cli,
#                  clocks at 0.2.12)
#   bare     -- built for wasm32-unknown-unknown and wrapped with
#               `wasm-tools component new`: imports only what the WIT declares.
#     data_transform  records, variants, enums, flags, options, results,
#                     tuples, list<u8>, char, 64-bit integers
#     multi_iface     two versioned interfaces and a world function
#     iface_conflict  two interfaces both named `ops`
#     custom_host     imports example:app/kv from the host
#     limits          spin, forever, grow, boom, bump
#
# Needs rustup's wasm32-wasip2 and wasm32-unknown-unknown targets and the
# wasm-tools CLI (1.256.0 when written).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
src="$here/test/fixtures/component"
target="$src/target"

rustup target add wasm32-wasip2 wasm32-unknown-unknown >/dev/null 2>&1 || true

wasip2=(calculator http_client)
bare=(data_transform multi_iface iface_conflict custom_host limits)

for name in "${wasip2[@]}"; do
  ( cd "$src" && cargo build --release -p "$name" --target wasm32-wasip2 )
  out="$src/$name.component.wasm"
  cp "$target/wasm32-wasip2/release/$name.wasm" "$out"
  wasm-tools validate --features component-model "$out"
  echo "built $out"
done

for name in "${bare[@]}"; do
  ( cd "$src" && cargo build --release -p "$name" --target wasm32-unknown-unknown )
  core="$target/wasm32-unknown-unknown/release/$name.wasm"
  out="$src/$name.component.wasm"
  wasm-tools component new "$core" -o "$out"
  wasm-tools validate --features component-model "$out"
  echo "built $out"
done
