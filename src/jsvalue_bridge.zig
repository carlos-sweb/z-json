//! High-performance, iterative JSON parse/stringify bridge for `z-value` `JSValue`.
//!
//! - Uses the same SIMD scanners, single-pass Eisel-Lemire number parser, and
//!   zero-allocation Schubfach number formatter as `document.zig`.
//! - Eliminates C-stack recursion via `labeled switch` + explicit stack with
//!   `ParseOptions.max_depth` (`JSONError.DepthExceeded`).
//! - Fixes the duplicate-key memory leak by calling `old.deinit()` on overwrite.
//! - Uses a zero-allocation fast path when serializing `ZObject` instances that
//!   contain no array-index keys (preserving ECMA-262 `OrdinaryOwnPropertyKeys`
//!   ordering via fallback when numeric keys are present).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const zbuffer = @import("zbuffer");
const JSValue = zvalue.JSValue;
const simd = @import("simd.zig");
const number_parse = @import("number_parse.zig");
const number_fmt = @import("number_fmt.zig");
const doc_mod = @import("document.zig");

pub const JSONError = doc_mod.JSONError;
pub const ParseOptions = doc_mod.ParseOptions;
pub const DEFAULT_MAX_DEPTH = doc_mod.DEFAULT_MAX_DEPTH;
const Document = doc_mod.Document;
const NodeTag = doc_mod.NodeTag;

fn isUnserializable(v: JSValue) bool {
    return switch (v.tag()) {
        .undefined, .symbol, .function, .temporal => true,
        else => false,
    };
}

/// Insert `(key, val)` into a freshly-constructed `ZObject` in a single hash
/// lookup, freeing the overwritten `JSValue` on duplicate keys and maintaining
/// `ZObject.shape_id` consistency.
fn insertFreshObjectProp(obj_box: anytype, key: []const u8, val: JSValue) JSONError!void {
    const o = &obj_box.value;
    const gop = o.properties.getOrPut(o.allocator, key) catch return error.OutOfMemory;
    if (gop.found_existing) {
        gop.value_ptr.value.deinit();
        gop.value_ptr.value = val;
    } else {
        const key_copy = o.allocator.dupe(u8, key) catch {
            o.properties.swapRemoveAt(gop.index);
            return error.OutOfMemory;
        };
        gop.key_ptr.* = key_copy;
        gop.value_ptr.* = .{ .value = val };
        // Mirror ZObject.mixStructuralShape so downstream inline caches match.
        if ((o.shape_id & 0x8000_0000) == 0) {
            const seed = @as(u64, o.shape_id) ^ ((@as(u64, gop.index) << 8) | 0b111);
            const h = std.hash.Wyhash.hash(seed, key);
            const folded: u32 = @truncate(h ^ (h >> 32));
            const clean = folded & 0x7FFF_FFFF;
            o.shape_id = if (clean <= 1) clean | 2 else clean;
        }
    }
}

/// Parse JSON `text` directly into an owned `JSValue` tree using default options.
pub fn parse(allocator: Allocator, text: []const u8) JSONError!JSValue {
    return parseWithOptions(allocator, text, .{});
}

