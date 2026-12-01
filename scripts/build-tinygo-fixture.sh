#!/usr/bin/env bash
# Build test/fixtures/component/data_transform_go.component.wasm, the
# data_transform world in Go, with TinyGo. The built component is committed;
# run this after changing main.go or the WIT, then commit both.
#
# Needs TinyGo 0.44.0 (it calls the wasm-tools CLI to make the component) and
# network access the first time: wit-bindgen-go v0.7.0 runs with `go run', and
# the bindings it generates import go.bytecodealliance.org/cm v0.3.0, pinned
# in go.sum. The WASI WIT comes from TinyGo's own install, at the version its
# runtime imports.
#
# Built with `-scheduler=none`: TinyGo's goroutine scheduler runs on every
# call to an export, and costs a call about 4 ms in erlang_wasm's interpreter.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
src="$here/test/fixtures/component/data_transform_go"
out="$here/test/fixtures/component/data_transform_go.component.wasm"
want="0.44.0"
command -v tinygo >/dev/null || { echo "tinygo not found" >&2; exit 1; }
got="$(tinygo version | awk '{print $3}')"
[ "$got" = "$want" ] || { echo "tinygo $got, want $want" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -R "$src/." "$tmp/"
cli="$(tinygo env TINYGOROOT)/lib/wasi-cli/wit"
mkdir -p "$tmp/wit/deps/cli"
cp -R "$cli/deps/." "$tmp/wit/deps/"
cp "$cli"/*.wit "$tmp/wit/deps/cli/"
rm -f "$tmp/wit/deps/cli/command.wit"
cd "$tmp"
go run go.bytecodealliance.org/cmd/wit-bindgen-go@v0.7.0 generate -o internal ./wit
tinygo build -target=wasip2 -scheduler=none -no-debug \
    --wit-package ./wit --wit-world transform -o "$out" .
wasm-tools validate --features component-model "$out"
echo "built $out ($(wc -c < "$out" | tr -d ' ') bytes)"
