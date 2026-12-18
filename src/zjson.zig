//! High-performance JSON parser, validator, flat-arena DOM (`Document`), and
//! serializer for Zig and the `z-*` ecosystem.
//!
//! Two complementary layers share the same SIMD scanner, single-pass
//! Eisel-Lemire number parser, and zero-allocation Schubfach formatter:
//! - **Flat-Arena Layer (`Document`, `Value`, `validate`)**: single contiguous
//!   allocation per document, 16-byte pre-order `Node` records, in-situ string
//!   unescaping, O(1) `deinit()`, and linear cache-friendly `stringify()`.
//! - **Mutable `z-value` Bridge (`parse`, `stringify`, `Document.toJSValue`)**:
//!   drop-in ECMAScript-compatible `JSValue` parsing and serialization with
//!   iterative depth bounds (`DepthExceeded`), cycle detection
//!   (`CircularStructure`), and duplicate-key leak freedom.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const document = @import("document.zig");
pub const jsvalue_bridge = @import("jsvalue_bridge.zig");
pub const host_abi = @import("json_host_abi.zig");
pub const builtins = @import("json_builtins.zig");

pub const JSONError = document.JSONError;
pub const ParseOptions = document.ParseOptions;
pub const DEFAULT_MAX_DEPTH = document.DEFAULT_MAX_DEPTH;
pub const Document = document.Document;
pub const Value = document.Value;
pub const Node = document.Node;
pub const NodeTag = document.NodeTag;
pub const ArrayIterator = document.ArrayIterator;
pub const ObjectIterator = document.ObjectIterator;
pub const ObjectEntry = document.ObjectEntry;

/// Validate JSON syntax with zero heap allocations (for depth <= 1024).
pub const validate = document.validate;

/// Validate JSON syntax with custom options (`max_depth`, `strict_utf8`).
pub const validateWithOptions = document.validateWithOptions;

/// Parse strict RFC 8259 JSON text into an owned `z-value` `JSValue` tree.
/// Release the returned tree with a single top-level `.deinit()`.
pub const parse = jsvalue_bridge.parse;

/// Parse strict RFC 8259 JSON text into an owned `JSValue` tree with options.
pub const parseWithOptions = jsvalue_bridge.parseWithOptions;

/// Serialize a `z-value` `JSValue` tree to compact JSON text.
/// Caller owns the returned slice and must free it with `allocator.free()`.
pub const stringify = jsvalue_bridge.stringify;

/// Serialize a `z-value` `JSValue` tree to compact JSON text with options.
pub const stringifyWithOptions = jsvalue_bridge.stringifyWithOptions;

// ------------------------------------------------------------------ tests

test {
    _ = simd;
    _ = number_parse;
    _ = number_fmt;
    _ = document;
}

test "stringify primitives" {
    const allocator = std.testing.allocator;

    const n = try stringify(allocator, JSValue.fromNumber(42.0));
    defer allocator.free(n);
    try std.testing.expectEqualStrings("42", n);

    const nan_s = try stringify(allocator, JSValue.fromNumber(std.math.nan(f64)));
    defer allocator.free(nan_s);
    try std.testing.expectEqualStrings("null", nan_s);

    const b = try stringify(allocator, JSValue.fromBool(true));
    defer allocator.free(b);
    try std.testing.expectEqualStrings("true", b);

    const null_s = try stringify(allocator, JSValue.NULL);
    defer allocator.free(null_s);
    try std.testing.expectEqualStrings("null", null_s);

    try std.testing.expectError(JSONError.Unserializable, stringify(allocator, JSValue.UNDEFINED));
}

test "stringify escapes control characters and quotes" {
    const allocator = std.testing.allocator;
    var s = try JSValue.newString(allocator, "a\"b\\c\n\td");
    defer s.deinit();

    const out = try stringify(allocator, s);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\td\"", out);
}