/// Parse JSON `text` directly into an owned `JSValue` tree with custom options.
pub fn parseWithOptions(allocator: Allocator, text: []const u8, opts: ParseOptions) JSONError!JSValue {
    const ParseFrame = struct {
        container: JSValue,
        is_object: bool,
    };

    var inline_stack: [DEFAULT_MAX_DEPTH]ParseFrame = undefined;
    var heap_stack: ?[]ParseFrame = null;
    defer if (heap_stack) |hs| allocator.free(hs);

    const stack: []ParseFrame = if (opts.max_depth <= DEFAULT_MAX_DEPTH)
        inline_stack[0..opts.max_depth]
    else blk: {
        const hs = allocator.alloc(ParseFrame, opts.max_depth) catch return error.OutOfMemory;
        heap_stack = hs;
        break :blk hs;
    };

    // Reusable decode buffers for escaped keys and escaped string values.
    // Never live across nested containers because containers are attached to
    // their parent immediately upon creation.
    var key_scratch: std.ArrayList(u8) = .empty;
    defer key_scratch.deinit(allocator);
    var str_scratch: std.ArrayList(u8) = .empty;
    defer str_scratch.deinit(allocator);

    var root_val: JSValue = JSValue.UNDEFINED;
    var has_root = false;
    errdefer if (has_root) root_val.deinit();

    var current_key: []const u8 = "";
    var pos: usize = 0;
    var depth: usize = 0;

    const State = enum { value, object_key, after_value };

    state: switch (State.value) {
        .value => {
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            const c = text[pos];
            switch (c) {
                '{' => {
                    if (depth >= opts.max_depth) return error.DepthExceeded;
                    pos += 1;
                    const obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, obj);
                    pos = simd.skipWsBounded(text, pos);
                    if (pos >= text.len) return error.UnexpectedEnd;
                    if (text[pos] == '}') {
                        pos += 1;
                        continue :state .after_value;
                    }
                    stack[depth] = .{ .container = obj, .is_object = true };
                    depth += 1;
                    continue :state .object_key;
                },
                '[' => {
                    if (depth >= opts.max_depth) return error.DepthExceeded;
                    pos += 1;
                    const arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, arr);
                    pos = simd.skipWsBounded(text, pos);
                    if (pos >= text.len) return error.UnexpectedEnd;
                    if (text[pos] == ']') {
                        pos += 1;
                        continue :state .after_value;
                    }
                    stack[depth] = .{ .container = arr, .is_object = false };
                    depth += 1;
                    continue :state .value;
                },
                '"' => {
                    const s = try parseStringSlice(allocator, text, &pos, &str_scratch, opts.strict_utf8);
                    const v = JSValue.newString(allocator, s) catch return error.OutOfMemory;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, v);
                    continue :state .after_value;
                },
                '-', '0'...'9' => {
                    const r = number_parse.parseBounded(text, pos) catch return error.InvalidNumber;
                    pos = r.end;
                    const v = JSValue.fromNumber(r.val.toF64());
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, v);
                    continue :state .after_value;
                },
                't' => {
                    if (pos + 4 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 4], "true")) return error.UnexpectedToken;
                    pos += 4;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromBool(true));
                    continue :state .after_value;
                },
                'f' => {
                    if (pos + 5 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 5], "false")) return error.UnexpectedToken;
                    pos += 5;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromBool(false));
                    continue :state .after_value;
                },
                'n' => {
                    if (pos + 4 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 4], "null")) return error.UnexpectedToken;
                    pos += 4;
                    try attachValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.NULL);
                    continue :state .after_value;
                },
                else => return error.UnexpectedToken,
            }
        },
        .object_key => {
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            if (text[pos] != '"') return error.UnexpectedToken;
            current_key = try parseStringSlice(allocator, text, &pos, &key_scratch, opts.strict_utf8);
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            if (text[pos] != ':') return error.UnexpectedToken;
            pos += 1;
            continue :state .value;
        },
        .after_value => {
            if (depth == 0) break :state;
            const f = stack[depth - 1];
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            const c = text[pos];
            if (c == ',') {
                pos += 1;
                if (f.is_object) continue :state .object_key else continue :state .value;
            }
            const close_ch: u8 = if (f.is_object) '}' else ']';
            if (c == close_ch) {
                pos += 1;
                depth -= 1;
                continue :state .after_value;
            }
            return error.UnexpectedToken;
        },
    }

    pos = simd.skipWsBounded(text, pos);
    if (pos != text.len) return error.TrailingData;
    return root_val;
}

inline fn attachValue(
    allocator: Allocator,
    root_val: *JSValue,
    has_root: *bool,
    stack: anytype,
    depth: usize,
    current_key: []const u8,
    val: JSValue,
) JSONError!void {
    if (depth == 0) {
        root_val.* = val;
        has_root.* = true;
        return;
    }
    const parent = stack[depth - 1];
    if (parent.is_object) {
        insertFreshObjectProp(parent.container.asObject(), current_key, val) catch |e| {
            val.deinit();
            return e;
        };
    } else {
        const arr = &parent.container.asArray().value;
        arr.items.append(allocator, val) catch {
            val.deinit();
            return error.OutOfMemory;
        };
    }
}

