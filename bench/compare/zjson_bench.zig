//! z-json benchmark harness for cross-engine comparison (Zig vs C yyjson vs Rust sonic-rs).
//!
//! Usage:
//!   zjson_xbench <corpus_dir>
//!
//! Outputs a single JSON object on stdout following the common benchmark protocol.

const std = @import("std");
const zjson = @import("zjson");

const CASE_IDS = [_][]const u8{
    "twitter_like",
    "canada_like",
    "citm_like",
    "strings_clean",
    "strings_escaped",
    "small_api",
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn medianF64(samples: []f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return samples[samples.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Use glibc malloc/free via std.heap.c_allocator for apples-to-apples
    // comparison with yyjson (C) and sonic-rs (Rust).
    const gpa = std.heap.c_allocator;

    var args = init.minimal.args.iterate();
    _ = args.next();
    const corpus_dir = args.next() orelse "bench/compare/corpus";

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try w.print("{{\"engine\":\"zjson\",\"version\":\"{s}\",\"cases\":{{", .{zjson.version});

    for (CASE_IDS, 0..) |cid, idx| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ corpus_dir, cid });
        defer gpa.free(path);
        const input = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
        defer gpa.free(input);

        const is_small = input.len < 4096;
        const parse_iters: usize = if (is_small) 40_000 else if (input.len < 800_000) 60 else 25;
        const str_iters: usize = if (is_small) 40_000 else if (input.len < 800_000) 60 else 25;

        var warm_doc = try zjson.Document.parse(gpa, input);
        defer warm_doc.deinit();
        const checksum = warm_doc.root().countNodes();
        const warm_out = try warm_doc.stringify(gpa);
        const stringify_bytes = warm_out.len;
        gpa.free(warm_out);

        var parse_samples: [5]f64 = undefined;
        var str_samples: [5]f64 = undefined;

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
