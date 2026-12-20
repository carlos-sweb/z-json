const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");

test "stringify compact preserves structure and escapes" {
    const allocator = testing.allocator;
    const input = " { \"a\" : [ 1 , true , false , null , \"hi\\n\\\"\\\\\\u0001\" ] , \"b\" : {} , \"c\" : [] } ";
    var doc = try zjson.parse(allocator, input);
    defer doc.deinit();

    const out = try doc.stringify(allocator);
    defer allocator.free(out);
    try testing.expectEqualStrings("{\"a\":[1,true,false,null,\"hi\\n\\\"\\\\\\u0001\"],\"b\":{},\"c\":[]}", out);
}

test "stringifyInto reuses caller buffer across calls" {
    const allocator = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);

    var d1 = try zjson.parse(allocator, "{\"x\":1}");
    defer d1.deinit();
    const s1 = try d1.stringifyInto(allocator, &list);
    try testing.expectEqualStrings("{\"x\":1}", s1);

    var d2 = try zjson.parse(allocator, "[10,20,30]");
    defer d2.deinit();
    const s2 = try d2.stringifyInto(allocator, &list);
    try testing.expectEqualStrings("[10,20,30]", s2);
}

test "stringifyPretty formats with indent and clamps indent_spaces" {
    const allocator = testing.allocator;
    var doc = try zjson.parse(allocator, "{\"k\":[1,{\"x\":true}],\"empty\":[]}");
    defer doc.deinit();

    const p2 = try doc.stringifyPretty(allocator, 2);
    defer allocator.free(p2);
    const expected =
        \\{
        \\  "k": [
        \\    1,
        \\    {
        \\      "x": true
        \\    }
        \\  ],
        \\  "empty": []
        \\}
    ;
    try testing.expectEqualStrings(expected, p2);

    // indent_spaces == 0 delegates to compact SIMD fast-path
    const p0 = try doc.stringifyPretty(allocator, 0);
    defer allocator.free(p0);
    try testing.expectEqualStrings("{\"k\":[1,{\"x\":true}],\"empty\":[]}", p0);
}

test "stringifyPretty preserves WTF-8 lone surrogates as valid \\uXXXX escapes" {
    const allocator = testing.allocator;

    // Scalar root lone surrogate
    var scalar = try zjson.parseWithOptions(allocator, "\"\\ud800\"", .{ .strict_utf8 = false });
    defer scalar.deinit();
    const p_scalar = try scalar.stringifyPretty(allocator, 2);
    defer allocator.free(p_scalar);
    try testing.expectEqualStrings("\"\\ud800\"", p_scalar);

    // Nested object key + value with lone surrogates
    var obj = try zjson.parseWithOptions(allocator, "{\"k\\ud800\":\"v\\udfff\"}", .{ .strict_utf8 = false });
    defer obj.deinit();
    const p_obj = try obj.stringifyPretty(allocator, 2);
    defer allocator.free(p_obj);
    const expected =
        \\{
        \\  "k\ud800": "v\udfff"
        \\}
    ;
    try testing.expectEqualStrings(expected, p_obj);
    try zjson.validateWithOptions(p_obj, .{ .strict_utf8 = false });
}

test "Document.format and Value.format match stringify via {f} and guard max depth" {
    const allocator = testing.allocator;
    const src = "{\"a\":[1,-2,18446744073709551615,3.5,true,false,null,\"hi\\n\\ud800\"],\"b\":{},\"c\":[]}";
    var doc = try zjson.parseWithOptions(allocator, src, .{ .strict_utf8 = false });
    defer doc.deinit();

    const expected = try doc.stringify(allocator);
    defer allocator.free(expected);

    var buf: [256]u8 = undefined;
    const formatted_doc = try std.fmt.bufPrint(&buf, "{f}", .{doc});
    try testing.expectEqualStrings(expected, formatted_doc);

    const formatted_root = try std.fmt.bufPrint(&buf, "{f}", .{doc.root()});
    try testing.expectEqualStrings(expected, formatted_root);

    // Subtree formatting via Value
    const sub_val = doc.root().get("a").?;
    const formatted_sub = try std.fmt.bufPrint(&buf, "{f}", .{sub_val});
    try testing.expectEqualStrings("[1,-2,18446744073709551615,3.5,true,false,null,\"hi\\n\\ud800\"]", formatted_sub);

    // Depth > DEFAULT_MAX_DEPTH (1024): format fails safely with error.WriteFailed (no OOB)
    const deep_n: usize = zjson.DEFAULT_MAX_DEPTH + 10;
    const deep_json = try allocator.alloc(u8, deep_n * 2);
    defer allocator.free(deep_json);
    @memset(deep_json[0..deep_n], '[');
    @memset(deep_json[deep_n..], ']');

    // validateWithOptions caps at 1024; validateAlloc supports >1024
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validateWithOptions(deep_json, .{ .max_depth = @intCast(deep_n) }));
    try zjson.validateAlloc(allocator, deep_json, .{ .max_depth = @intCast(deep_n) });

    var deep_doc = try zjson.parseWithOptions(allocator, deep_json, .{ .max_depth = @intCast(deep_n) });
    defer deep_doc.deinit();

    var big_buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&big_buf);
    try testing.expectError(error.WriteFailed, deep_doc.format(&w));
}
