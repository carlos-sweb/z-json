# Z-JSON

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![API docs](https://img.shields.io/badge/API-Zig_docs-blue.svg)](https://carlos-sweb.github.io/z-json/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

High-performance, **100% pure-Zig** SIMD JSON parser, flat-arena DOM (`Document`), zero-allocation validator, and `z-value` `JSValue` bridge in Zig 0.17.0 — part of the [z-*](https://github.com/carlos-sweb) micro-library ecosystem.

Engineered from scratch to compete head-to-head with `yyjson` (C), `simdjson` (C++), and `sonic-rs` (Rust): **up to 4.18 GB/s parse and 9.94 GB/s stringify** (see [docs/BENCHMARKS.md](docs/BENCHMARKS.md)).

## Architecture

`z-json` exposes two complementary layers built on the same portable `@Vector(32, u8)` SIMD scanner, single-pass SWAR + Eisel-Lemire number parser, and zero-allocation Schubfach float formatter:

1. **Flat-Arena Layer (`Document`, `Value`, `validate`)** — designed first and foremost for Zig applications:
   - **Single contiguous allocation** per `Document`: `[input copy (+32 B zero pad) | 16-byte pre-order Node tape]`. Free the entire document in O(1) with one `doc.deinit()`.
   - **Zero-stack iterative parser** (ancestor offsets stored in-place inside open container headers; immune to stack overflow with configurable `ParseOptions.max_depth`).
   - **In-situ string unescaping** and `FLAG_CLEAN_ASCII` / no-escape tagging so clean ASCII & UTF-8 strings serialize via direct inline AVX2 copies.
   - **Zero-heap `validate(text)`** using a bit-packed stack (128 bytes for 1,024 nesting levels).
   - **Optional strict UTF-8 mode** (`ParseOptions.strict_utf8 = true`) alongside default WTF-8 lone-surrogate compatibility.
2. **Mutable `z-value` Bridge (`parse`, `stringify`, `Document.toJSValue`)** — drop-in compatibility for consumers operating on `z-value`'s `JSValue`:
   - Fully iterative `labeled switch` parser and serializer (`JSONError.DepthExceeded`).
   - Duplicate object keys free overwritten values cleanly (zero leaks).
   - Zero-allocation `ZObject` fast-path enumeration (with automatic fallback to ECMA-262 `OrdinaryOwnPropertyKeys` ordering when numeric array-index keys are present).
   - Cycle detection (`JSONError.CircularStructure`), `TypedArray`, `Date`, `BigInt`, and `undefined`/`symbol`/`function` semantics preserved.

## Quick Performance Snapshot

Best of 10 interleaved rounds on Intel Core i3-10100F (`x86_64_v3`, AVX2). Full tables and methodology in [docs/BENCHMARKS.md](docs/BENCHMARKS.md):

| Benchmark | `zjson_doc` (Zig) | `yyjson` (C) | `simdjson` (C++) | `sonic-rs` (Rust) | `V8` (Node) |
|---|---:|---:|---:|---:|---:|
| `twitter_like` parse | **1,390 MB/s** | 1,369 MB/s | 1,474 MB/s | 1,155 MB/s | 249 MB/s |
| `canada_like` parse | **687 MB/s** | 769 MB/s | 632 MB/s | 494 MB/s | 156 MB/s |
| `strings_clean` parse | **4,180 MB/s** | 2,664 MB/s | 4,731 MB/s | 5,244 MB/s | 1,047 MB/s |
| `twitter_like` stringify | **2,796 MB/s** | 2,548 MB/s | 661 MB/s | 998 MB/s | 557 MB/s |
| `citm_like` stringify | **1,971 MB/s** | 2,008 MB/s | 1,027 MB/s | 692 MB/s | 383 MB/s |
| `strings_clean` stringify | **9,941 MB/s** | 10,937 MB/s | 3,512 MB/s | 3,954 MB/s | 2,948 MB/s |
| `small_api` stringify latency | **144 ns** | 133 ns | 285 ns | 448 ns | 425 ns |

### Reproduce Locally

Requires `zig` (0.17.0+), `gcc`, `g++`, `cargo`, `node`, and `git`:

```sh
git clone https://github.com/carlos-sweb/z-json.git
cd z-json
bash bench/compare/prepare.sh
node bench/compare/run.mjs 10
```

`prepare.sh` generates the deterministic corpora, clones and builds `yyjson`, `simdjson`, `sonic-rs`, and `zjson_xbench` locally under `bench/compare/` (ignored by Git), and `run.mjs` runs 10 interleaved rounds with node-count checksum verification across every engine.

## Usage

### 1. Fast Flat-Arena `Document` (Recommended for Zig)

```zig
const std = @import("std");
const zjson = @import("zjson");

pub fn example(allocator: std.mem.Allocator, input: []const u8) !void {
    // Zero-heap syntax check
    try zjson.validate(input);

    // Single-allocation flat DOM
    var doc = try zjson.Document.parse(allocator, input);
    defer doc.deinit();

    const root = doc.root();
    if (root.get("name")) |name| {
        const s = name.asString().?;
        _ = s;
    }

    // Iterate arrays / objects with O(1) sibling jumps
    if (root.get("items")) |items| {
        var it = items.arrayIterator();
        while (it.next()) |item| {
            _ = item.asInt();
        }
    }

    // Fast compact serialization (or doc.stringifyInto(allocator, &buf) to reuse memory)
    const compact = try doc.stringify(allocator);
    defer allocator.free(compact);

    // Optional: materialize into a mutable z-value JSValue tree
    var js_val = try doc.toJSValue(allocator);
    defer js_val.deinit();
}
```

### 2. Mutable `JSValue` API (`z-value` ecosystem)

```zig
const zjson = @import("zjson");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

var obj = try JSValue.newObject(allocator);
defer obj.deinit();
try obj.asObject().value.set("name", try JSValue.newString(allocator, "z-json"));
try obj.asObject().value.set("version", JSValue.fromNumber(2.0));

const text = try zjson.stringify(allocator, obj);
defer allocator.free(text);
// text == "{\"name\":\"z-json\",\"version\":2}"

var parsed = try zjson.parse(allocator, text);
defer parsed.deinit();
```

### Options & Error Set

- **`ParseOptions`**: `{ max_depth: u32 = 1024, strict_utf8: bool = false }`.
- **`JSONError`**: `UnexpectedToken`, `UnexpectedEnd`, `InvalidNumber`, `InvalidString`, `TrailingData`, `DepthExceeded`, `Unserializable`, `CircularStructure`, `OutOfMemory`.

## Dependencies & Testing

Requires Zig 0.17.0 or newer. Pure Zig with zero libc dependency (`z-number` is no longer required).

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
```

## API Documentation

[Browse the generated Zig API documentation](https://carlos-sweb.github.io/z-json/).

Generate locally:

```sh
zig build docs
python3 -m http.server 8000 --directory zig-out/docs
```

## License

MIT