/// Parse a JSON string starting at `text[pos.*] == '"'`.
/// Returns a zero-copy slice into `text` when no escapes exist, or a slice into
/// `scratch` when escapes were decoded.
inline fn parseStringSlice(
    allocator: Allocator,
    text: []const u8,
    pos: *usize,
    scratch: *std.ArrayList(u8),
    strict_utf8: bool,
) JSONError![]const u8 {
    const start = pos.* + 1;
    const scan = simd.findStringSpecialBounded(text, start);
    if (scan.pos >= text.len) return error.UnexpectedEnd;
    const c = text[scan.pos];
    if (c == '"') {
        if (strict_utf8 and scan.has_non_ascii) {
            if (!simd.isValidUtf8(text[start..scan.pos])) return error.InvalidString;
        }
        pos.* = scan.pos + 1;
        return text[start..scan.pos];
    }
    if (c != '\\') return error.InvalidString;
    if (strict_utf8 and scan.has_non_ascii) {
        if (!simd.isValidUtf8(text[start..scan.pos])) return error.InvalidString;
    }
    return parseStringEscaped(allocator, text, start, scan.pos, pos, scratch, strict_utf8);
}

fn parseStringEscaped(
    allocator: Allocator,
    text: []const u8,
    start: usize,
    first_bs: usize,
    pos_out: *usize,
    scratch: *std.ArrayList(u8),
    strict_utf8: bool,
) JSONError![]const u8 {
    scratch.clearRetainingCapacity();
    scratch.appendSlice(allocator, text[start..first_bs]) catch return error.OutOfMemory;
    var r = first_bs;

    while (true) {
        r += 1;
        if (r >= text.len) return error.UnexpectedEnd;
        const esc = text[r];
        r += 1;
        switch (esc) {
            '"' => scratch.append(allocator, '"') catch return error.OutOfMemory,
            '\\' => scratch.append(allocator, '\\') catch return error.OutOfMemory,
            '/' => scratch.append(allocator, '/') catch return error.OutOfMemory,
            'b' => scratch.append(allocator, 0x08) catch return error.OutOfMemory,
            'f' => scratch.append(allocator, 0x0C) catch return error.OutOfMemory,
            'n' => scratch.append(allocator, '\n') catch return error.OutOfMemory,
            'r' => scratch.append(allocator, '\r') catch return error.OutOfMemory,
            't' => scratch.append(allocator, '\t') catch return error.OutOfMemory,
            'u' => {
                if (r + 4 > text.len) return error.UnexpectedEnd;
                const first = simd.parseHex4(text[r..][0..4]) orelse return error.InvalidString;
                r += 4;
                var cp: u21 = first;
                var lone_surrogate: ?u16 = null;
                if (first >= 0xD800 and first <= 0xDBFF) {
                    if (r + 1 < text.len and text[r] == '\\' and text[r + 1] == 'u') {
                        const save = r;
                        r += 2;
                        if (r + 4 > text.len) return error.UnexpectedEnd;
                        const second = simd.parseHex4(text[r..][0..4]) orelse return error.InvalidString;
                        r += 4;
                        if (second >= 0xDC00 and second <= 0xDFFF) {
                            cp = 0x10000 + (@as(u21, first - 0xD800) << 10) + (@as(u21, second - 0xDC00));
                        } else {
                            r = save;
                            lone_surrogate = first;
                        }
                    } else {
                        lone_surrogate = first;
                    }
                } else if (first >= 0xDC00 and first <= 0xDFFF) {
                    lone_surrogate = first;
                }
                if (lone_surrogate) |sur| {
                    if (strict_utf8) return error.InvalidString;
                    var wtf8: [3]u8 = undefined;
                    simd.encodeWtf8Surrogate(&wtf8, sur);
                    scratch.appendSlice(allocator, &wtf8) catch return error.OutOfMemory;
                } else {
                    var enc: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &enc) catch return error.InvalidString;
                    scratch.appendSlice(allocator, enc[0..len]) catch return error.OutOfMemory;
                }
            },
            else => return error.InvalidString,
        }

        const next_scan = simd.findStringSpecialBounded(text, r);
        if (next_scan.pos > r) {
            if (strict_utf8 and next_scan.has_non_ascii) {
                if (!simd.isValidUtf8(text[r..next_scan.pos])) return error.InvalidString;
            }
            scratch.appendSlice(allocator, text[r..next_scan.pos]) catch return error.OutOfMemory;
            r = next_scan.pos;
        }
        if (r >= text.len) return error.UnexpectedEnd;
        const c = text[r];
        if (c == '"') {
            pos_out.* = r + 1;
            return scratch.items;
        }
        if (c != '\\') return error.InvalidString;
    }
}

