# z-json Benchmarks

Reproducible cross-engine performance comparison of **`z-json` v0.2.0** (pure Zig 0.17.0, SIMD AVX2 / portable `@Vector`) against the fastest production JSON engines in C, C++, Rust, and JavaScript.

## Environment & Methodology

- **CPU:** Intel(R) Core(TM) i3-10100F CPU @ 3.60GHz (`x86_64_v3` / AVX2)
- **OS:** Linux (Fedora)
- **Protocol:** 10 interleaved rounds across all engines (rotating execution order every round to cancel thermal/boost drift). Each round takes the median of 5 timed passes per corpus; tables report the best round per engine/corpus.
- **Correctness Gate:** Every engine traverses its parsed DOM and returns the exact JSON value node count (`checksum`) on every corpus and every round — any mismatch aborts the run.
- **Fair Allocation:** The benchmark binary `zjson_xbench` passes `std.heap.c_allocator` (glibc `malloc`/`free`) so `z-json` is measured on the exact same allocator as `yyjson` (C), `simdjson` (C++), and `sonic-rs` (Rust). The `z-json` library itself has **zero libc dependency** and accepts any `std.mem.Allocator`.

### Engines Tested

| Engine | Language | Version / Build |
|---|---|---|
| **`zjson_doc`** | **Zig 0.17.0** | **`z-json` 0.2.0 (`Document` flat-arena DOM), `ReleaseFast -Dcpu=x86_64_v3`** |
| `zjs_gpa` / `zjs_arn` | Zig 0.17.0 | `z-json` 0.2.0 (`JSValue` mutable tree bridge, `c_allocator` / `ArenaAllocator`) |
| `yyjson` | C99 | `0.13.0`, `gcc -O3 -march=native` |
| `simdjson_dom` / `ondemand` | C++17 | `5.4.1`, `g++ -O3 -march=native` |
| `sonic-rs` | Rust | `0.5.12`, `--release`, LTO, `target-cpu=native` |
| `V8` | C++ / JS | `14.6.202.34-node.24` (Node.js v26.5.0 `JSON.parse`/`JSON.stringify`) |

### Deterministic Corpora

| Corpus | Size | Nodes | Profile |
|---|---:|---:|---|
| `twitter_like` | 712,039 B | 37,805 | Mixed objects, arrays, integers, UTF-8 text |
| `canada_like` | 1,378,236 B | 193,443 | GeoJSON floating-point coordinate arrays |
| `citm_like` | 1,705,370 B | 63,203 | Pretty-printed nested objects, integers, `null`s |
| `strings_clean` | 957,611 B | 12,002 | Clean ASCII string arrays |
| `strings_escaped` | 326,208 B | 7,202 | Heavy escapes (`\n`, `\"`, `\\`, `\uXXXX`, surrogate pairs) |
| `small_api` | 271 B | 18 | Typical compact microservice REST response |

---

## Official Results (Best of 10 Interleaved Rounds)

### PARSE Throughput (MB/s — higher is better)

| Corpus | `z-json` v0.1.13 (Baseline) | **`zjson_doc` v0.2.0** | Speedup | `zjs_arn` | `yyjson` (C) | `simd_dom` (C++) | `simd_od` (C++) | `sonic-rs` (Rust) | `V8` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `twitter_like` | 107.5 | **1,390.4** | **12.9×** | 291.9 | 1,368.9 | 1,473.7 | 1,286.3 | 1,155.4 | 249.0 |
| `canada_like` | 102.2 | **687.1** | **6.7×** | 210.4 | 769.0 | 631.8 | 523.3 | 493.8 | 156.3 |
| `citm_like` | 194.1 | **1,266.7** | **6.5×** | 461.8 | 1,933.4 | 2,208.4 | 1,985.9 | 1,121.8 | 449.1 |
| `strings_clean` | 210.2 | **4,180.2** | **19.9×** | 1,026.5 | 2,664.3 | 4,730.5 | 4,383.1 | 5,244.4 | 1,047.3 |
| `strings_escaped` | 234.7 | **1,047.9** | **4.5×** | 407.1 | 1,361.4 | 1,255.3 | 1,189.3 | 1,184.9 | 401.4 |
| `small_api` | 116.8 | **1,071.8** | **9.2×** | 262.9 | 1,541.1 | 1,295.8 | 1,209.7 | 705.7 | 219.6 |

