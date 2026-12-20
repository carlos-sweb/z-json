//! Example 09: Custom ParseOptions — deep nesting (>1024 via validateAlloc) and WTF-8 surrogates.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1) Deeply nested JSON (depth = 1200 > DEFAULT_MAX_DEPTH = 1024)
    const depth: usize = 1200;
    const deep = try allocator.alloc(u8, depth * 2);
    defer allocator.free(deep);
    @memset(deep[0..depth], '[');
    @memset(deep[depth..], ']');

    // validateWithOptions caps at 1024 (zero-heap); validateAlloc handles >1024
    try zjson.validateAlloc(allocator, deep, .{ .max_depth = @intCast(depth) });

    var deep_doc = try zjson.parseWithOptions(allocator, deep, .{ .max_depth = @intCast(depth) });
    defer deep_doc.deinit();
    std.debug.print("[09] deep doc parsed successfully: max_depth_seen={d}\n", .{deep_doc.max_depth_seen});

    // 2) Relaxed UTF-8 mode (strict_utf8 = false) preserving lone UTF-16 surrogates as WTF-8
    const wtf8_json = "{\"legacy_utf16\":\"prefix\\ud800suffix\"}";
    var doc = try zjson.parseWithOptions(allocator, wtf8_json, .{ .strict_utf8 = false });
    defer doc.deinit();

    const compact = try doc.stringify(allocator);
    defer allocator.free(compact);
    const pretty = try doc.stringifyPretty(allocator, 2);
    defer allocator.free(pretty);

    std.debug.print("[09] wtf8 compact: {s}\n", .{compact});
    std.debug.print("[09] wtf8 pretty:\n{s}\n", .{pretty});
}
