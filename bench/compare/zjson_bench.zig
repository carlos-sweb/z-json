//! z-json benchmark harness for cross-engine comparison.
//!
//! Usage:
//!   zjson_xbench <corpus_dir> [--mode doc|gpa|arena]
//!
//! Outputs a single JSON object on stdout following the common benchmark protocol.

const std = @import("std");
const zjson = @import("zjson");
const zvalue = @import("zvalue");
const Allocator = std.mem.Allocator;
const JSValue = zvalue.JSValue;

const CASE_IDS = [_][]const u8{
    "twitter_like",
    "canada_like",
    "citm_like",
    "strings_clean",
    "strings_escaped",
    "small_api",
};

const Mode = enum { doc, gpa, arena };

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn countNodesJS(v: JSValue, gpa: Allocator) !u64 {
    return switch (v.unpack()) {
        .array => |box| blk: {
            var n: u64 = 1;
            for (box.value.toSlice()) |item| {
                n += try countNodesJS(item, gpa);
            }
            break :blk n;
        },
        .object => |box| blk: {
            var n: u64 = 1;
            const keys = try box.value.keys(gpa);
            defer gpa.free(keys);
            for (keys) |k| {
                n += try countNodesJS(box.value.get(k).?, gpa);
            }
            break :blk n;
        },
        else => 1,
    };
}

fn medianF64(samples: []f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return samples[samples.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Use glibc malloc/free via std.heap.c_allocator for apples-to-apples
    // comparison with yyjson (C), simdjson (C++), and sonic-rs (Rust).
    const gpa = std.heap.c_allocator;

    var args = init.minimal.args.iterate();
    _ = args.next();
    const corpus_dir = args.next() orelse "bench/compare/corpus";
    var mode: Mode = .doc;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode")) {
            const m = args.next() orelse "doc";
            if (std.mem.eql(u8, m, "doc")) mode = .doc else if (std.mem.eql(u8, m, "arena")) mode = .arena else mode = .gpa;
        }
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    const eng_name: []const u8 = switch (mode) {
        .doc => "zjson_doc",
        .arena => "zjson_arena",
        .gpa => "zjson_gpa",
    };
    try w.print("{{\"engine\":\"{s}\",\"version\":\"0.2.0\",\"cases\":{{", .{eng_name});

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    for (CASE_IDS, 0..) |cid, idx| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ corpus_dir, cid });
        defer gpa.free(path);
        const input = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
        defer gpa.free(input);

        const is_small = input.len < 4096;
        var checksum: u64 = 0;
        var stringify_bytes: usize = 0;
        var parse_samples: [5]f64 = undefined;
        var str_samples: [5]f64 = undefined;

        if (mode == .doc) {
            // Identical iteration counts to yyjson_bench.c for apples-to-apples timing.
            const parse_iters: usize = if (is_small) 40_000 else if (input.len < 800_000) 60 else 25;
            const str_iters: usize = if (is_small) 40_000 else if (input.len < 800_000) 60 else 25;

            var warm_doc = try zjson.Document.parse(gpa, input);
            defer warm_doc.deinit();
            checksum = warm_doc.root().countNodes();
            const warm_out = try warm_doc.stringify(gpa);
            stringify_bytes = warm_out.len;
            gpa.free(warm_out);

            for (&parse_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..parse_iters) |_| {
                    var d = try zjson.Document.parse(gpa, input);
                    std.mem.doNotOptimizeAway(d.nodes.ptr);
                    d.deinit();
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(parse_iters));
            }

            for (&str_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..str_iters) |_| {
                    const s = try warm_doc.stringify(gpa);
                    std.mem.doNotOptimizeAway(s.ptr);
                    gpa.free(s);
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(str_iters));
            }
        } else {
            const parse_iters: usize = if (is_small) 8_000 else if (input.len < 800_000) 10 else 5;
            const str_iters: usize = if (is_small) 20_000 else if (input.len < 800_000) 20 else 10;

            var warmup_val = try zjson.parse(gpa, input);
            defer warmup_val.deinit();
            checksum = try countNodesJS(warmup_val, gpa);
            const warm_out = try zjson.stringify(gpa, warmup_val);
            stringify_bytes = warm_out.len;
            gpa.free(warm_out);

            for (&parse_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..parse_iters) |_| {
                    if (mode == .arena) {
                        const v = try zjson.parse(arena_inst.allocator(), input);
                        std.mem.doNotOptimizeAway(v);
                        _ = arena_inst.reset(.retain_capacity);
                    } else {
                        var v = try zjson.parse(gpa, input);
                        std.mem.doNotOptimizeAway(v);
                        v.deinit();
                    }
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(parse_iters));
            }

            for (&str_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..str_iters) |_| {
                    if (mode == .arena) {
                        const s = try zjson.stringify(arena_inst.allocator(), warmup_val);
                        std.mem.doNotOptimizeAway(s.ptr);
                        _ = arena_inst.reset(.retain_capacity);
                    } else {
                        const s = try zjson.stringify(gpa, warmup_val);
                        std.mem.doNotOptimizeAway(s.ptr);
                        gpa.free(s);
                    }
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(str_iters));
            }
        }

        const parse_ns = medianF64(&parse_samples);
        const parse_mbps = (@as(f64, @floatFromInt(input.len)) / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        const str_ns = medianF64(&str_samples);
        const str_mbps = (@as(f64, @floatFromInt(stringify_bytes)) / (1024.0 * 1024.0)) / (str_ns / 1e9);

        if (idx != 0) try w.writeAll(",");
        try w.print(
            "\"{s}\":{{\"bytes\":{d},\"parse_mbps\":{d:.2},\"parse_ns\":{d:.1},\"stringify_mbps\":{d:.2},\"stringify_ns\":{d:.1},\"stringify_bytes\":{d},\"checksum\":{d}}}",
            .{ cid, input.len, parse_mbps, parse_ns, str_mbps, str_ns, stringify_bytes, checksum },
        );
    }

    try w.writeAll("}}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}
