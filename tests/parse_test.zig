const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");

test "parse primitives" {
    const allocator = testing.allocator;

    {
        var d = try zjson.parse(allocator, "null");
        defer d.deinit();
        try testing.expect(d.root().isNull());
    }
    {
        var d = try zjson.parse(allocator, "true");
        defer d.deinit();
        try testing.expectEqual(true, d.root().asBool().?);
    }
    {
        var d = try zjson.parse(allocator, "false");
        defer d.deinit();
        try testing.expectEqual(false, d.root().asBool().?);
    }
    {
        var d = try zjson.parse(allocator, "-42");
        defer d.deinit();
        try testing.expectEqual(@as(i64, -42), d.root().asInt().?);
        try testing.expectEqual(@as(f64, -42.0), d.root().asFloat().?);
    }
    {
        var d = try zjson.parse(allocator, "18446744073709551615");
        defer d.deinit();
        try testing.expectEqual(@as(u64, std.math.maxInt(u64)), d.root().asUint().?);
    }
    {
        var d = try zjson.parse(allocator, "3.14159");
        defer d.deinit();
        try testing.expectApproxEqRel(@as(f64, 3.14159), d.root().asFloat().?, 1e-12);
    }
    {
        var d = try zjson.parse(allocator, "\"hello\\nworld\\t\\u0021\"");
        defer d.deinit();
        try testing.expectEqualStrings("hello\nworld\t!", d.root().asString().?);
    }
}

test "parse nested arrays and objects" {
    const allocator = testing.allocator;
    const src =
        \\{
        \\  "name": "z-json",
        \\  "nums": [1, -2, 3.5, 0],
        \\  "meta": { "fast": true, "deps": null, "tags": ["zig", "simd", "rfc8259"] }
        \\}
    ;
    var doc = try zjson.parse(allocator, src);
    defer doc.deinit();

    const root = doc.root();
    try testing.expectEqual(@as(usize, 3), root.len());
    try testing.expectEqualStrings("z-json", root.get("name").?.asString().?);

    const nums = root.get("nums").?;
    try testing.expectEqual(@as(usize, 4), nums.len());
    try testing.expectEqual(@as(i64, 1), nums.at(0).?.asInt().?);
    try testing.expectEqual(@as(i64, -2), nums.at(1).?.asInt().?);
    try testing.expectEqual(@as(f64, 3.5), nums.at(2).?.asFloat().?);
    try testing.expectEqual(@as(i64, 0), nums.at(3).?.asInt().?);
    try testing.expect(nums.at(4) == null);

    const meta = root.get("meta").?;
    try testing.expectEqual(true, meta.get("fast").?.asBool().?);
    try testing.expect(meta.get("deps").?.isNull());
    try testing.expectEqualStrings("rfc8259", meta.get("tags").?.at(2).?.asString().?);
}

test "parse invalid JSON returns proper error" {
    const allocator = testing.allocator;
    try testing.expectError(zjson.JSONError.UnexpectedEnd, zjson.parse(allocator, ""));
    try testing.expectError(zjson.JSONError.UnexpectedEnd, zjson.parse(allocator, "   "));
    try testing.expectError(zjson.JSONError.TrailingData, zjson.parse(allocator, "123 456"));
    try testing.expectError(zjson.JSONError.InvalidNumber, zjson.parse(allocator, "01"));
    try testing.expectError(zjson.JSONError.UnexpectedEnd, zjson.parse(allocator, "\"unterminated"));
    try testing.expectError(zjson.JSONError.InvalidString, zjson.parse(allocator, "\"\\x20\""));
    try testing.expectError(zjson.JSONError.UnexpectedToken, zjson.parse(allocator, "[1,]"));
    try testing.expectError(zjson.JSONError.UnexpectedToken, zjson.parse(allocator, "{\"a\":1,}"));
}