/// Convert an immutable `Document` into a mutable `JSValue` tree iteratively,
/// pre-sizing arrays and objects to their exact element counts.
pub fn documentToJSValue(doc: *const Document, allocator: Allocator) JSONError!JSValue {
    const ConvFrame = struct {
        container: JSValue,
        remaining: usize,
        is_object: bool,
    };

    var inline_stack: [DEFAULT_MAX_DEPTH]ConvFrame = undefined;
    var heap_stack: ?[]ConvFrame = null;
    defer if (heap_stack) |hs| allocator.free(hs);

    const stack: []ConvFrame = if (doc.max_depth_seen <= DEFAULT_MAX_DEPTH)
        inline_stack[0..DEFAULT_MAX_DEPTH]
    else blk: {
        const hs = allocator.alloc(ConvFrame, doc.max_depth_seen) catch return error.OutOfMemory;
        heap_stack = hs;
        break :blk hs;
    };

    var root_val: JSValue = JSValue.UNDEFINED;
    var has_root = false;
    errdefer if (has_root) root_val.deinit();

    var current_key: []const u8 = "";
    var depth: usize = 0;
    var idx: usize = 0;
    const nodes = doc.nodes;
    const text_ptr = doc.text_ptr;

    const State = enum { emit_value, after_value };

    state: switch (State.emit_value) {
        .emit_value => {
            const node = nodes[idx];
            idx += 1;
            switch (node.tag()) {
                .null_val => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.NULL);
                    continue :state .after_value;
                },
                .bool_true => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromBool(true));
                    continue :state .after_value;
                },
                .bool_false => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromBool(false));
                    continue :state .after_value;
                },
                .int => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromNumber(@floatFromInt(node.payload.i)));
                    continue :state .after_value;
                },
                .uint => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromNumber(@floatFromInt(node.payload.u)));
                    continue :state .after_value;
                },
                .float => {
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, JSValue.fromNumber(node.payload.f));
                    continue :state .after_value;
                },
                .string => {
                    const s = text_ptr[@intCast(node.payload.u)..][0..node.countOrLen()];
                    const v = JSValue.newString(allocator, s) catch return error.OutOfMemory;
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, v);
                    continue :state .after_value;
                },
                .array => {
                    const count = node.countOrLen();
                    const arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    if (count > 0) {
                        arr.asArray().value.items.ensureTotalCapacity(allocator, count) catch {
                            arr.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, arr);
                    if (count > 0) {
                        stack[depth] = .{ .container = arr, .remaining = count, .is_object = false };
                        depth += 1;
                    }
                    continue :state .after_value;
                },
                .object => {
                    const count = node.countOrLen();
                    const obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    if (count > 0) {
                        obj.asObject().value.properties.ensureTotalCapacity(allocator, count) catch {
                            obj.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    try attachConvValue(allocator, &root_val, &has_root, stack, depth, current_key, obj);
                    if (count > 0) {
                        stack[depth] = .{ .container = obj, .remaining = count, .is_object = true };
                        depth += 1;
                    }
                    continue :state .after_value;
                },
            }
        },
        .after_value => {
            if (depth == 0) break :state;
            const f = &stack[depth - 1];
            if (f.remaining == 0) {
                depth -= 1;
                continue :state .after_value;
            }
            f.remaining -= 1;
            if (f.is_object) {
                const knode = nodes[idx];
                idx += 1;
                current_key = text_ptr[@intCast(knode.payload.u)..][0..knode.countOrLen()];
            }
            continue :state .emit_value;
        },
    }

    return root_val;
}

inline fn attachConvValue(
    allocator: Allocator,
    root_val: *JSValue,
    has_root: *bool,
    stack: anytype,
    depth: usize,
    current_key: []const u8,
    val: JSValue,
) JSONError!void {
    if (depth == 0) {
        root_val.* = val;
        has_root.* = true;
        return;
    }
    const parent = stack[depth - 1];
    if (parent.is_object) {
        insertFreshObjectProp(parent.container.asObject(), current_key, val) catch |e| {
            val.deinit();
            return e;
        };
    } else {
        parent.container.asArray().value.items.append(allocator, val) catch {
            val.deinit();
            return error.OutOfMemory;
        };
    }
}

