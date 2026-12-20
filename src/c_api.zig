//! Zero-libc C-ABI v1 for libzjson (hardened FFI boundary).
//!
//! 100% pure-Zig RFC 8259 implementation using `std.heap.smp_allocator`.
//! Zero dependency on `z-value`, `z-interpreter`, `z-run`, or `libc` (in static builds).

const std = @import("std");
const zjson = @import("zjson.zig");

const alloc = std.heap.smp_allocator;
const INVALID_INDEX: usize = std.math.maxInt(usize);
const INVALID_TAG: u32 = std.math.maxInt(u32);

pub const ZJsonStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const empty_str: ZJsonStr = .{ .ptr = "", .len = 0 };
const null_str: ZJsonStr = .{ .ptr = null, .len = 0 };

fn toStr(s: []const u8) ZJsonStr {
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn zjson_abi_version() callconv(.c) u32 {
    return zjson.abi_version;
}

pub export fn zjson_version() callconv(.c) [*:0]const u8 {
    return zjson.version;
}

pub export fn zjson_validate(input: ?[*]const u8, input_len: usize, strict_utf8: bool) callconv(.c) c_int {
    if (input == null and input_len > 0) return -1;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    zjson.validateWithOptions(slice, .{ .strict_utf8 = strict_utf8 }) catch |err| {
        return switch (err) {
            error.UnexpectedToken => 1,
            error.UnexpectedEnd => 2,
            error.InvalidNumber => 3,
            error.InvalidString => 4,
            error.TrailingData => 5,
            error.DepthExceeded => 6,
            error.OutOfMemory => 7,
        };
    };
    return 0;
}

pub export fn zjson_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*zjson.Document {
    return zjson_parse_opts(input, input_len, zjson.limits.default_max_depth, true);
}

pub export fn zjson_parse_opts(
    input: ?[*]const u8,
    input_len: usize,
    max_depth: u32,
    strict_utf8: bool,
) callconv(.c) ?*zjson.Document {
    if (input == null and input_len > 0) return null;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    const doc_ptr = alloc.create(zjson.Document) catch return null;
    const eff_depth: u32 = if (max_depth == 0) zjson.limits.default_max_depth else max_depth;
    doc_ptr.* = zjson.parseWithOptions(alloc, slice, .{
        .max_depth = eff_depth,
        .strict_utf8 = strict_utf8,
    }) catch {
        alloc.destroy(doc_ptr);
        return null;
    };
    return doc_ptr;
}

pub export fn zjson_free(doc: ?*zjson.Document) callconv(.c) void {
    const d = doc orelse return;
    d.deinit();
    alloc.destroy(d);
}

pub export fn zjson_stringify(doc: ?*const zjson.Document, indent_spaces: usize) callconv(.c) ZJsonStr {
    const d = doc orelse return null_str;
    const s = if (indent_spaces == 0)
        d.stringify(alloc) catch return null_str
    else
        d.stringifyPretty(alloc, @min(indent_spaces, zjson.limits.max_indent_spaces)) catch return null_str;
    return if (s.len == 0) null_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn zjson_string_free(s: ZJsonStr) callconv(.c) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    alloc.free(p[0..s.len]);
}

pub export fn zjson_doc_root(doc: ?*const zjson.Document) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    return if (d.nodes.len > 0) 0 else INVALID_INDEX;
}

pub export fn zjson_doc_node_count(doc: ?*const zjson.Document) callconv(.c) usize {
    const d = doc orelse return 0;
    return d.nodes.len;
}

pub export fn zjson_node_tag(doc: ?*const zjson.Document, idx: usize) callconv(.c) u32 {
    const d = doc orelse return INVALID_TAG;
    if (idx >= d.nodes.len) return INVALID_TAG;
    return @backingInt(d.nodes[idx].tag());
}

pub export fn zjson_node_bool(doc: ?*const zjson.Document, idx: usize) callconv(.c) bool {
    const d = doc orelse return false;
    if (idx >= d.nodes.len) return false;
    return d.nodes[idx].tag() == .bool_true;
}

pub export fn zjson_node_i64(doc: ?*const zjson.Document, idx: usize) callconv(.c) i64 {
    const d = doc orelse return 0;
    const v = d.nodeAt(idx) orelse return 0;
    return v.asInt() orelse 0;
}

