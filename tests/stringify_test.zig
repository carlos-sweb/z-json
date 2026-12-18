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
