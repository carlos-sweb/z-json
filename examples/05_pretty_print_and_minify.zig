//! Example 05: Compact minification, pretty-printing, and zero-alloc {f} streaming.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const messy =
        \\  {
        \\    "service" :  "z-json",
        \\    "metrics" : [ 10 , 20 , 30 ],
        \\    "meta"    : { "active" : true , "note" : "line1\nline2" }
        \\  }
    ;

    var doc = try zjson.parse(allocator, messy);
    defer doc.deinit();

    // 1) Compact SIMD stringify (allocates exact output)
    const compact = try doc.stringify(allocator);
    defer allocator.free(compact);

    // 2) Pretty-print with 2-space indentation
    const pretty = try doc.stringifyPretty(allocator, 2);
    defer allocator.free(pretty);

    // 3) Zero-alloc streaming via {f} (both whole Document and nested Value subtree)
    var stack_buf: [256]u8 = undefined;
    const streamed_doc = try std.fmt.bufPrint(&stack_buf, "{f}", .{doc});
    const meta_val = doc.root().get("meta").?;

    std.debug.print("[05] compact ({d}B): {s}\n", .{ compact.len, compact });
    std.debug.print("[05] streamed matches compact: {}\n", .{std.mem.eql(u8, compact, streamed_doc)});
    std.debug.print("[05] subtree {{f}}: {f}\n", .{meta_val});
    std.debug.print("[05] pretty ({d}B):\n{s}\n", .{ pretty.len, pretty });
}
