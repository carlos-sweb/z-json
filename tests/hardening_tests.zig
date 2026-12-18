const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");

test "hardening: duplicate object keys do not leak memory and last key wins in get()" {
    const allocator = testing.allocator;
    const src =
        \\{"k":"first","k":[1,2,3],"k":{"nested":"drop_me"},"k":"winner","other":42,"other":null}
    ;
    var doc = try zjson.parse(allocator, src);
    defer doc.deinit();

    try testing.expectEqualStrings("winner", doc.root().get("k").?.asString().?);
    try testing.expect(doc.root().get("other").?.isNull());
}

test "hardening: adversarial nesting depth returns DepthExceeded without stack overflow" {
    const allocator = testing.allocator;
    const depth: usize = 10_000;

    // 10,000 nested arrays
    const deep_arr = try allocator.alloc(u8, depth * 2);
    defer allocator.free(deep_arr);
    @memset(deep_arr[0..depth], '[');
    @memset(deep_arr[depth..], ']');

    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.parse(allocator, deep_arr));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validate(deep_arr));

    // 10,000 nested objects: {"a":{"a":...0...}}
    var deep_obj: std.ArrayList(u8) = .empty;
    defer deep_obj.deinit(allocator);
    for (0..depth) |_| try deep_obj.appendSlice(allocator, "{\"a\":");
    try deep_obj.append(allocator, '0');
    for (0..depth) |_| try deep_obj.append(allocator, '}');

    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.parse(allocator, deep_obj.items));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validate(deep_obj.items));
}

test "hardening: configurable max_depth allows exact boundary and rejects depth + 1" {
    const allocator = testing.allocator;
    try zjson.validateWithOptions("[[[1]]]", .{ .max_depth = 3 });
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validateWithOptions("[[[[1]]]]", .{ .max_depth = 3 }));

    var doc = try zjson.parseWithOptions(allocator, "[[[1]]]", .{ .max_depth = 3 });
    defer doc.deinit();
    try testing.expectEqual(@as(i64, 1), doc.root().at(0).?.at(0).?.at(0).?.asInt().?);
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.parseWithOptions(allocator, "[[[[1]]]]", .{ .max_depth = 3 }));
}

test "hardening: long strings spanning multiple 32-byte SIMD chunks" {
    const allocator = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);

    try src.append(allocator, '"');
    for (0..2048) |i| {
        try src.append(allocator, @intCast('a' + (i % 26)));
    }
    try src.appendSlice(allocator, "\\n\\u0041\\ud83d\\ude00");
    for (0..2048) |i| {
        try src.append(allocator, @intCast('A' + (i % 26)));
    }
    try src.append(allocator, '"');

    var doc = try zjson.parse(allocator, src.items);
    defer doc.deinit();
    const s = doc.root().asString().?;
    try testing.expectEqual(@as(usize, 2048 + 1 + 1 + 4 + 2048), s.len);

    const out = try doc.stringify(allocator);
    defer allocator.free(out);
    try zjson.validate(out);
}