// ------------------------------------------------------------------ stringify

/// Serialize a `JSValue` to compact JSON text (zero-alloc numeric formatting,
/// SIMD string escaping, iterative traversal, cycle detection).
pub fn stringify(allocator: Allocator, value: JSValue) JSONError![]u8 {
    return stringifyWithOptions(allocator, value, .{});
}

/// Serialize a `JSValue` to compact JSON text with custom options (`max_depth`).
pub fn stringifyWithOptions(allocator: Allocator, value: JSValue, opts: ParseOptions) JSONError![]u8 {
    if (isUnserializable(value)) return error.Unserializable;

    const init_cap: usize = 256;
    var buf = allocator.alloc(u8, init_cap) catch return error.OutOfMemory;
    errdefer allocator.free(buf);
    var out_len: usize = 0;

    const FrameKind = enum { array, object_fast, object_sorted };
    const StrFrame = struct {
        kind: FrameKind,
        ptr_id: usize,
        cursor: usize,
        need_comma: bool,
        array_items: []const JSValue = &.{},
        obj_val: JSValue = JSValue.UNDEFINED,
        sorted_keys: ?[][]const u8 = null,
    };

    var inline_stack: [DEFAULT_MAX_DEPTH]StrFrame = undefined;
    var heap_stack: ?[]StrFrame = null;
    defer if (heap_stack) |hs| allocator.free(hs);

    const stack: []StrFrame = if (opts.max_depth <= DEFAULT_MAX_DEPTH)
        inline_stack[0..opts.max_depth]
    else blk: {
        const hs = allocator.alloc(StrFrame, opts.max_depth) catch return error.OutOfMemory;
        heap_stack = hs;
        break :blk hs;
    };

    var depth: usize = 0;
    defer {
        for (stack[0..depth]) |f| {
            if (f.sorted_keys) |sk| allocator.free(sk);
        }
    }

    var cur_val: JSValue = value;
    const State = enum { emit_value, step_container };

    state: switch (State.emit_value) {
        .emit_value => {
            switch (cur_val.unpack()) {
                .undefined, .symbol, .function, .temporal, .null => {
                    try ensureCap(allocator, &buf, out_len, 4);
                    @memcpy(buf[out_len..][0..4], "null");
                    out_len += 4;
                    continue :state .step_container;
                },
                .boolean => |b| {
                    if (b) {
                        try ensureCap(allocator, &buf, out_len, 4);
                        @memcpy(buf[out_len..][0..4], "true");
                        out_len += 4;
                    } else {
                        try ensureCap(allocator, &buf, out_len, 5);
                        @memcpy(buf[out_len..][0..5], "false");
                        out_len += 5;
                    }
                    continue :state .step_container;
                },
                .number => |n| {
                    try ensureCap(allocator, &buf, out_len, number_fmt.MAX_NUMBER_BYTES);
                    const end = number_fmt.writeF64(buf.ptr + out_len, n);
                    out_len = @intFromPtr(end) - @intFromPtr(buf.ptr);
                    continue :state .step_container;
                },
                .string => |box| {
                    const s = box.value.data;
                    try ensureCap(allocator, &buf, out_len, s.len * 6 + 34);
                    const end = simd.writeQuotedStringRaw(buf.ptr + out_len, s);
                    out_len = @intFromPtr(end) - @intFromPtr(buf.ptr);
                    continue :state .step_container;
                },
                .date => |box| {
                    const iso = box.value.toISOString(allocator) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            try ensureCap(allocator, &buf, out_len, 4);
                            @memcpy(buf[out_len..][0..4], "null");
                            out_len += 4;
                            continue :state .step_container;
                        },
                    };
                    defer allocator.free(iso);
                    try ensureCap(allocator, &buf, out_len, iso.len * 6 + 34);
                    const end = simd.writeQuotedStringRaw(buf.ptr + out_len, iso);
                    out_len = @intFromPtr(end) - @intFromPtr(buf.ptr);
                    continue :state .step_container;
                },
                .array => |box| {
                    const ptr_id = @intFromPtr(box);
                    for (stack[0..depth]) |f| {
                        if (f.ptr_id == ptr_id) return error.CircularStructure;
                    }
                    const slice = box.value.toSlice();
                    if (slice.len == 0) {
                        try ensureCap(allocator, &buf, out_len, 2);
                        buf[out_len] = '[';
                        buf[out_len + 1] = ']';
                        out_len += 2;
                        continue :state .step_container;
                    }
                    if (depth >= opts.max_depth) return error.DepthExceeded;
                    try ensureCap(allocator, &buf, out_len, 1);
                    buf[out_len] = '[';
                    out_len += 1;
                    stack[depth] = .{
                        .kind = .array,
                        .ptr_id = ptr_id,
                        .cursor = 0,
                        .need_comma = false,
                        .array_items = slice,
                    };
                    depth += 1;
                    continue :state .step_container;
                },
                .object => |box| {
                    const ptr_id = @intFromPtr(box);
                    for (stack[0..depth]) |f| {
                        if (f.ptr_id == ptr_id) return error.CircularStructure;
                    }
                    if (box.value.cached_len == 0 and box.value.properties.count() == 0) {
                        try ensureCap(allocator, &buf, out_len, 2);
                        buf[out_len] = '{';
                        buf[out_len + 1] = '}';
                        out_len += 2;
                        continue :state .step_container;
                    }
                    if (depth >= opts.max_depth) return error.DepthExceeded;
                    try ensureCap(allocator, &buf, out_len, 1);
                    buf[out_len] = '{';
                    out_len += 1;

                    if (!objectNeedsSort(&box.value)) {
                        stack[depth] = .{
                            .kind = .object_fast,
                            .ptr_id = ptr_id,
                            .cursor = 0,
                            .need_comma = false,
                            .obj_val = cur_val,
                        };
                    } else {
                        const sk = box.value.keys(allocator) catch return error.OutOfMemory;
                        stack[depth] = .{
                            .kind = .object_sorted,
                            .ptr_id = ptr_id,
                            .cursor = 0,
                            .need_comma = false,
                            .obj_val = cur_val,
                            .sorted_keys = sk,
                        };
                    }
                    depth += 1;
                    continue :state .step_container;
                },
                .regex, .map, .set, .@"error", .promise, .proxy, .array_buffer, .data_view => {
                    try ensureCap(allocator, &buf, out_len, 2);
                    buf[out_len] = '{';
                    buf[out_len + 1] = '}';
                    out_len += 2;
                    continue :state .step_container;
                },
                .typed_array => |box| {
                    try writeTypedArrayRaw(allocator, &buf, &out_len, &box.value);
                    continue :state .step_container;
                },
                .bigint => return error.Unserializable,
            }
        },
        .step_container => {
            if (depth == 0) break :state;
            const f = &stack[depth - 1];
            switch (f.kind) {
                .array => {
                    if (f.cursor >= f.array_items.len) {
                        try ensureCap(allocator, &buf, out_len, 1);
                        buf[out_len] = ']';
                        out_len += 1;
                        depth -= 1;
                        continue :state .step_container;
                    }
                    if (f.need_comma) {
                        try ensureCap(allocator, &buf, out_len, 1);
                        buf[out_len] = ',';
                        out_len += 1;
                    } else {
                        f.need_comma = true;
                    }
                    const item = f.array_items[f.cursor];
                    f.cursor += 1;
                    if (isUnserializable(item)) {
                        try ensureCap(allocator, &buf, out_len, 4);
                        @memcpy(buf[out_len..][0..4], "null");
                        out_len += 4;
                        continue :state .step_container;
                    }
                    cur_val = item;
                    continue :state .emit_value;
                },
                .object_fast => {
                    const props = &f.obj_val.asObject().value.properties;
                    const ks = props.keys();
                    const vs = props.values();
                    while (f.cursor < ks.len) {
                        const i = f.cursor;
                        f.cursor += 1;
                        const prop = vs[i];
                        if (!prop.descriptor.enumerable) continue;
                        const key = ks[i];
                        if (key.len > 0 and key[0] == 0) continue;
                        if (isUnserializable(prop.value)) continue;

                        try ensureCap(allocator, &buf, out_len, key.len * 6 + 36);
                        if (f.need_comma) {
                            buf[out_len] = ',';
                            out_len += 1;
                        } else {
                            f.need_comma = true;
                        }
                        const end = simd.writeQuotedStringRaw(buf.ptr + out_len, key);
                        end[0] = ':';
                        out_len = @intFromPtr(end + 1) - @intFromPtr(buf.ptr);
                        cur_val = prop.value;
                        continue :state .emit_value;
                    }
                    try ensureCap(allocator, &buf, out_len, 1);
                    buf[out_len] = '}';
                    out_len += 1;
                    depth -= 1;
                    continue :state .step_container;
                },
                .object_sorted => {
                    const sk = f.sorted_keys.?;
                    const obj = &f.obj_val.asObject().value;
                    while (f.cursor < sk.len) {
                        const key = sk[f.cursor];
                        f.cursor += 1;
                        if (key.len > 0 and key[0] == 0) continue;
                        const v = obj.get(key).?;
                        if (isUnserializable(v)) continue;

                        try ensureCap(allocator, &buf, out_len, key.len * 6 + 36);
                        if (f.need_comma) {
                            buf[out_len] = ',';
                            out_len += 1;
                        } else {
                            f.need_comma = true;
                        }
                        const end = simd.writeQuotedStringRaw(buf.ptr + out_len, key);
                        end[0] = ':';
                        out_len = @intFromPtr(end + 1) - @intFromPtr(buf.ptr);
                        cur_val = v;
                        continue :state .emit_value;
                    }
                    allocator.free(sk);
                    f.sorted_keys = null;
                    try ensureCap(allocator, &buf, out_len, 1);
                    buf[out_len] = '}';
                    out_len += 1;
                    depth -= 1;
                    continue :state .step_container;
                },
            }
        },
    }

    if (out_len == buf.len) return buf;
    return allocator.realloc(buf, out_len) catch return error.OutOfMemory;
}

