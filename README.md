# Z-JSON

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![RFC 8259](https://img.shields.io/badge/RFC_8259-100%25-brightgreen.svg)](https://datatracker.ietf.org/doc/html/rfc8259)
[![Dependencies](https://img.shields.io/badge/dependencies-0-blue.svg)](build.zig.zon)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

High-performance, **100% pure-Zig, zero-dependency** RFC 8259 JSON parser, flat-arena DOM (`Document`), zero-allocation validator, and C-ABI v1 library (`libzjson.{a,lib,so,dll}`) — part of the [z-*](https://github.com/carlos-sweb) micro-library ecosystem.

Engineered from scratch to compete head-to-head with **`yyjson` (C)** and **`sonic-rs` (Rust)**: **up to 4.18 GB/s parse and 9.94 GB/s stringify** (see [docs/BENCHMARKS.md](docs/BENCHMARKS.md)).

## Architecture

- **Zero external dependencies**: `.dependencies = .{}` in `build.zig.zon`; zero libc in static builds.
- **100% RFC 8259 compliant**: strict UTF-8 (§8.1) by default (`ParseOptions.strict_utf8 = true`), with opt-in `strict_utf8 = false` for WTF-8 lone surrogates.
- **Single contiguous allocation** per `Document`: `[input copy (+32 B zero pad) | 16-byte pre-order Node tape]`. Free the entire document in O(1) with `doc.deinit()`.
- **Portable `@Vector(32, u8)` SIMD** structural & string scanner (`simd.zig`), single-pass SWAR + Eisel-Lemire number parser (`number_parse.zig`), and zero-allocation Schubfach float formatter (`number_fmt.zig`).
- **Zero-heap `validate(text)`** using a 128-byte bit-packed stack (1,024 nesting levels).
- **Hardened C-ABI v1 (`include/zjson.h`)** with O(1) tape iteration, compact SIMD stringify, and pretty-print.

## Performance Snapshot (Zig vs C `yyjson` vs Rust `sonic-rs`)

Best of 10 interleaved rounds on Intel Core i3-10100F (`x86_64_v3`, AVX2):

| Benchmark | `z-json` (Zig) | `yyjson` (C) | `sonic-rs` (Rust) |
|---|---:|---:|---:|
| `twitter_like` parse | **1,390 MB/s** | 1,369 MB/s | 1,155 MB/s |
| `canada_like` parse | **687 MB/s** | 769 MB/s | 494 MB/s |
| `strings_clean` parse | **4,180 MB/s** | 2,664 MB/s | 5,244 MB/s |
| `twitter_like` stringify | **2,796 MB/s** | 2,548 MB/s | 998 MB/s |
| `citm_like` stringify | **1,971 MB/s** | 2,008 MB/s | 692 MB/s |
| `strings_clean` stringify | **9,941 MB/s** | 10,937 MB/s | 3,954 MB/s |
| `small_api` stringify latency | **144 ns** | 133 ns | 448 ns |

### Reproduce Benchmarks

```sh
bash bench/compare/prepare.sh
node bench/compare/run.mjs 10
```

## Usage (Zig)

```zig
const std = @import("std");
const zjson = @import("zjson");

pub fn example(allocator: std.mem.Allocator, input: []const u8) !void {
    // Zero-heap RFC 8259 validation
    try zjson.validate(input);

    // Single-allocation flat-arena DOM
    var doc = try zjson.parse(allocator, input);
    defer doc.deinit();

    const root = doc.root();
    if (root.get("name")) |name| {
        _ = name.asString().?;
    }

    // O(1) sibling jumps across arrays/objects
    if (root.get("items")) |items| {
        var it = items.arrayIterator();
        while (it.next()) |item| {
            _ = item.asInt();
        }
    }

    // Compact SIMD stringify or pretty-print
    const compact = try doc.stringify(allocator);
    defer allocator.free(compact);

    const pretty = try doc.stringifyPretty(allocator, 2);
    defer allocator.free(pretty);
}
```

## Usage (C11 / FFI)

```c
#include "zjson.h"

ZJsonDocument *doc = zjson_parse(src, len);
size_t root = zjson_doc_root(doc);
size_t name = zjson_object_get(doc, root, "name", 4);
zjson_str_t s = zjson_node_str(doc, name);
zjson_str_t out = zjson_stringify(doc, 2);
zjson_string_free(out);
zjson_free(doc);
```

## Build & Release

```sh
zig build test                                    # Zig unit + RFC 8259 + C11 ABI tests
zig build lib -Dlinkage=static -Doptimize=ReleaseFast
zig build lib -Dlinkage=dynamic -Doptimize=ReleaseFast
bash scripts/build-release.sh                     # 9 static + 5 dynamic targets
```
