# `z-json` Examples

10 self-contained real-world examples covering the Zig 0.17 API and the C11 C-ABI:

| # | File | Topic |
|---|---|---|
| 01 | `01_parse_api_response.zig` | Parse a REST API payload and safely read nested fields (`get`, `at`, `asInt`, `asFloat`, `asBool`, `isNull`) |
| 02 | `02_validate_webhook.zig` | Zero-heap ingress validation (`validateWithOptions`) rejecting malformed payloads before allocation |
| 03 | `03_config_loader.zig` | Map nested JSON configuration into typed Zig structs with defaults and bounds checks |
| 04 | `04_ndjson_log_processor.zig` | Stream-process NDJSON structured logs, filtering errors and computing latency stats |
| 05 | `05_pretty_print_and_minify.zig` | Compact SIMD `stringify`, `stringifyPretty`, and zero-alloc `{f}` formatting (`Document` & subtree `Value`) |
| 06 | `06_buffer_reuse_batch.zig` | High-throughput batch serialization reusing one `ArrayList(u8)` via `stringifyInto()` |
| 07 | `07_object_and_array_iteration.zig` | Dynamic traversal with `objectIterator()`, `arrayIterator()`, and `countNodes()` |
| 08 | `08_large_integers_and_floats.zig` | Exact `i64` min/max, `u64` up to `UINT64_MAX` (Snowflake IDs), and lossless float round-trip |
| 09 | `09_deep_nesting_and_wtf8.zig` | Deep nesting (`> 1024`) with `validateAlloc` + `parseWithOptions` and `strict_utf8 = false` WTF-8 surrogates |
| 10 | `10_c_abi_consumer.c` | Strict C11 (`-Wall -Wextra -Wpedantic -Werror`) program linking `libzjson.a` + `include/zjson.h` |

## Build & Run

```bash
# Build all 10 examples into zig-out/bin/
zig build examples

# Build and execute all 10 examples
zig build run-examples
```
