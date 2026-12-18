//! RFC 8259 & JSONTestSuite (Nicolas Seriot) conformance test battery.
//! Covers grammar, whitespace, numbers, strings, Unicode surrogates,
//! strict UTF-8 (§8.1) vs opt-in WTF-8, BOM rejection, and edge cases.

const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");

fn expectValid(src: []const u8) !void {
    try zjson.validate(src);
    var doc = try zjson.parse(testing.allocator, src);
    defer doc.deinit();
    const out = try doc.stringify(testing.allocator);
    defer testing.allocator.free(out);
    try zjson.validate(out);
}

fn expectInvalid(src: []const u8) !void {
    try testing.expect(std.meta.isError(zjson.validate(src)));
    try testing.expect(std.meta.isError(zjson.parse(testing.allocator, src)));
}

test "RFC 8259 y_*: valid inputs accepted by validate() and parse()" {
    const valid_cases = [_][]const u8{
        // Values & whitespace (only SP, HTAB, LF, CR)
        " \t\r\nnull \t\r\n",
        "true",
        "false",
        "0",
        "-0",
        "1234567890",
        "-1234567890",
        "0.0",
        "-0.0",
        "1e0",
        "1E0",
        "1e+0",
        "1e-0",
        "123.456e-78",
        "1e308",
        "1e-308",
        // Empty containers
        "[]",
        "{}",
        "[ \n\t\r ]",
        "{ \n\t\r }",
        // Escapes & Unicode
        "\"\"",
        "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"",
        "\"\\u0000\\u001f\\u007f\"",
        "\"\\u0061\\u0062\\u0063\"",
        "\"\\uD83D\\uDE00\"", // valid surrogate pair -> U+1F600
        "\"\\uD834\\uDD1E\"", // G clef U+1D11E
        "\"\\u0000\"", // NUL via escape is valid RFC 8259
        "\"\xc3\xa9\xe2\x82\xac\xf0\x9f\x9a\x80\"", // valid 2/3/4-byte UTF-8
        // Nested structures
        "{\"a\":[],\"b\":{},\"c\":[null,true,false,0,\"\"]}",
        "[[[[[[[[[[1]]]]]]]]]]",
    };

    for (valid_cases) |src| {
        try expectValid(src);
    }
}

test "RFC 8259 n_*: invalid inputs rejected by both validate() and parse()" {
    const invalid_cases = [_][]const u8{
        // Empty / whitespace only / BOM / illegal whitespace
        "",
        " ",
        "\t\r\n",
        "\xEF\xBB\xBF{}", // UTF-8 BOM
        "\x0Btrue", // vertical tab
        "\x0Ctrue", // form feed
        "\xC2\xA0true", // NBSP
        // Trailing data
        "1 2",
        "{}{}",
        "[] []",
        "true false",
        "\"a\"\"b\"",
        // Invalid literals / comments
        "True",
        "FALSE",
        "NULL",
        "undefined",
        "NaN",
        "Infinity",
        "-Infinity",
        "// comment\n1",
        "/* comment */1",
        "tru",
        "fals",
        "nul",
        // Invalid numbers (RFC 8259 §6)
        "+1",
        "+0",
        "-",
        "01",
        "-01",
        "00",
        "-00",
        ".5",
        "-.5",
        "1.",
        "0.",
        "1.e1",
        "1e",
        "1E",
        "1e+",
        "1e-",
        "0x10",
        "0b10",
        "0o10",
        "1_000",
        "1.2.3",
        // Invalid strings (RFC 8259 §7)
        "\"",
        "\"abc",
        "'single'",
        "\"raw\nnewline\"",
        "\"raw\ttab\"",
        "\"raw\x00nul\"",
        "\"raw\x1fctrl\"",
        "\"\\a\"",
        "\"\\x20\"",
        "\"\\u\"",
        "\"\\u12\"",
        "\"\\u123\"",
        "\"\\u123G\"",
        "\"\\uZZZZ\"",
        "\"trailing\\",
        // Strict UTF-8 (RFC 8259 §8.1): lone surrogates & invalid UTF-8 bytes
        "\"\\uD800\"",
        "\"\\uDFFF\"",
        "\"\\uD800\\u0041\"",
        "\"\\uDC00\\uD800\"",
        "\"\xFF\"",
        "\"\xC0\xAF\"", // overlong 2-byte
        "\"\xE0\x80\xAF\"", // overlong 3-byte
        "\"\xED\xA0\x80\"", // raw UTF-8 encoded surrogate
        "\"\xF4\x90\x80\x80\"", // > U+10FFFF
        // Invalid arrays
        "[",
        "]",
        "[,]",
        "[1,]",
        "[,1]",
        "[1,,2]",
        "[1 2]",
        "[1:2]",
        "[1",
        // Invalid objects
        "{",
        "}",
        "{,}",
        "{\"a\":1,}",
        "{,\"a\":1}",
        "{a:1}",
        "{1:2}",
        "{\"a\"}",
        "{\"a\":}",
        "{\"a\":1 \"b\":2}",
        "{\"a\":1,,\"b\":2}",
        "{\"a\":1",
        "{]",
        "[}",
    };

    for (invalid_cases) |src| {
        try expectInvalid(src);
    }
}

test "RFC 8259 opt-in non-strict UTF-8 allows lone surrogates as WTF-8" {
    const allocator = testing.allocator;
    const lone = "\"\\uD800\"";

    // Strict (default) rejects
    try testing.expectError(zjson.JSONError.InvalidString, zjson.validate(lone));
    try testing.expectError(zjson.JSONError.InvalidString, zjson.parse(allocator, lone));

    // Non-strict (strict_utf8 = false) accepts
    try zjson.validateWithOptions(lone, .{ .strict_utf8 = false });
    var doc = try zjson.parseWithOptions(allocator, lone, .{ .strict_utf8 = false });
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), doc.root().asString().?.len);
}
