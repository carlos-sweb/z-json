#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CMP="$ROOT/bench/compare"
DEPS="$CMP/.deps"
BIN="$CMP/bin"
CORPUS="$CMP/corpus"

mkdir -p "$DEPS" "$BIN"

echo "== 1/5 Generate deterministic corpora"
node "$CMP/gen_corpus.mjs" "$CORPUS"

echo "== 2/5 Fetch & build yyjson (C, -O3 -march=native)"
if [ ! -d "$DEPS/yyjson" ]; then
  git clone --depth 1 https://github.com/ibireme/yyjson.git "$DEPS/yyjson"
fi
gcc -O3 -march=native -DNDEBUG \
  -I"$DEPS/yyjson/src" \
  "$CMP/c_yyjson/yyjson_bench.c" "$DEPS/yyjson/src/yyjson.c" \
  -o "$BIN/yyjson_bench"

echo "== 3/5 Fetch & build simdjson (C++, -O3 -march=native)"
if [ ! -d "$DEPS/simdjson" ]; then
  git clone --depth 1 https://github.com/simdjson/simdjson.git "$DEPS/simdjson"
fi
g++ -O3 -std=c++17 -march=native -DNDEBUG \
  -I"$DEPS/simdjson/singleheader" \
  "$CMP/cpp_simdjson/simdjson_bench.cpp" "$DEPS/simdjson/singleheader/simdjson.cpp" \
  -o "$BIN/simdjson_bench"

echo "== 4/5 Build sonic-rs (Rust SIMD, release + LTO + target-cpu=native)"
( cd "$CMP/rust_sonic" && RUSTFLAGS="-C target-cpu=native" cargo build --release )
cp "$CMP/rust_sonic/target/release/sonic_bench" "$BIN/sonic_bench"

echo "== 5/5 Build z-json (Zig 0.17, ReleaseFast, x86_64_v3)"
( cd "$ROOT" && zig build xbench -Doptimize=ReleaseFast -Dcpu=x86_64_v3 )
cp "$ROOT/zig-out/bin/zjson_xbench" "$BIN/zjson_xbench"

echo "== All benchmark binaries ready in $BIN"
ls -lh "$BIN"
