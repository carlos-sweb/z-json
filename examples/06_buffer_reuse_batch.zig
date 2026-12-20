//! Example 06: Reuse a single serialization buffer across high-volume batches via stringifyInto().

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const batch = [_][]const u8{
        " { \"id\" : 1 , \"ok\" : true } ",
        " { \"id\" : 2 , \"tags\" : [ \"zig\" , \"simd\" , \"rfc8259\" ] } ",
        " { \"id\" : 3 , \"nested\" : { \"a\" : 1.5 , \"b\" : null } } ",
    };

    // Single reusable output buffer across all iterations
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(allocator);

    var total_bytes: usize = 0;
    for (batch, 0..) |raw, i| {
        var doc = try zjson.parse(allocator, raw);
        defer doc.deinit();

        const serialized = try doc.stringifyInto(allocator, &out_buf);
        total_bytes += serialized.len;
        std.debug.print("[06] item {d}: {s}\n", .{ i + 1, serialized });
    }

    std.debug.print("[06] total serialized bytes={d} final buf capacity={d}\n", .{ total_bytes, out_buf.capacity });
}