test "stringify array: undefined/symbol elements become null" {
    const allocator = std.testing.allocator;
    var arr = try JSValue.newArray(allocator);
    defer arr.deinit();
    _ = try arr.asArray().value.push(JSValue.fromNumber(1.0));
    _ = try arr.asArray().value.push(JSValue.UNDEFINED);
    _ = try arr.asArray().value.push(try JSValue.newSymbol(allocator, null));

    const out = try stringify(allocator, arr);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("[1,null,null]", out);
}

test "stringify object: undefined/symbol properties are omitted" {
    const allocator = std.testing.allocator;
    var obj = try JSValue.newObject(allocator);
    defer obj.deinit();
    try obj.asObject().value.set("a", JSValue.fromNumber(1.0));
    try obj.asObject().value.set("skip", JSValue.UNDEFINED);
    try obj.asObject().value.set("b", JSValue.fromBool(false));

    const out = try stringify(allocator, obj);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":false}", out);
}

test "stringify regex/map/set/error as {} (no own enumerable properties)" {
    const allocator = std.testing.allocator;

    var m = try JSValue.newMap(allocator);
    defer m.deinit();
    const map_out = try stringify(allocator, m);
    defer allocator.free(map_out);
    try std.testing.expectEqualStrings("{}", map_out);

    var err = try JSValue.newError(allocator, .type_error, "x");
    defer err.deinit();
    const err_out = try stringify(allocator, err);
    defer allocator.free(err_out);
    try std.testing.expectEqualStrings("{}", err_out);
}

test "parse primitives" {
    const allocator = std.testing.allocator;

    var t = try parse(allocator, "true");
    defer t.deinit();
    try std.testing.expect(t.asBool() == true);

    var n = try parse(allocator, "  -12.5e2  ");
    defer n.deinit();
    try std.testing.expectEqual(@as(f64, -1250.0), n.asNumber());

    var nl = try parse(allocator, "null");
    defer nl.deinit();
    try std.testing.expect(nl.isNull());
}

test "parse rejects malformed JSON numbers valid as JS literals" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(JSONError.UnexpectedToken, parse(allocator, "+1"));
    try std.testing.expectError(JSONError.InvalidNumber, parse(allocator, "01"));
    try std.testing.expectError(JSONError.InvalidNumber, parse(allocator, "1."));
    try std.testing.expectError(JSONError.InvalidNumber, parse(allocator, "1e"));
    try std.testing.expectError(JSONError.TrailingData, parse(allocator, "0x1"));
}

test "parse rejects trailing data and dangling commas" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(JSONError.TrailingData, parse(allocator, "1 2"));
    try std.testing.expectError(JSONError.UnexpectedToken, parse(allocator, "[1,]"));
    try std.testing.expectError(JSONError.UnexpectedToken, parse(allocator, "{\"a\":1,}"));
    try std.testing.expectError(JSONError.UnexpectedEnd, parse(allocator, "{\"a\":"));
}

test "parse decodes \\uXXXX escapes and surrogate pairs" {
    const allocator = std.testing.allocator;
    var s = try parse(allocator, "\"\\u0041\\u00e9\"");
    defer s.deinit();
    try std.testing.expectEqualStrings("A\xc3\xa9", s.asString().value.data);

    var emoji = try parse(allocator, "\"\\ud83d\\ude00\"");
    defer emoji.deinit();
    try std.testing.expectEqualStrings("\u{1F600}", emoji.asString().value.data);
}

test "parse builds a nested tree that frees cleanly with one deinit()" {
    const allocator = std.testing.allocator;
    var v = try parse(allocator,
        \\{"a": [1, 2, {"b": "nested"}], "c": null}
    );
    defer v.deinit();

    try std.testing.expectEqual(@as(usize, 2), v.asObject().value.size());
    const a = v.asObject().value.get("a").?;
    try std.testing.expectEqual(@as(usize, 3), a.asArray().value.length());
}