inline fn objectNeedsSort(obj: anytype) bool {
    if (obj.cached_len > 0) return true;
    for (obj.properties.keys()) |k| {
        if (k.len > 0 and k[0] >= '0' and k[0] <= '9') return true;
    }
    return false;
}

fn writeTypedArrayRaw(allocator: Allocator, buf: *[]u8, out_len: *usize, box: *zvalue.TypedArrayBox) JSONError!void {
    if (box.kind == .i64 or box.kind == .u64) return error.Unserializable;
    const arraybuf = &box.owner.asArrayBuffer().value;
    try ensureCap(allocator, buf, out_len.*, 2);
    buf.*[out_len.*] = '{';
    out_len.* += 1;

    switch (box.kind) {
        inline .i8, .u8, .u8_clamped, .i16, .u16, .i32, .u32, .f32, .f64 => |kind| {
            const T = comptime switch (kind) {
                .i8 => i8,
                .u8, .u8_clamped => u8,
                .i16 => i16,
                .u16 => u16,
                .i32 => i32,
                .u32 => u32,
                .f32 => f32,
                .f64 => f64,
                else => unreachable,
            };
            const view = zbuffer.TypedArrayView(T).init(arraybuf, box.byte_offset, box.len) catch unreachable;
            var i: usize = 0;
            while (i < box.len) : (i += 1) {
                // Worst case per element: ',' + '"' + 20-digit index + '":' + 32-byte number = 56 bytes.
                try ensureCap(allocator, buf, out_len.*, 64);
                var dst = buf.*.ptr + out_len.*;
                if (i != 0) {
                    dst[0] = ',';
                    dst += 1;
                }
                dst[0] = '"';
                dst = number_fmt.writeU64(dst + 1, i);
                dst[0] = '"';
                dst[1] = ':';
                dst += 2;
                const v = view.get(i) catch unreachable;
                if (T == f32 or T == f64) {
                    dst = number_fmt.writeF64(dst, v);
                } else if (@typeInfo(T).int.signedness == .signed) {
                    dst = number_fmt.writeI64(dst, v);
                } else {
                    dst = number_fmt.writeU64(dst, v);
                }
                out_len.* = @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
            }
        },
        .i64, .u64 => unreachable,
    }

    try ensureCap(allocator, buf, out_len.*, 1);
    buf.*[out_len.*] = '}';
    out_len.* += 1;
}

inline fn ensureCap(allocator: Allocator, buf: *[]u8, used: usize, extra: usize) JSONError!void {
    const needed = std.math.add(usize, used, extra) catch return error.OutOfMemory;
    if (needed <= buf.len) return;
    var new_cap = buf.len *| 2;
    if (new_cap < needed) new_cap = needed;
    const next = allocator.realloc(buf.*, new_cap) catch return error.OutOfMemory;
    buf.* = next;
}