pub export fn zjson_node_u64(doc: ?*const zjson.Document, idx: usize) callconv(.c) u64 {
    const d = doc orelse return 0;
    const v = d.nodeAt(idx) orelse return 0;
    return v.asUint() orelse 0;
}

pub export fn zjson_node_f64(doc: ?*const zjson.Document, idx: usize) callconv(.c) f64 {
    const d = doc orelse return 0.0;
    const v = d.nodeAt(idx) orelse return 0.0;
    return v.asFloat() orelse 0.0;
}

pub export fn zjson_node_str(doc: ?*const zjson.Document, idx: usize) callconv(.c) ZJsonStr {
    const d = doc orelse return empty_str;
    const v = d.nodeAt(idx) orelse return empty_str;
    return toStr(v.asString() orelse "");
}

pub export fn zjson_node_len(doc: ?*const zjson.Document, idx: usize) callconv(.c) usize {
    const d = doc orelse return 0;
    const v = d.nodeAt(idx) orelse return 0;
    return v.len();
}

pub export fn zjson_array_first(doc: ?*const zjson.Document, arr_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (arr_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[arr_idx];
    if (n.tag() != .array or n.countOrLen() == 0) return INVALID_INDEX;
    return arr_idx + 1;
}

pub export fn zjson_array_next(doc: ?*const zjson.Document, arr_idx: usize, elem_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (arr_idx >= d.nodes.len or elem_idx <= arr_idx or elem_idx >= d.nodes.len) return INVALID_INDEX;
    const arr = d.nodes[arr_idx];
    if (arr.tag() != .array) return INVALID_INDEX;
    const end_idx = arr_idx + @as(usize, @intCast(arr.payload.u));
    if (elem_idx >= end_idx) return INVALID_INDEX;
    const next_idx = zjson.document.nextSiblingIdx(d.nodes, elem_idx);
    return if (next_idx < end_idx) next_idx else INVALID_INDEX;
}

pub export fn zjson_array_at(doc: ?*const zjson.Document, arr_idx: usize, index: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    const v = d.nodeAt(arr_idx) orelse return INVALID_INDEX;
    const elem = v.at(index) orelse return INVALID_INDEX;
    return elem.idx;
}

pub export fn zjson_object_first(doc: ?*const zjson.Document, obj_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (obj_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[obj_idx];
    if (n.tag() != .object or n.countOrLen() == 0) return INVALID_INDEX;
    return obj_idx + 1;
}

pub export fn zjson_object_next(doc: ?*const zjson.Document, obj_idx: usize, key_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (obj_idx >= d.nodes.len or key_idx <= obj_idx or key_idx >= d.nodes.len or d.nodes.len - key_idx < 2) return INVALID_INDEX;
    const obj = d.nodes[obj_idx];
    if (obj.tag() != .object) return INVALID_INDEX;
    const end_idx = obj_idx + @as(usize, @intCast(obj.payload.u));
    if (key_idx >= end_idx) return INVALID_INDEX;
    const val_idx = key_idx + 1;
    const next_key = zjson.document.nextSiblingIdx(d.nodes, val_idx);
    return if (next_key < end_idx) next_key else INVALID_INDEX;
}

pub export fn zjson_object_key(doc: ?*const zjson.Document, key_idx: usize) callconv(.c) ZJsonStr {
    return zjson_node_str(doc, key_idx);
}

pub export fn zjson_object_val(doc: ?*const zjson.Document, key_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (key_idx >= d.nodes.len or d.nodes.len - key_idx < 2) return INVALID_INDEX;
    return key_idx + 1;
}

pub export fn zjson_object_get(
    doc: ?*const zjson.Document,
    obj_idx: usize,
    key: ?[*]const u8,
    key_len: usize,
) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (key == null and key_len > 0) return INVALID_INDEX;
    const v = d.nodeAt(obj_idx) orelse return INVALID_INDEX;
    const key_slice: []const u8 = if (key) |p| p[0..key_len] else "";
    const found = v.get(key_slice) orelse return INVALID_INDEX;
    return found.idx;
}