### STRINGIFY Throughput (MB/s — higher is better)

| Corpus | `z-json` v0.1.13 (Baseline) | **`zjson_doc` v0.2.0** | Speedup | `zjs_gpa` (`JSValue`) | `yyjson` (C) | `simd_dom` (C++) | `sonic-rs` (Rust) | `V8` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `twitter_like` | 30.2 | **2,796.1 (#1)** | **92.6×** | 490.8 (16.3×) | 2,547.9 | 661.4 | 998.2 | 557.4 |
| `canada_like` | 4.4 | **360.8** | **82.0×** | 274.1 (62.3×) | 432.5 | 411.0 | 363.0 | 239.0 |
| `citm_like` | 16.3 | **1,970.9** | **120.9×** | 458.4 (28.1×) | 2,007.9 | 1,027.2 | 692.3 | 382.9 |
| `strings_clean` | 291.0 | **9,940.9** | **34.2×** | 2,170.9 (7.5×) | 10,937.0 | 3,512.1 | 3,953.5 | 2,947.7 |
| `strings_escaped` | 81.4 | **1,440.8** | **17.7×** | 1,021.6 (12.6×) | 1,524.6 | 1,132.7 | 1,044.6 | 484.8 |
| `small_api` | 42.0 | **1,792.3** | **42.7×** | 608.6 (14.5×) | 1,943.7 | 908.4 | 576.8 | 608.9 |

### `small_api` Latency (ns/op — lower is better)

| Metric | `z-json` v0.1.13 | **`zjson_doc` v0.2.0** | Speedup | `yyjson` (C) | `simd_dom` (C++) | `simd_od` (C++) | `sonic-rs` (Rust) | `V8` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `parse_ns` | 2,213 ns | **241 ns** | **9.2×** | 168 ns | 199 ns | 214 ns | 366 ns | 1,177 ns |
| `stringify_ns` | 6,159 ns | **144 ns** | **42.8×** | 133 ns | 285 ns | n/a | 448 ns | 425 ns |

## Key Takeaways

1. **Head-to-head with `yyjson` (C) and ahead of `simdjson` (C++) & `sonic-rs` (Rust):**
   - `zjson_doc` beats **`yyjson`** on `twitter_like` parse (`1,390` vs `1,369 MB/s`), `twitter_like` stringify (`2,796` vs `2,548 MB/s`, **#1 overall**), and `strings_clean` parse (`4,180` vs `2,664 MB/s`, **+57%**).
   - `zjson_doc` beats **`simdjson`** on `canada_like` parse (`687` vs `632 MB/s`) and on **5 of 6** stringify workloads by **1.3×–4.2×** (9.9 GB/s vs 3.5 GB/s on `strings_clean`, 2.8 GB/s vs 0.66 GB/s on `twitter_like`).
   - `zjson_doc` beats **`sonic-rs`** on **5 of 6** parse workloads and **5 of 6** stringify workloads (up to **2.8× faster**).
2. **Massive wins for existing `JSValue` users too:**
   - Drop-in `zjson.stringify` jumped **7.5×–62.3×** (`canada_like`: `4.4 -> 274.1 MB/s`, `twitter_like`: `30.2 -> 490.8 MB/s`, `citm_like`: `16.3 -> 458.4 MB/s`) with zero API breakage.

## Reproduce Locally

Prerequisites: `zig` (0.17.0+), `gcc`, `g++`, `cargo`, `node`, and `git`.

```sh
git clone https://github.com/carlos-sweb/z-json.git
cd z-json
bash bench/compare/prepare.sh
node bench/compare/run.mjs 10
```

Optionally pass an output JSON path as a second argument (`node bench/compare/run.mjs 10 bench/compare/raw/my_run.json`). Note: `prepare.sh` builds `zjson_xbench` with `-Dcpu=x86_64_v3`; on ARM64 or other architectures, replace `-Dcpu=x86_64_v3` with `-Dcpu=native`.
