const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");

test "roundtrip complex nested JSON" {
    const allocator = testing.allocator;
    const cases = [_][]const u8{
        "null",
        "true",
        "false",
        "0",
        "-0",
        "42",
        "-9223372036854775808",
        "18446744073709551615",
        "3.141592653589793",
        "\"\"",
        "\"simple ascii\"",
        "\"line1\\nline2\\t\\\"quoted\\\"\\\\slash\"",
        "\"caf\xc3\xa9 \xf0\x9f\x98\x80\"",
        "[]",
        "{}",
        "[1,[2,[3,[4]]],{\"a\":null,\"b\":[true,false]}]",
    };

    for (cases) |src| {
        try zjson.validate(src);

        var doc1 = try zjson.parse(allocator, src);
        defer doc1.deinit();

        const compact = try doc1.stringify(allocator);
        defer allocator.free(compact);

        var doc2 = try zjson.parse(allocator, compact);
        defer doc2.deinit();

        const compact2 = try doc2.stringify(allocator);
        defer allocator.free(compact2);
        try testing.expectEqualStrings(compact, compact2);
        try testing.expectEqual(doc1.root().countNodes(), doc2.root().countNodes());

        const pretty = try doc1.stringifyPretty(allocator, 2);
        defer allocator.free(pretty);
        try zjson.validate(pretty);
    }
}
