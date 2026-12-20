//! High-performance, 100% pure-Zig RFC 8259 JSON parser, validator,
//! flat-arena DOM (`Document`), and serializer.
//!
//! Zero external dependencies — agnostic to any JavaScript runtime.
//!
//! Core architecture:
//! - Portable `@Vector(32, u8)` SIMD structural & string scanner (`simd.zig`)
//! - Single-pass SWAR + Eisel-Lemire number parser (`number_parse.zig`)
//! - Zero-allocation Schubfach float formatter (`number_fmt.zig`)
//! - Single contiguous allocation per `Document`:
//!   `[ input copy (+32 B zero pad) | 16-byte pre-order Node tape ]`
//! - Zero-heap `validate(text)` using a 128-byte bit-packed stack (1024 levels)
//! - Strict RFC 8259 §8.1 UTF-8 by default (`ParseOptions.strict_utf8 = true`)

const std = @import("std");

pub const version = "1.0.1";
pub const abi_version: u32 = 1;

pub const limits = struct {
    pub const default_max_depth: u32 = document.DEFAULT_MAX_DEPTH;
    pub const max_indent_spaces: usize = 16;
};

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const document = @import("document.zig");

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

/// Validate strict RFC 8259 JSON syntax with zero heap allocations (depth <= 1024).
pub const validate = document.validate;

/// Validate JSON syntax with custom options and zero heap allocations
/// (hard ceiling `DEFAULT_MAX_DEPTH` = 1024).
pub const validateWithOptions = document.validateWithOptions;

/// Validate JSON syntax with arbitrary `opts.max_depth` (allocates only for depth > 1024).
pub const validateAlloc = document.validateAlloc;

/// Parse strict RFC 8259 JSON text into a single-allocation flat-arena `Document`.
/// Release all memory in O(1) via `doc.deinit()`.
pub const parse = Document.parse;

/// Parse JSON text into a `Document` with custom options (`max_depth`, `strict_utf8`).
pub const parseWithOptions = Document.parseWithOptions;

/// Serialize a `Document` to compact JSON text using the SIMD fast-path.
/// Caller owns the returned slice and must free it with `allocator.free()`.
pub const stringify = Document.stringify;

/// Serialize a `Document` with human-readable indentation (`indent_spaces` spaces/level).
/// Caller owns the returned slice and must free it with `allocator.free()`.
pub const stringifyPretty = Document.stringifyPretty;

// ------------------------------------------------------------------ tests

test {
    _ = simd;
    _ = number_parse;
    _ = number_fmt;
    _ = document;
}

test "Document.parse + stringify roundtrip" {
    const allocator = std.testing.allocator;
    const src = "{\"a\":[1,2,{\"b\":\"nested\"}],\"c\":null,\"d\":true,\"e\":-42,\"f\":3.14}";
    var doc = try parse(allocator, src);
    defer doc.deinit();

    const root = doc.root();
    try std.testing.expectEqual(@as(usize, 5), root.len());
    try std.testing.expectEqual(@as(i64, -42), root.get("e").?.asInt().?);
    try std.testing.expectEqual(true, root.get("d").?.asBool().?);
    try std.testing.expect(root.get("c").?.isNull());

    const compact = try doc.stringify(allocator);
    defer allocator.free(compact);
    try std.testing.expectEqualStrings(src, compact);
}

test "Document.parse decodes \\uXXXX escapes and surrogate pairs" {
    const allocator = std.testing.allocator;
    var s = try parse(allocator, "\"\\u0041\\u00e9\"");
    defer s.deinit();
    try std.testing.expectEqualStrings("A\xc3\xa9", s.root().asString().?);

    var emoji = try parse(allocator, "\"\\ud83d\\ude00\"");
    defer emoji.deinit();
    try std.testing.expectEqualStrings("\u{1F600}", emoji.root().asString().?);
}

test "Document.stringifyPretty formats nested JSON cleanly" {
    const allocator = std.testing.allocator;
    var doc = try parse(allocator, "{\"a\":[1,2],\"b\":{}}");
    defer doc.deinit();

    const pretty = try doc.stringifyPretty(allocator, 2);
    defer allocator.free(pretty);
    const expected =
        \\{
        \\  "a": [
        \\    1,
        \\    2
        \\  ],
        \\  "b": {}
        \\}
    ;
    try std.testing.expectEqualStrings(expected, pretty);
}
