//! High-performance flat-arena JSON Document DOM, serializer, and validator.
//!
//! Architecture:
//! - Single contiguous allocation per `Document`:
//!   `[ mutable copy of input (+32 B zero pad) | pre-order flat Node tape ]`
//! - 16-byte `Node` records (4 nodes per 64-byte L1 cache line) with O(1)
//!   container `.len()` and O(1) subtree skip.
//! - In-situ string unescaping inside the internal input copy (zero per-string
//!   allocations; clean ASCII strings are flagged for `@memcpy` serialization).
//! - Fully iterative `labeled switch` parser and serializer (immune to C-stack
//!   overflow, with configurable `ParseOptions.max_depth`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const simd = @import("simd.zig");
const number_parse = @import("number_parse.zig");
const number_fmt = @import("number_fmt.zig");

/// Default maximum nesting depth for arrays and objects.
pub const DEFAULT_MAX_DEPTH: u32 = 1024;

/// Errors reported while parsing, validating, or serializing JSON.
pub const JSONError = error{
    UnexpectedToken,
    UnexpectedEnd,
    InvalidNumber,
    InvalidString,
    TrailingData,
    /// Input nesting exceeded `ParseOptions.max_depth`.
    DepthExceeded,
    OutOfMemory,
};

/// Configuration options for parsing and validation.
pub const ParseOptions = struct {
    /// Maximum allowed container nesting depth (`[` / `{`).
    max_depth: u32 = DEFAULT_MAX_DEPTH,
    /// When `true` (default, RFC 8259 §8.1), enforces strict RFC 3629 UTF-8 on
    /// all string content (rejecting invalid UTF-8 byte sequences and lone
    /// `\uD800..\uDFFF` surrogates). When `false`, preserves lone surrogates
    /// as WTF-8 for runtimes that need ECMAScript/UTF-16 compatibility.
    strict_utf8: bool = true,
};

/// Tag identifying the kind of value stored in a `Node`.
pub const NodeTag = enum(u4) {
    null_val = 0,
    bool_false = 1,
    bool_true = 2,
    int = 3,
    uint = 4,
    float = 5,
    string = 6,
    array = 7,
    object = 8,
};

/// Bit flag in `Node.meta` marking a `.string` node as pure printable ASCII
/// without `"`, `\`, control bytes `< 0x20`, or bytes `>= 0x80`.
pub const FLAG_CLEAN_ASCII: u64 = 1 << 4;

/// Compact 16-byte flat DOM node stored in pre-order inside `Document.nodes`.
pub const Node = extern struct {
    /// Low 4 bits: `NodeTag`. Bit 4: `FLAG_CLEAN_ASCII`.
    /// Upper 56 bits: byte length for `.string`, element/pair count for `.array`/`.object`.
    meta: u64,
    /// Tag-dependent payload:
    /// - `.int`: `i` (`i64`)
    /// - `.uint`: `u` (`u64`)
    /// - `.float`: `f` (`f64`)
    /// - `.string`: `u` = byte offset into `Document.text_buf`
    /// - `.array` / `.object`: `u` = subtree node count (including self) for O(1) skip
    payload: extern union {
        u: u64,
        i: i64,
        f: f64,
    },

    pub inline fn tag(self: Node) NodeTag {
        return @fromBackingInt(@intCast(@as(u4, @truncate(self.meta & 0xF))));
    }

    pub inline fn countOrLen(self: Node) usize {
        return @intCast(self.meta >> 8);
    }

    pub inline fn isCleanAscii(self: Node) bool {
        return (self.meta & FLAG_CLEAN_ASCII) != 0;
    }
};

comptime {
    if (@sizeOf(Node) != 16) @compileError("Node must be exactly 16 bytes");
}

/// Owned, flat-arena JSON document. Free all memory in O(1) via `deinit()`.
pub const Document = struct {
    allocator: Allocator,
    backing: []align(@alignOf(Node)) u8,
    text_ptr: [*]const u8,
    input_len: usize,
    nodes: []const Node,
    max_depth_seen: u32,

    /// Parse `text` into a single-allocation `Document` using default options.
    pub fn parse(allocator: Allocator, text: []const u8) JSONError!Document {
        return parseWithOptions(allocator, text, .{});
    }

    /// Parse `text` into a single-allocation `Document` with custom options.
    pub fn parseWithOptions(allocator: Allocator, text: []const u8, opts: ParseOptions) JSONError!Document {
        const text_with_pad = std.math.add(usize, text.len, simd.PAD_BYTES) catch return error.OutOfMemory;
        const text_aligned = std.mem.alignForward(usize, text_with_pad, @alignOf(Node));
        // Mathematically guaranteed upper bound on valid JSON (and any prefix
        // obeying `pos + depth <= text.len`): nodes <= text.len / 2 + 2.
        const max_nodes: usize = (text.len / 2) + 2;
        // For small inputs allocate exact upper bound once; for larger inputs
        // start with a realistic estimate (~6 B/node) that avoids >10 MB mmap
        // thresholds while growing via realloc only on pathological inputs.
        var node_cap: usize = if (text.len <= 8192) max_nodes else @min(max_nodes, @max((text.len / 6) + 64, 1024));
        const init_nodes_bytes = std.math.mul(usize, node_cap, @sizeOf(Node)) catch return error.OutOfMemory;
        const total_bytes = std.math.add(usize, text_aligned, init_nodes_bytes) catch return error.OutOfMemory;

        var backing = allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(Node)), total_bytes) catch return error.OutOfMemory;
        errdefer allocator.free(backing);

        if (text.len > 0) {
            @memcpy(backing[0..text.len], text);
        }
        @memset(backing[text.len .. text.len + simd.PAD_BYTES], 0);

        var buf: [*]u8 = backing.ptr;
        var nodes: [*]Node = @ptrCast(@alignCast(backing.ptr + text_aligned));

        var pos: usize = 0;
        var node_idx: usize = 0;
        var depth: usize = 0;
        var max_depth_seen: u32 = 0;

        // Active container kept in CPU registers; ancestor chain lives in-place
        // inside open container `Node` headers (zero stack array, zero heap spill).
        var cur_node_idx: usize = 0;
        var cur_count: usize = 0;
        var cur_is_object: bool = false;

        const State = enum {
            root_val,
            arr_val,
            arr_after,
            obj_key,
            obj_val,
            obj_after,
            close_container,
        };

        state: switch (State.root_val) {
            .root_val => {
                if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                switch (buf[pos]) {
                    '{' => {
                        if (opts.max_depth == 0) return error.DepthExceeded;
                        pos += 1;
                        if (pos >= text.len) return error.UnexpectedEnd;
                        const obj_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == '}') {
                            pos += 1;
                            nodes[obj_idx] = .{ .meta = @backingInt(NodeTag.object), .payload = .{ .u = 1 } };
                            break :state;
                        }
                        nodes[obj_idx].payload.u = 0;
                        cur_node_idx = obj_idx;
                        cur_count = 0;
                        cur_is_object = true;
                        depth = 1;
                        max_depth_seen = 1;
                        continue :state .obj_key;
                    },
                    '[' => {
                        if (opts.max_depth == 0) return error.DepthExceeded;
                        pos += 1;
                        if (pos >= text.len) return error.UnexpectedEnd;
                        const arr_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == ']') {
                            pos += 1;
                            nodes[arr_idx] = .{ .meta = @backingInt(NodeTag.array), .payload = .{ .u = 1 } };
                            break :state;
                        }
                        nodes[arr_idx].payload.u = 0;
                        cur_node_idx = arr_idx;
                        cur_count = 0;
                        cur_is_object = false;
                        depth = 1;
                        max_depth_seen = 1;
                        continue :state .arr_val;
                    },
                    '"' => {
                        const s = try parseStringInSitu(buf, pos, text.len, opts.strict_utf8);
                        nodes[node_idx] = .{
                            .meta = @backingInt(NodeTag.string) |
                                (if (s.clean_ascii) FLAG_CLEAN_ASCII else 0) |
                                (@as(u64, s.len) << 8),
                            .payload = .{ .u = s.offset },
                        };
                        node_idx += 1;
                        pos = s.next_pos;
                        break :state;
                    },
                    '-', '0'...'9' => {
                        const r = number_parse.parsePadded(buf, pos) catch return error.InvalidNumber;
                        nodes[node_idx] = switch (r.val) {
                            .int => |v| .{ .meta = @backingInt(NodeTag.int), .payload = .{ .i = v } },
                            .uint => |v| .{ .meta = @backingInt(NodeTag.uint), .payload = .{ .u = v } },
                            .float => |v| .{ .meta = @backingInt(NodeTag.float), .payload = .{ .f = v } },
                        };
                        node_idx += 1;
                        pos = r.end;
                        break :state;
                    },
                    't' => {
                        if (match4(buf + pos, "true")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_true), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            break :state;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'f' => {
                        if (match4(buf + pos, "fals") and buf[pos + 4] == 'e') {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_false), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 5;
                            break :state;
                        }
                        return if (pos + 5 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'n' => {
                        if (match4(buf + pos, "null")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.null_val), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            break :state;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    0 => return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken,
                    else => return error.UnexpectedToken,
                }
            },
            .arr_val => {
                if (node_idx >= node_cap) {
                    try growBacking(allocator, &backing, text_aligned, max_nodes, &buf, &nodes, &node_cap);
                }
                if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                switch (buf[pos]) {
                    '-', '0'...'9' => {
                        const r = number_parse.parsePadded(buf, pos) catch return error.InvalidNumber;
                        nodes[node_idx] = switch (r.val) {
                            .int => |v| .{ .meta = @backingInt(NodeTag.int), .payload = .{ .i = v } },
                            .uint => |v| .{ .meta = @backingInt(NodeTag.uint), .payload = .{ .u = v } },
                            .float => |v| .{ .meta = @backingInt(NodeTag.float), .payload = .{ .f = v } },
                        };
                        node_idx += 1;
                        pos = r.end;
                        cur_count += 1;
                        continue :state .arr_after;
                    },
                    '"' => {
                        const s = try parseStringInSitu(buf, pos, text.len, opts.strict_utf8);
                        nodes[node_idx] = .{
                            .meta = @backingInt(NodeTag.string) |
                                (if (s.clean_ascii) FLAG_CLEAN_ASCII else 0) |
                                (@as(u64, s.len) << 8),
                            .payload = .{ .u = s.offset },
                        };
                        node_idx += 1;
                        pos = s.next_pos;
                        cur_count += 1;
                        continue :state .arr_after;
                    },
                    '[' => {
                        if (depth >= opts.max_depth) return error.DepthExceeded;
                        pos += 1;
                        if (pos + depth >= text.len) return error.UnexpectedEnd;
                        const arr_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == ']') {
                            pos += 1;
                            nodes[arr_idx] = .{ .meta = @backingInt(NodeTag.array), .payload = .{ .u = 1 } };
                            cur_count += 1;
                            continue :state .arr_after;
                        }
                        nodes[cur_node_idx].meta = @backingInt(NodeTag.array) | (@as(u64, cur_count) << 8);
                        nodes[arr_idx].payload.u = arr_idx - cur_node_idx;
                        cur_node_idx = arr_idx;
                        cur_count = 0;
                        cur_is_object = false;
                        depth += 1;
                        if (depth > max_depth_seen) max_depth_seen = @intCast(depth);
                        continue :state .arr_val;
                    },
                    '{' => {
                        if (depth >= opts.max_depth) return error.DepthExceeded;
                        pos += 1;
                        if (pos + depth >= text.len) return error.UnexpectedEnd;
                        const obj_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == '}') {
                            pos += 1;
                            nodes[obj_idx] = .{ .meta = @backingInt(NodeTag.object), .payload = .{ .u = 1 } };
                            cur_count += 1;
                            continue :state .arr_after;
                        }
                        nodes[cur_node_idx].meta = @backingInt(NodeTag.array) | (@as(u64, cur_count) << 8);
                        nodes[obj_idx].payload.u = obj_idx - cur_node_idx;
                        cur_node_idx = obj_idx;
                        cur_count = 0;
                        cur_is_object = true;
                        depth += 1;
                        if (depth > max_depth_seen) max_depth_seen = @intCast(depth);
                        continue :state .obj_key;
                    },
                    't' => {
                        if (match4(buf + pos, "true")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_true), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            cur_count += 1;
                            continue :state .arr_after;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'f' => {
                        if (match4(buf + pos, "fals") and buf[pos + 4] == 'e') {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_false), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 5;
                            cur_count += 1;
                            continue :state .arr_after;
                        }
                        return if (pos + 5 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'n' => {
                        if (match4(buf + pos, "null")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.null_val), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            cur_count += 1;
                            continue :state .arr_after;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    0 => return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken,
                    else => return error.UnexpectedToken,
                }
            },
            .arr_after => {
                var c = buf[pos];
                if (c == ',') {
                    pos += 1;
                    continue :state .arr_val;
                }
                if (c == ']') {
                    pos += 1;
                    continue :state .close_container;
                }
                pos = simd.skipWsPadded(buf, pos);
                c = buf[pos];
                if (c == ',') {
                    pos += 1;
                    continue :state .arr_val;
                }
                if (c == ']') {
                    pos += 1;
                    continue :state .close_container;
                }
                return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken;
            },
            .obj_key => {
                if (node_idx + 2 > node_cap) {
                    try growBacking(allocator, &backing, text_aligned, max_nodes, &buf, &nodes, &node_cap);
                }
                if (buf[pos] != '"') {
                    pos = simd.skipWsPadded(buf, pos);
                    if (buf[pos] != '"') {
                        return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    }
                }
                const k = try parseStringInSitu(buf, pos, text.len, opts.strict_utf8);
                nodes[node_idx] = .{
                    .meta = @backingInt(NodeTag.string) |
                        (if (k.clean_ascii) FLAG_CLEAN_ASCII else 0) |
                        (@as(u64, k.len) << 8),
                    .payload = .{ .u = k.offset },
                };
                node_idx += 1;
                pos = k.next_pos;
                if (buf[pos] == ':') {
                    pos += 1;
                } else {
                    pos = simd.skipWsPadded(buf, pos);
                    if (buf[pos] != ':') {
                        return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    }
                    pos += 1;
                }
                continue :state .obj_val;
            },
            .obj_val => {
                if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                switch (buf[pos]) {
                    '"' => {
                        const s = try parseStringInSitu(buf, pos, text.len, opts.strict_utf8);
                        nodes[node_idx] = .{
                            .meta = @backingInt(NodeTag.string) |
                                (if (s.clean_ascii) FLAG_CLEAN_ASCII else 0) |
                                (@as(u64, s.len) << 8),
                            .payload = .{ .u = s.offset },
                        };
                        node_idx += 1;
                        pos = s.next_pos;
                        cur_count += 1;
                        continue :state .obj_after;
                    },
                    '-', '0'...'9' => {
                        const r = number_parse.parsePadded(buf, pos) catch return error.InvalidNumber;
                        nodes[node_idx] = switch (r.val) {
                            .int => |v| .{ .meta = @backingInt(NodeTag.int), .payload = .{ .i = v } },
                            .uint => |v| .{ .meta = @backingInt(NodeTag.uint), .payload = .{ .u = v } },
                            .float => |v| .{ .meta = @backingInt(NodeTag.float), .payload = .{ .f = v } },
                        };
                        node_idx += 1;
                        pos = r.end;
                        cur_count += 1;
                        continue :state .obj_after;
                    },
                    '{' => {
                        if (depth >= opts.max_depth) return error.DepthExceeded;
                        pos += 1;
                        if (pos + depth >= text.len) return error.UnexpectedEnd;
                        const obj_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == '}') {
                            pos += 1;
                            nodes[obj_idx] = .{ .meta = @backingInt(NodeTag.object), .payload = .{ .u = 1 } };
                            cur_count += 1;
                            continue :state .obj_after;
                        }
                        nodes[cur_node_idx].meta = @backingInt(NodeTag.object) | (@as(u64, cur_count) << 8);
                        nodes[obj_idx].payload.u = obj_idx - cur_node_idx;
                        cur_node_idx = obj_idx;
                        cur_count = 0;
                        cur_is_object = true;
                        depth += 1;
                        if (depth > max_depth_seen) max_depth_seen = @intCast(depth);
                        continue :state .obj_key;
                    },
                    '[' => {
                        if (depth >= opts.max_depth) return error.DepthExceeded;
                        pos += 1;
                        if (pos + depth >= text.len) return error.UnexpectedEnd;
                        const arr_idx = node_idx;
                        node_idx += 1;
                        if (simd.is_ws[buf[pos]]) pos = simd.skipWsPaddedKnown(buf, pos);
                        if (buf[pos] == ']') {
                            pos += 1;
                            nodes[arr_idx] = .{ .meta = @backingInt(NodeTag.array), .payload = .{ .u = 1 } };
                            cur_count += 1;
                            continue :state .obj_after;
                        }
                        nodes[cur_node_idx].meta = @backingInt(NodeTag.object) | (@as(u64, cur_count) << 8);
                        nodes[arr_idx].payload.u = arr_idx - cur_node_idx;
                        cur_node_idx = arr_idx;
                        cur_count = 0;
                        cur_is_object = false;
                        depth += 1;
                        if (depth > max_depth_seen) max_depth_seen = @intCast(depth);
                        continue :state .arr_val;
                    },
                    't' => {
                        if (match4(buf + pos, "true")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_true), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            cur_count += 1;
                            continue :state .obj_after;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'f' => {
                        if (match4(buf + pos, "fals") and buf[pos + 4] == 'e') {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.bool_false), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 5;
                            cur_count += 1;
                            continue :state .obj_after;
                        }
                        return if (pos + 5 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    'n' => {
                        if (match4(buf + pos, "null")) {
                            nodes[node_idx] = .{ .meta = @backingInt(NodeTag.null_val), .payload = .{ .u = 0 } };
                            node_idx += 1;
                            pos += 4;
                            cur_count += 1;
                            continue :state .obj_after;
                        }
                        return if (pos + 4 > text.len) error.UnexpectedEnd else error.UnexpectedToken;
                    },
                    0 => return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken,
                    else => return error.UnexpectedToken,
                }
            },
            .obj_after => {
                var c = buf[pos];
                if (c == ',') {
                    pos += 1;
                    continue :state .obj_key;
                }
                if (c == '}') {
                    pos += 1;
                    continue :state .close_container;
                }
                pos = simd.skipWsPadded(buf, pos);
                c = buf[pos];
                if (c == ',') {
                    pos += 1;
                    continue :state .obj_key;
                }
                if (c == '}') {
                    pos += 1;
                    continue :state .close_container;
                }
                return if (pos >= text.len) error.UnexpectedEnd else error.UnexpectedToken;
            },
            .close_container => {
                const parent_off: usize = @intCast(nodes[cur_node_idx].payload.u);
                const tag_bits: u64 = @backingInt(if (cur_is_object) NodeTag.object else NodeTag.array);
                nodes[cur_node_idx] = .{
                    .meta = tag_bits | (@as(u64, cur_count) << 8),
                    .payload = .{ .u = node_idx - cur_node_idx },
                };
                depth -= 1;
                if (depth == 0) break :state;
                cur_node_idx -= parent_off;
                const pmeta = nodes[cur_node_idx].meta;
                cur_count = @as(usize, @intCast(pmeta >> 8)) + 1;
                cur_is_object = (pmeta & 0xF) == @backingInt(NodeTag.object);
                if (cur_is_object) continue :state .obj_after else continue :state .arr_after;
            },
        }

        pos = simd.skipWsPadded(buf, pos);
        if (pos != text.len) return error.TrailingData;

        std.debug.assert(node_idx <= max_nodes);

        return .{
            .allocator = allocator,
            .backing = backing,
            .text_ptr = backing.ptr,
            .input_len = text.len,
            .nodes = nodes[0..node_idx],
            .max_depth_seen = max_depth_seen,
        };
    }

    /// Release all memory owned by this document in a single deallocation.
    pub fn deinit(self: *Document) void {
        self.allocator.free(self.backing);
        self.* = undefined;
    }

    /// Return a lightweight handle to the root JSON value.
    pub inline fn root(self: *const Document) Value {
        return .{ .doc = self, .idx = 0 };
    }

    /// Total number of raw flat-arena nodes (including object key nodes).
    pub inline fn nodeCount(self: *const Document) usize {
        return self.nodes.len;
    }

    /// Return a `Value` handle for a raw tape index, or `null` if out of bounds.
    pub inline fn nodeAt(self: *const Document, idx: usize) ?Value {
        if (idx >= self.nodes.len) return null;
        return .{ .doc = self, .idx = idx };
    }

    /// Stream compact JSON directly to a `std.Io.Writer` (for `"{f}"` formatting)
    /// without allocating the full serialized string.
    ///
    /// Returns `error.WriteFailed` safely if container nesting exceeds `DEFAULT_MAX_DEPTH` (1024).
    pub fn format(self: *const Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.nodes.len == 0) return;
        return self.root().format(w);
    }

    /// Serialize this document with human-readable indentation (`indent_spaces`
    /// spaces per nesting level, clamped to 16). When `indent_spaces == 0`,
    /// delegates directly to the SIMD compact `stringify` fast-path.
    /// Caller owns the returned slice and must free it with `allocator.free()`.
    pub fn stringifyPretty(self: *const Document, allocator: Allocator, indent_spaces: usize) JSONError![]u8 {
        if (indent_spaces == 0) return self.stringify(allocator);
        const step: usize = @min(indent_spaces, 16);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        out.ensureTotalCapacity(allocator, @max(self.input_len + 128, 256)) catch return error.OutOfMemory;

        const Frame = struct {
            remaining: usize,
            is_object: bool,
            need_comma: bool,
        };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(allocator);

        var node_idx: usize = 0;
        const nodes = self.nodes;

        while (true) {
            if (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                if (top.remaining == 0) {
                    const is_obj = top.is_object;
                    _ = stack.pop();
                    out.append(allocator, '\n') catch return error.OutOfMemory;
                    try appendIndent(allocator, &out, stack.items.len * step);
                    out.append(allocator, if (is_obj) '}' else ']') catch return error.OutOfMemory;
                    if (stack.items.len == 0) break;
                    continue;
                }
                if (top.need_comma) {
                    out.append(allocator, ',') catch return error.OutOfMemory;
                }
                top.need_comma = true;
                top.remaining -= 1;
                out.append(allocator, '\n') catch return error.OutOfMemory;
                try appendIndent(allocator, &out, stack.items.len * step);

                if (top.is_object) {
                    const key_node = nodes[node_idx];
                    node_idx += 1;
                    const key_slice = self.text_ptr[@intCast(key_node.payload.u)..][0..key_node.countOrLen()];
                    try appendQuotedString(allocator, &out, key_slice, key_node.isCleanAscii());
                    out.appendSlice(allocator, ": ") catch return error.OutOfMemory;
                }
            }

            const n = nodes[node_idx];
            node_idx += 1;
            switch (n.tag()) {
                .null_val => out.appendSlice(allocator, "null") catch return error.OutOfMemory,
                .bool_true => out.appendSlice(allocator, "true") catch return error.OutOfMemory,
                .bool_false => out.appendSlice(allocator, "false") catch return error.OutOfMemory,
                .int => {
                    var tmp: [32]u8 = undefined;
                    const end_ptr = number_fmt.writeI64(&tmp, n.payload.i);
                    const len = @intFromPtr(end_ptr) - @intFromPtr(&tmp);
                    out.appendSlice(allocator, tmp[0..len]) catch return error.OutOfMemory;
                },
                .uint => {
                    var tmp: [32]u8 = undefined;
                    const end_ptr = number_fmt.writeU64(&tmp, n.payload.u);
                    const len = @intFromPtr(end_ptr) - @intFromPtr(&tmp);
                    out.appendSlice(allocator, tmp[0..len]) catch return error.OutOfMemory;
                },
                .float => {
                    var tmp: [48]u8 = undefined;
                    const end_ptr = number_fmt.writeF64(&tmp, n.payload.f);
                    const len = @intFromPtr(end_ptr) - @intFromPtr(&tmp);
                    out.appendSlice(allocator, tmp[0..len]) catch return error.OutOfMemory;
                },
                .string => {
                    const s = self.text_ptr[@intCast(n.payload.u)..][0..n.countOrLen()];
                    try appendQuotedString(allocator, &out, s, n.isCleanAscii());
                },
                .array => {
                    const count = n.countOrLen();
                    if (count == 0) {
                        out.appendSlice(allocator, "[]") catch return error.OutOfMemory;
                    } else {
                        out.append(allocator, '[') catch return error.OutOfMemory;
                        stack.append(allocator, .{ .remaining = count, .is_object = false, .need_comma = false }) catch return error.OutOfMemory;
                        continue;
                    }
                },
                .object => {
                    const count = n.countOrLen();
                    if (count == 0) {
                        out.appendSlice(allocator, "{}") catch return error.OutOfMemory;
                    } else {
                        out.append(allocator, '{') catch return error.OutOfMemory;
                        stack.append(allocator, .{ .remaining = count, .is_object = true, .need_comma = false }) catch return error.OutOfMemory;
                        continue;
                    }
                },
            }

            if (stack.items.len == 0) break;
        }

        return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    /// Serialize this document back to compact JSON text.
    /// Caller owns the returned slice and must free it with `allocator.free()`.
    pub fn stringify(self: *const Document, allocator: Allocator) JSONError![]u8 {
        const init_cap = @max(self.input_len + 128, 256);
        var buf = allocator.alloc(u8, init_cap) catch return error.OutOfMemory;
        errdefer allocator.free(buf);
        const out_len = try self.stringifyIntoRaw(allocator, &buf);
        if (out_len == buf.len) return buf;
        return allocator.realloc(buf, out_len) catch return error.OutOfMemory;
    }

    /// Serialize this document into a caller-managed `ArrayList(u8)`, replacing
    /// its previous contents while retaining allocated capacity across calls.
    pub fn stringifyInto(self: *const Document, allocator: Allocator, list: *std.ArrayList(u8)) JSONError![]const u8 {
        const needed = @max(self.input_len + 128, 256);
        list.ensureTotalCapacity(allocator, needed) catch return error.OutOfMemory;
        var buf = list.allocatedSlice();
        const out_len = self.stringifyIntoRaw(allocator, &buf) catch |e| {
            list.items = buf[0..0];
            list.capacity = buf.len;
            return e;
        };
        list.items = buf[0..out_len];
        list.capacity = buf.len;
        return list.items;
    }

    fn stringifyIntoRaw(self: *const Document, allocator: Allocator, buf: *[]u8) JSONError!usize {
        var dst: [*]u8 = buf.*.ptr;
        var end: [*]u8 = buf.*.ptr + buf.*.len;

        const StrFrame = struct {
            remaining: usize,
            is_object: bool,
        };

        const INLINE_DEPTH = 64;
        var inline_stack: [INLINE_DEPTH]StrFrame = undefined;
        var heap_stack: ?[]StrFrame = null;
        defer if (heap_stack) |hs| allocator.free(hs);

        const stack: []StrFrame = if (self.max_depth_seen <= INLINE_DEPTH)
            inline_stack[0..INLINE_DEPTH]
        else blk: {
            const hs = allocator.alloc(StrFrame, self.max_depth_seen) catch return error.OutOfMemory;
            heap_stack = hs;
            break :blk hs;
        };

        var depth: usize = 0;
        var cur_rem: usize = 0;
        var cur_is_obj: bool = false;
        var idx: usize = 1;
        const nodes = self.nodes;
        const text_ptr = self.text_ptr;

        // Handle root node directly (avoids depth == 0 checks inside hot loops).
        const root_node = nodes[0];
        switch (root_node.tag()) {
            .null_val => {
                dst[0..4].* = "null".*;
                return 4;
            },
            .bool_true => {
                dst[0..4].* = "true".*;
                return 4;
            },
            .bool_false => {
                dst[0..5].* = "false".*;
                return 5;
            },
            .int => {
                dst = number_fmt.writeI64(dst, root_node.payload.i);
                return @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
            },
            .uint => {
                dst = number_fmt.writeU64(dst, root_node.payload.u);
                return @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
            },
            .float => {
                dst = number_fmt.writeF64(dst, root_node.payload.f);
                return @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
            },
            .string => {
                const slen = root_node.countOrLen();
                const s = text_ptr[@intCast(root_node.payload.u)..][0..slen];
                if (root_node.isCleanAscii()) {
                    const need = try checkedNeed(slen, 1, 4);
                    if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                        try growPtr(allocator, buf, &dst, &end, need);
                    }
                    dst = simd.writeCleanStringRaw(dst, s);
                } else {
                    const need = try checkedNeed(slen, 6, 38);
                    if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                        try growPtr(allocator, buf, &dst, &end, need);
                    }
                    dst = simd.writeQuotedStringRaw(dst, s);
                }
                return @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
            },
            .array => {
                const count = root_node.countOrLen();
                if (count == 0) {
                    dst[0..2].* = "[]".*;
                    return 2;
                }
                dst[0] = '[';
                dst += 1;
                cur_rem = count;
                cur_is_obj = false;
                depth = 1;
            },
            .object => {
                const count = root_node.countOrLen();
                if (count == 0) {
                    dst[0..2].* = "{}".*;
                    return 2;
                }
                dst[0] = '{';
                dst += 1;
                cur_rem = count;
                cur_is_obj = true;
                depth = 1;
            },
        }

        const State = enum { arr_loop, obj_loop };

        state: switch (if (cur_is_obj) State.obj_loop else State.arr_loop) {
            .arr_loop => {
                while (cur_rem > 0) {
                    const node = nodes[idx];
                    idx += 1;
                    cur_rem -= 1;
                    switch (node.tag()) {
                        .string => {
                            const slen = node.countOrLen();
                            const s = text_ptr[@intCast(node.payload.u)..][0..slen];
                            if (node.isCleanAscii()) {
                                const need = try checkedNeed(slen, 1, 4);
                                if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                                    try growPtr(allocator, buf, &dst, &end, need);
                                }
                                dst = simd.writeCleanStringRaw(dst, s);
                            } else {
                                const need = try checkedNeed(slen, 6, 38);
                                if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                                    try growPtr(allocator, buf, &dst, &end, need);
                                }
                                dst = simd.writeQuotedStringRaw(dst, s);
                            }
                            dst[0] = ',';
                            dst += 1;
                        },
                        .float => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 48) {
                                try growPtr(allocator, buf, &dst, &end, 48);
                            }
                            dst = number_fmt.writeF64(dst, node.payload.f);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .int => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 48) {
                                try growPtr(allocator, buf, &dst, &end, 48);
                            }
                            dst = number_fmt.writeI64(dst, node.payload.i);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .uint => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 48) {
                                try growPtr(allocator, buf, &dst, &end, 48);
                            }
                            dst = number_fmt.writeU64(dst, node.payload.u);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .bool_true => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 8) {
                                try growPtr(allocator, buf, &dst, &end, 64);
                            }
                            dst[0..5].* = "true,".*;
                            dst += 5;
                        },
                        .bool_false => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 8) {
                                try growPtr(allocator, buf, &dst, &end, 64);
                            }
                            dst[0..6].* = "false,".*;
                            dst += 6;
                        },
                        .null_val => {
                            if (@intFromPtr(end) - @intFromPtr(dst) < 8) {
                                try growPtr(allocator, buf, &dst, &end, 64);
                            }
                            dst[0..5].* = "null,".*;
                            dst += 5;
                        },
                        .array => {
                            const count = node.countOrLen();
                            if (@intFromPtr(end) - @intFromPtr(dst) < 8) {
                                try growPtr(allocator, buf, &dst, &end, 64);
                            }
                            if (count == 0) {
                                dst[0..3].* = "[],".*;
                                dst += 3;
                            } else {
                                dst[0] = '[';
                                dst += 1;
                                stack[depth - 1] = .{ .remaining = cur_rem, .is_object = false };
                                depth += 1;
                                cur_rem = count;
                                continue :state .arr_loop;
                            }
                        },
                        .object => {
                            const count = node.countOrLen();
                            if (@intFromPtr(end) - @intFromPtr(dst) < 8) {
                                try growPtr(allocator, buf, &dst, &end, 64);
                            }
                            if (count == 0) {
                                dst[0..3].* = "{},".*;
                                dst += 3;
                            } else {
                                dst[0] = '{';
                                dst += 1;
                                stack[depth - 1] = .{ .remaining = cur_rem, .is_object = false };
                                depth += 1;
                                cur_rem = count;
                                continue :state .obj_loop;
                            }
                        },
                    }
                }
                // Overwrite trailing ',' with ']'.
                (dst - 1)[0] = ']';
                depth -= 1;
                if (depth == 0) break :state;
                if (@intFromPtr(end) - @intFromPtr(dst) < 2) {
                    try growPtr(allocator, buf, &dst, &end, 64);
                }
                dst[0] = ',';
                dst += 1;
                const parent = stack[depth - 1];
                cur_rem = parent.remaining;
                if (parent.is_object) continue :state .obj_loop else continue :state .arr_loop;
            },
            .obj_loop => {
                while (cur_rem > 0) {
                    cur_rem -= 1;
                    // Emit key + ':' directly.
                    const knode = nodes[idx];
                    idx += 1;
                    const klen = knode.countOrLen();
                    const ks = text_ptr[@intCast(knode.payload.u)..][0..klen];
                    if (knode.isCleanAscii()) {
                        const need = try checkedNeed(klen, 1, 56);
                        if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                            try growPtr(allocator, buf, &dst, &end, need);
                        }
                        dst = simd.writeCleanStringRaw(dst, ks);
                    } else {
                        const need = try checkedNeed(klen, 6, 88);
                        if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                            try growPtr(allocator, buf, &dst, &end, need);
                        }
                        dst = simd.writeQuotedStringRaw(dst, ks);
                    }
                    dst[0] = ':';
                    dst += 1;

                    // Emit value + ',' (we already reserved >= 52 bytes above for scalars!).
                    const vnode = nodes[idx];
                    idx += 1;
                    switch (vnode.tag()) {
                        .string => {
                            const slen = vnode.countOrLen();
                            const s = text_ptr[@intCast(vnode.payload.u)..][0..slen];
                            if (vnode.isCleanAscii()) {
                                const need = try checkedNeed(slen, 1, 4);
                                if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                                    try growPtr(allocator, buf, &dst, &end, need);
                                }
                                dst = simd.writeCleanStringRaw(dst, s);
                            } else {
                                const need = try checkedNeed(slen, 6, 38);
                                if (@intFromPtr(end) - @intFromPtr(dst) < need) {
                                    try growPtr(allocator, buf, &dst, &end, need);
                                }
                                dst = simd.writeQuotedStringRaw(dst, s);
                            }
                            dst[0] = ',';
                            dst += 1;
                        },
                        .int => {
                            dst = number_fmt.writeI64(dst, vnode.payload.i);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .uint => {
                            dst = number_fmt.writeU64(dst, vnode.payload.u);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .float => {
                            dst = number_fmt.writeF64(dst, vnode.payload.f);
                            dst[0] = ',';
                            dst += 1;
                        },
                        .bool_true => {
                            dst[0..5].* = "true,".*;
                            dst += 5;
                        },
                        .bool_false => {
                            dst[0..6].* = "false,".*;
                            dst += 6;
                        },
                        .null_val => {
                            dst[0..5].* = "null,".*;
                            dst += 5;
                        },
                        .array => {
                            const count = vnode.countOrLen();
                            if (count == 0) {
                                dst[0..3].* = "[],".*;
                                dst += 3;
                            } else {
                                dst[0] = '[';
                                dst += 1;
                                stack[depth - 1] = .{ .remaining = cur_rem, .is_object = true };
                                depth += 1;
                                cur_rem = count;
                                continue :state .arr_loop;
                            }
                        },
                        .object => {
                            const count = vnode.countOrLen();
                            if (count == 0) {
                                dst[0..3].* = "{},".*;
                                dst += 3;
                            } else {
                                dst[0] = '{';
                                dst += 1;
                                stack[depth - 1] = .{ .remaining = cur_rem, .is_object = true };
                                depth += 1;
                                cur_rem = count;
                                continue :state .obj_loop;
                            }
                        },
                    }
                }
                // Overwrite trailing ',' with '}'.
                (dst - 1)[0] = '}';
                depth -= 1;
                if (depth == 0) break :state;
                if (@intFromPtr(end) - @intFromPtr(dst) < 2) {
                    try growPtr(allocator, buf, &dst, &end, 64);
                }
                dst[0] = ',';
                dst += 1;
                const parent = stack[depth - 1];
                cur_rem = parent.remaining;
                if (parent.is_object) continue :state .obj_loop else continue :state .arr_loop;
            },
        }

        return @intFromPtr(dst) - @intFromPtr(buf.*.ptr);
    }
};

/// Lightweight, non-owning handle to a JSON value inside a `Document`.
pub const Value = struct {
    doc: *const Document,
    idx: usize,

    inline fn node(self: Value) Node {
        return self.doc.nodes[self.idx];
    }

    pub inline fn tag(self: Value) NodeTag {
        return self.node().tag();
    }

    pub inline fn isNull(self: Value) bool {
        return self.tag() == .null_val;
    }

    pub inline fn asBool(self: Value) ?bool {
        return switch (self.tag()) {
            .bool_true => true,
            .bool_false => false,
            else => null,
        };
    }

    pub inline fn asInt(self: Value) ?i64 {
        const n = self.node();
        return switch (n.tag()) {
            .int => n.payload.i,
            .uint => if (n.payload.u <= std.math.maxInt(i64)) @intCast(n.payload.u) else null,
            else => null,
        };
    }

    pub inline fn asUint(self: Value) ?u64 {
        const n = self.node();
        return switch (n.tag()) {
            .uint => n.payload.u,
            .int => if (n.payload.i >= 0) @intCast(n.payload.i) else null,
            else => null,
        };
    }

    pub inline fn asFloat(self: Value) ?f64 {
        const n = self.node();
        return switch (n.tag()) {
            .float => n.payload.f,
            .int => @floatFromInt(n.payload.i),
            .uint => @floatFromInt(n.payload.u),
            else => null,
        };
    }

    pub inline fn asString(self: Value) ?[]const u8 {
        const n = self.node();
        if (n.tag() != .string) return null;
        return self.doc.text_ptr[@intCast(n.payload.u)..][0..n.countOrLen()];
    }

    /// Number of elements for `.array`, number of key-value pairs for `.object`,
    /// byte length for `.string`, or `0` for scalars.
    pub inline fn len(self: Value) usize {
        const n = self.node();
        return switch (n.tag()) {
            .array, .object, .string => n.countOrLen(),
            else => 0,
        };
    }

    /// Look up the last matching property by `key` in a `.object` value.
    pub fn get(self: Value, key: []const u8) ?Value {
        const n = self.node();
        if (n.tag() != .object) return null;
        var it = self.objectIterator();
        var found: ?Value = null;
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                found = entry.value;
            }
        }
        return found;
    }

    /// Index into an `.array` value in O(index) using O(1) subtree jumps.
    pub fn at(self: Value, index: usize) ?Value {
        const n = self.node();
        if (n.tag() != .array) return null;
        if (index >= n.countOrLen()) return null;
        var cur = self.idx + 1;
        var i: usize = 0;
        while (i < index) : (i += 1) {
            cur = nextSiblingIdx(self.doc.nodes, cur);
        }
        return .{ .doc = self.doc, .idx = cur };
    }

    pub inline fn arrayIterator(self: Value) ArrayIterator {
        const n = self.node();
        return .{
            .doc = self.doc,
            .cur = self.idx + 1,
            .remaining = if (n.tag() == .array) n.countOrLen() else 0,
        };
    }

    pub inline fn objectIterator(self: Value) ObjectIterator {
        const n = self.node();
        return .{
            .doc = self.doc,
            .cur = self.idx + 1,
            .remaining = if (n.tag() == .object) n.countOrLen() else 0,
        };
    }

    /// Count total JSON value nodes in this subtree (excluding object keys),
    /// matching standard DOM node-count checksums.
    pub fn countNodes(self: Value) u64 {
        const n = self.node();
        const end_idx: usize = switch (n.tag()) {
            .array, .object => self.idx + @as(usize, @intCast(n.payload.u)),
            else => return 1,
        };
        const nodes = self.doc.nodes;
        var total: u64 = 0;
        var obj_keys: u64 = 0;
        var i = self.idx;
        while (i < end_idx) : (i += 1) {
            total += 1;
            if (nodes[i].tag() == .object) {
                obj_keys += nodes[i].countOrLen();
            }
        }
        return total - obj_keys;
    }

    /// Stream compact JSON for this value subtree directly to a `std.Io.Writer`
    /// (for `"{f}"` formatting) without allocating the full serialized string.
    ///
    /// Uses a fixed stack of `DEFAULT_MAX_DEPTH` (1024) nesting levels and returns
    /// `error.WriteFailed` safely if nesting exceeds 1024.
    pub fn format(self: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const Frame = struct {
            remaining: usize,
            is_object: bool,
            need_comma: bool,
        };
        var stack: [DEFAULT_MAX_DEPTH]Frame = undefined;
        var depth: usize = 0;

        const nodes = self.doc.nodes;
        const text_ptr = self.doc.text_ptr;
        var node_idx: usize = self.idx;

        while (true) {
            if (depth > 0) {
                const top = &stack[depth - 1];
                if (top.remaining == 0) {
                    const is_obj = top.is_object;
                    depth -= 1;
                    try w.writeByte(if (is_obj) '}' else ']');
                    if (depth == 0) break;
                    continue;
                }
                if (top.need_comma) try w.writeByte(',');
                top.need_comma = true;
                top.remaining -= 1;

                if (top.is_object) {
                    const knode = nodes[node_idx];
                    node_idx += 1;
                    const ks = text_ptr[@intCast(knode.payload.u)..][0..knode.countOrLen()];
                    try writeQuotedStringWriter(w, ks, knode.isCleanAscii());
                    try w.writeByte(':');
                }
            }

            const n = nodes[node_idx];
            node_idx += 1;
            switch (n.tag()) {
                .null_val => try w.writeAll("null"),
                .bool_true => try w.writeAll("true"),
                .bool_false => try w.writeAll("false"),
                .int => {
                    var tmp: [32]u8 = undefined;
                    const end_ptr = number_fmt.writeI64(&tmp, n.payload.i);
                    try w.writeAll(tmp[0 .. @intFromPtr(end_ptr) - @intFromPtr(&tmp)]);
                },
                .uint => {
                    var tmp: [32]u8 = undefined;
                    const end_ptr = number_fmt.writeU64(&tmp, n.payload.u);
                    try w.writeAll(tmp[0 .. @intFromPtr(end_ptr) - @intFromPtr(&tmp)]);
                },
                .float => {
                    var tmp: [48]u8 = undefined;
                    const end_ptr = number_fmt.writeF64(&tmp, n.payload.f);
                    try w.writeAll(tmp[0 .. @intFromPtr(end_ptr) - @intFromPtr(&tmp)]);
                },
                .string => {
                    const s = text_ptr[@intCast(n.payload.u)..][0..n.countOrLen()];
                    try writeQuotedStringWriter(w, s, n.isCleanAscii());
                },
                .array => {
                    const count = n.countOrLen();
                    if (count == 0) {
                        try w.writeAll("[]");
                    } else {
                        if (depth >= stack.len) return error.WriteFailed;
                        try w.writeByte('[');
                        stack[depth] = .{ .remaining = count, .is_object = false, .need_comma = false };
                        depth += 1;
                        continue;
                    }
                },
                .object => {
                    const count = n.countOrLen();
                    if (count == 0) {
                        try w.writeAll("{}");
                    } else {
                        if (depth >= stack.len) return error.WriteFailed;
                        try w.writeByte('{');
                        stack[depth] = .{ .remaining = count, .is_object = true, .need_comma = false };
                        depth += 1;
                        continue;
                    }
                },
            }

            if (depth == 0) break;
        }
    }
};

pub const ArrayIterator = struct {
    doc: *const Document,
    cur: usize,
    remaining: usize,

    pub inline fn next(self: *ArrayIterator) ?Value {
        if (self.remaining == 0) return null;
        const idx = self.cur;
        self.remaining -= 1;
        self.cur = nextSiblingIdx(self.doc.nodes, idx);
        return .{ .doc = self.doc, .idx = idx };
    }
};

pub const ObjectEntry = struct {
    key: []const u8,
    value: Value,
};

pub const ObjectIterator = struct {
    doc: *const Document,
    cur: usize,
    remaining: usize,

    pub inline fn next(self: *ObjectIterator) ?ObjectEntry {
        if (self.remaining == 0) return null;
        const key_node = self.doc.nodes[self.cur];
        const key = self.doc.text_ptr[@intCast(key_node.payload.u)..][0..key_node.countOrLen()];
        const val_idx = self.cur + 1;
        self.remaining -= 1;
        self.cur = nextSiblingIdx(self.doc.nodes, val_idx);
        return .{
            .key = key,
            .value = .{ .doc = self.doc, .idx = val_idx },
        };
    }
};

pub inline fn nextSiblingIdx(nodes: []const Node, idx: usize) usize {
    const n = nodes[idx];
    return switch (n.tag()) {
        .array, .object => idx + @as(usize, @intCast(n.payload.u)),
        else => idx + 1,
    };
}

fn appendIndent(allocator: Allocator, out: *std.ArrayList(u8), count: usize) JSONError!void {
    const spaces = "                ";
    var rem = count;
    while (rem > 0) {
        const chunk = @min(rem, spaces.len);
        out.appendSlice(allocator, spaces[0..chunk]) catch return error.OutOfMemory;
        rem -= chunk;
    }
}

fn writeQuotedStringWriter(w: *std.Io.Writer, s: []const u8, clean_ascii: bool) std.Io.Writer.Error!void {
    try w.writeByte('"');
    if (clean_ascii) {
        try w.writeAll(s);
    } else {
        const hex = "0123456789abcdef";
        var run_start: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const b = s[i];
            if (b == '"' or b == '\\' or b < 0x20 or b == 0xED) {
                if (i > run_start) try w.writeAll(s[run_start..i]);
                switch (b) {
                    '"' => {
                        try w.writeAll("\\\"");
                        i += 1;
                    },
                    '\\' => {
                        try w.writeAll("\\\\");
                        i += 1;
                    },
                    0x08 => {
                        try w.writeAll("\\b");
                        i += 1;
                    },
                    0x0C => {
                        try w.writeAll("\\f");
                        i += 1;
                    },
                    '\n' => {
                        try w.writeAll("\\n");
                        i += 1;
                    },
                    '\r' => {
                        try w.writeAll("\\r");
                        i += 1;
                    },
                    '\t' => {
                        try w.writeAll("\\t");
                        i += 1;
                    },
                    0x00...0x07, 0x0B, 0x0E...0x1F => {
                        const esc = [6]u8{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0x0F] };
                        try w.writeAll(&esc);
                        i += 1;
                    },
                    0xED => {
                        if (simd.decodeWtf8Surrogate(s[i..])) |surrogate| {
                            const esc = [6]u8{
                                '\\',
                                'u',
                                hex[@intCast((surrogate >> 12) & 0xF)],
                                hex[@intCast((surrogate >> 8) & 0xF)],
                                hex[@intCast((surrogate >> 4) & 0xF)],
                                hex[@intCast(surrogate & 0xF)],
                            };
                            try w.writeAll(&esc);
                            i += 3;
                        } else {
                            try w.writeByte(b);
                            i += 1;
                        }
                    },
                    else => unreachable,
                }
                run_start = i;
            } else {
                i += 1;
            }
        }
        if (s.len > run_start) try w.writeAll(s[run_start..]);
    }
    try w.writeByte('"');
}

fn checkedNeed(len: usize, comptime factor: usize, comptime extra: usize) JSONError!usize {
    const scaled = if (factor == 1)
        len
    else
        std.math.mul(usize, len, factor) catch return error.OutOfMemory;
    return std.math.add(usize, scaled, extra) catch return error.OutOfMemory;
}

fn appendQuotedString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8, clean_ascii: bool) JSONError!void {
    const need = if (clean_ascii)
        try checkedNeed(s.len, 1, 2)
    else
        try checkedNeed(s.len, 6, 34);
    out.ensureUnusedCapacity(allocator, need) catch return error.OutOfMemory;
    const dst = out.items.ptr + out.items.len;
    const end_ptr = if (clean_ascii)
        simd.writeCleanStringRaw(dst, s)
    else
        simd.writeQuotedStringRaw(dst, s);
    out.items.len += @intFromPtr(end_ptr) - @intFromPtr(dst);
}

/// Validate JSON syntax with zero heap allocations (hard ceiling: `DEFAULT_MAX_DEPTH` = 1024).
pub fn validate(text: []const u8) JSONError!void {
    return validateWithOptions(text, .{});
}

/// Validate JSON syntax with custom options and zero heap allocations.
///
/// Note: Because this validator uses a fixed stack-allocated bitset (zero heap
/// allocations), `opts.max_depth` has a hard ceiling of `DEFAULT_MAX_DEPTH` (1024);
/// values above 1024 are capped to 1024. Use `validateAlloc()` when validating
/// inputs requiring `max_depth > 1024`.
pub fn validateWithOptions(text: []const u8, opts: ParseOptions) JSONError!void {
    // Bit-packed stack: 1 bit per depth level (1 = object, 0 = array).
    // 1024 levels take only 128 bytes on the stack!
    var inline_bits: [(DEFAULT_MAX_DEPTH + 63) / 64]u64 = @splat(0);
    const max_depth = @min(opts.max_depth, DEFAULT_MAX_DEPTH);
    return validateInternal(text, &inline_bits, max_depth, opts.strict_utf8);
}

/// Validate JSON syntax with arbitrary `opts.max_depth`.
///
/// Uses the zero-allocation stack bitset when `opts.max_depth <= DEFAULT_MAX_DEPTH`
/// and allocates a heap bitset only for depths exceeding 1024.
pub fn validateAlloc(allocator: Allocator, text: []const u8, opts: ParseOptions) JSONError!void {
    if (opts.max_depth <= DEFAULT_MAX_DEPTH) {
        return validateWithOptions(text, opts);
    }
    const words = (@as(usize, opts.max_depth) + 63) / 64;
    const bits = allocator.alloc(u64, words) catch return error.OutOfMemory;
    defer allocator.free(bits);
    @memset(bits, 0);
    return validateInternal(text, bits, opts.max_depth, opts.strict_utf8);
}

fn validateInternal(text: []const u8, bits: []u64, max_depth: u32, strict_utf8: bool) JSONError!void {
    var pos: usize = 0;
    var depth: usize = 0;

    const State = enum { value, object_key, after_value };

    state: switch (State.value) {
        .value => {
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            switch (text[pos]) {
                '"' => {
                    pos = try validateStringBounded(text, pos, strict_utf8);
                    continue :state .after_value;
                },
                '-', '0'...'9' => {
                    pos = try skipNumberBounded(text, pos);
                    continue :state .after_value;
                },
                '{' => {
                    if (depth >= max_depth) return error.DepthExceeded;
                    pos = simd.skipWsBounded(text, pos + 1);
                    if (pos >= text.len) return error.UnexpectedEnd;
                    if (text[pos] == '}') {
                        pos += 1;
                        continue :state .after_value;
                    }
                    bits[depth >> 6] |= (@as(u64, 1) << @intCast(depth & 63));
                    depth += 1;
                    continue :state .object_key;
                },
                '[' => {
                    if (depth >= max_depth) return error.DepthExceeded;
                    pos = simd.skipWsBounded(text, pos + 1);
                    if (pos >= text.len) return error.UnexpectedEnd;
                    if (text[pos] == ']') {
                        pos += 1;
                        continue :state .after_value;
                    }
                    bits[depth >> 6] &= ~(@as(u64, 1) << @intCast(depth & 63));
                    depth += 1;
                    continue :state .value;
                },
                't' => {
                    if (pos + 4 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 4], "true")) return error.UnexpectedToken;
                    pos += 4;
                    continue :state .after_value;
                },
                'f' => {
                    if (pos + 5 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 5], "false")) return error.UnexpectedToken;
                    pos += 5;
                    continue :state .after_value;
                },
                'n' => {
                    if (pos + 4 > text.len) return error.UnexpectedEnd;
                    if (!std.mem.eql(u8, text[pos .. pos + 4], "null")) return error.UnexpectedToken;
                    pos += 4;
                    continue :state .after_value;
                },
                else => return error.UnexpectedToken,
            }
        },
        .object_key => {
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            if (text[pos] != '"') return error.UnexpectedToken;
            pos = try validateStringBounded(text, pos, strict_utf8);
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            if (text[pos] != ':') return error.UnexpectedToken;
            pos += 1;
            continue :state .value;
        },
        .after_value => {
            if (depth == 0) break :state;
            const d = depth - 1;
            const is_obj = ((bits[d >> 6] >> @intCast(d & 63)) & 1) != 0;
            pos = simd.skipWsBounded(text, pos);
            if (pos >= text.len) return error.UnexpectedEnd;
            const c = text[pos];
            if (c == ',') {
                pos += 1;
                if (is_obj) continue :state .object_key else continue :state .value;
            }
            const close_ch: u8 = if (is_obj) '}' else ']';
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
}

// ------------------------------------------------------------------ internals

inline fn match4(ptr: [*]const u8, comptime lit: *const [4]u8) bool {
    const got: u32 = @bitCast(ptr[0..4].*);
    const want: u32 = @bitCast(lit.*);
    return got == want;
}

noinline fn growBacking(
    allocator: Allocator,
    backing: *[]align(@alignOf(Node)) u8,
    text_aligned: usize,
    max_nodes: usize,
    buf: *[*]u8,
    nodes: *[*]Node,
    node_cap: *usize,
) JSONError!void {
    const new_cap = @min(max_nodes, @max(node_cap.* *| 2, node_cap.* + 64));
    const nodes_bytes = std.math.mul(usize, new_cap, @sizeOf(Node)) catch return error.OutOfMemory;
    const total_bytes = std.math.add(usize, text_aligned, nodes_bytes) catch return error.OutOfMemory;
    const next = allocator.realloc(backing.*, total_bytes) catch return error.OutOfMemory;
    backing.* = next;
    buf.* = next.ptr;
    nodes.* = @ptrCast(@alignCast(next.ptr + text_aligned));
    node_cap.* = new_cap;
}

noinline fn growPtr(allocator: Allocator, buf: *[]u8, dst: *[*]u8, end: *[*]u8, extra: usize) JSONError!void {
    const used = @intFromPtr(dst.*) - @intFromPtr(buf.*.ptr);
    const needed = std.math.add(usize, used, extra) catch return error.OutOfMemory;
    var new_cap = buf.*.len *| 2;
    if (new_cap < needed) new_cap = needed;
    const next = allocator.realloc(buf.*, new_cap) catch return error.OutOfMemory;
    buf.* = next;
    dst.* = next.ptr + used;
    end.* = next.ptr + next.len;
}

const InSituString = struct {
    offset: usize,
    len: usize,
    next_pos: usize,
    clean_ascii: bool,
};

inline fn parseStringInSitu(buf: [*]u8, quote_pos: usize, input_len: usize, strict_utf8: bool) JSONError!InSituString {
    const str_start = quote_pos + 1;
    const scan = simd.findStringSpecialPadded(buf, str_start);
    const stop = buf[scan.pos];

    // Hot path (~95%+ of strings): no escape sequences -> zero copy!
    // Clean UTF-8 strings without `0xED` (possible WTF-8 lone surrogates) can
    // also be emitted verbatim via `writeCleanStringRaw`.
    if (stop == '"') {
        const slen = scan.pos - str_start;
        if (strict_utf8 and scan.has_non_ascii) {
            if (!simd.isValidUtf8(buf[str_start .. str_start + slen])) return error.InvalidString;
        }
        return .{
            .offset = str_start,
            .len = slen,
            .next_pos = scan.pos + 1,
            .clean_ascii = !scan.has_ed,
        };
    }

    if (stop != '\\') {
        return if (scan.pos >= input_len) error.UnexpectedEnd else error.InvalidString;
    }

    // Slow path: string contains escape sequences -> decode in-situ into `buf`.
    if (strict_utf8 and scan.has_non_ascii) {
        if (!simd.isValidUtf8(buf[str_start..scan.pos])) return error.InvalidString;
    }
    return parseStringEscapedInSitu(buf, str_start, scan.pos, input_len, strict_utf8);
}

fn parseStringEscapedInSitu(buf: [*]u8, str_start: usize, first_bs: usize, input_len: usize, strict_utf8: bool) JSONError!InSituString {
    var r = first_bs;
    var w = first_bs;

    while (true) {
        // Currently at '\\'
        r += 1;
        if (r >= input_len) return error.UnexpectedEnd;
        const esc = buf[r];
        r += 1;
        const decoded = simd.esc_decode[esc];
        if (decoded != 0xFF) {
            buf[w] = decoded;
            w += 1;
        } else if (esc == 'u') {
            if (r + 4 > input_len) return error.UnexpectedEnd;
            const first = simd.parseHex4(buf[r..][0..4]) orelse return error.InvalidString;
            r += 4;
            var cp: u21 = first;
            var lone_surrogate: ?u16 = null;
            if (first >= 0xD800 and first <= 0xDBFF) {
                if (r + 1 < input_len and buf[r] == '\\' and buf[r + 1] == 'u') {
                    const save = r;
                    r += 2;
                    if (r + 4 > input_len) return error.UnexpectedEnd;
                    const second = simd.parseHex4(buf[r..][0..4]) orelse return error.InvalidString;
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
                simd.encodeWtf8Surrogate(buf[w..][0..3], sur);
                w += 3;
            } else if (cp < 0x80) {
                buf[w] = @intCast(cp);
                w += 1;
            } else if (cp < 0x800) {
                buf[w] = @intCast(0xC0 | (cp >> 6));
                buf[w + 1] = @intCast(0x80 | (cp & 0x3F));
                w += 2;
            } else if (cp < 0x10000) {
                buf[w] = @intCast(0xE0 | (cp >> 12));
                buf[w + 1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                buf[w + 2] = @intCast(0x80 | (cp & 0x3F));
                w += 3;
            } else {
                buf[w] = @intCast(0xF0 | (cp >> 18));
                buf[w + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
                buf[w + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                buf[w + 3] = @intCast(0x80 | (cp & 0x3F));
                w += 4;
            }
        } else {
            return error.InvalidString;
        }

        // Fast path for consecutive escapes (`\u0041\u00e9`, `\n\t\"`) or immediate closing quote.
        const next_c = buf[r];
        if (next_c == '\\') continue;
        if (next_c == '"') {
            return .{
                .offset = str_start,
                .len = w - str_start,
                .next_pos = r + 1,
                .clean_ascii = false,
            };
        }

        // Scan & copy plain bytes up to next `"`, `\`, or control byte using
        // overlap-safe 32-byte AVX2 chunks (no copyForwards / memmove needed!).
        const v_quote: simd.Vec32 = @splat('"');
        const v_bs: simd.Vec32 = @splat('\\');
        const v_ctrl: simd.Vec32 = @splat(0x20);
        const chunk_start_w = w;
        var chunk_has_non_ascii = false;

        while (true) {
            const v: simd.Vec32 = buf[r..][0..32].*;
            const special = (v == v_quote) | (v == v_bs) | (v < v_ctrl);
            const mask: u32 = @bitCast(special);
            if (mask == 0) {
                // Full 32-byte plain run inside string: store into w < r and advance both.
                buf[w..][0..32].* = v;
                if (strict_utf8) {
                    const hi: u32 = @bitCast(@as(simd.Vec32i8, @bitCast(v)) < @as(simd.Vec32i8, @splat(0)));
                    if (hi != 0) chunk_has_non_ascii = true;
                }
                r += 32;
                w += 32;
                continue;
            }
            const off: usize = @ctz(mask);
            if (off > 0) {
                const arr: [32]u8 = @bitCast(v);
                if (strict_utf8) {
                    const hi: u32 = @bitCast(@as(simd.Vec32i8, @bitCast(v)) < @as(simd.Vec32i8, @splat(0)));
                    const prefix_mask: u32 = (@as(u32, 1) << @intCast(off)) -% 1;
                    if ((hi & prefix_mask) != 0) chunk_has_non_ascii = true;
                }
                // Copy ONLY `off` bytes from register array `arr` (never touches buf[r + off..]).
                var j: usize = 0;
                if (off >= 16) {
                    buf[w..][0..16].* = arr[0..16].*;
                    buf[w + off - 16 ..][0..16].* = arr[off - 16 ..][0..16].*;
                } else if (off >= 8) {
                    buf[w..][0..8].* = arr[0..8].*;
                    buf[w + off - 8 ..][0..8].* = arr[off - 8 ..][0..8].*;
                } else if (off >= 4) {
                    buf[w..][0..4].* = arr[0..4].*;
                    buf[w + off - 4 ..][0..4].* = arr[off - 4 ..][0..4].*;
                } else {
                    while (j < off) : (j += 1) buf[w + j] = arr[j];
                }
                w += off;
                r += off;
            }
            if (strict_utf8 and chunk_has_non_ascii) {
                if (!simd.isValidUtf8(buf[chunk_start_w..w])) return error.InvalidString;
            }
            break;
        }

        const c = buf[r];
        if (c == '"') {
            return .{
                .offset = str_start,
                .len = w - str_start,
                .next_pos = r + 1,
                .clean_ascii = false,
            };
        }
        if (c != '\\') {
            return if (r >= input_len) error.UnexpectedEnd else error.InvalidString;
        }
    }
}

fn validateStringBounded(text: []const u8, quote_pos: usize, strict_utf8: bool) JSONError!usize {
    var pos = quote_pos + 1;
    while (true) {
        const scan = simd.findStringSpecialBounded(text, pos);
        if (strict_utf8 and scan.has_non_ascii) {
            if (!simd.isValidUtf8(text[pos..scan.pos])) return error.InvalidString;
        }
        pos = scan.pos;
        if (pos >= text.len) return error.UnexpectedEnd;
        const c = text[pos];
        if (c == '"') return pos + 1;
        if (c != '\\') return error.InvalidString;

        pos += 1;
        if (pos >= text.len) return error.UnexpectedEnd;
        const esc = text[pos];
        pos += 1;
        switch (esc) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
            'u' => {
                if (pos + 4 > text.len) return error.UnexpectedEnd;
                const first = simd.parseHex4(text[pos..][0..4]) orelse return error.InvalidString;
                pos += 4;
                if (strict_utf8) {
                    if (first >= 0xD800 and first <= 0xDBFF) {
                        if (pos + 6 > text.len or text[pos] != '\\' or text[pos + 1] != 'u') {
                            return error.InvalidString;
                        }
                        const second = simd.parseHex4(text[pos + 2 ..][0..4]) orelse return error.InvalidString;
                        if (second < 0xDC00 or second > 0xDFFF) return error.InvalidString;
                        pos += 6;
                    } else if (first >= 0xDC00 and first <= 0xDFFF) {
                        return error.InvalidString;
                    }
                }
            },
            else => return error.InvalidString,
        }
    }
}

fn skipNumberBounded(text: []const u8, start: usize) JSONError!usize {
    var p = start;
    if (p < text.len and text[p] == '-') p += 1;
    if (p >= text.len or (text[p] -% '0') >= 10) return error.InvalidNumber;
    if (text[p] == '0') {
        p += 1;
        if (p < text.len and (text[p] -% '0') < 10) return error.InvalidNumber;
    } else {
        p += 1;
        while (p < text.len and (text[p] -% '0') < 10) : (p += 1) {}
    }
    if (p < text.len and text[p] == '.') {
        p += 1;
        const fs = p;
        while (p < text.len and (text[p] -% '0') < 10) : (p += 1) {}
        if (p == fs) return error.InvalidNumber;
    }
    if (p < text.len and (text[p] == 'e' or text[p] == 'E')) {
        p += 1;
        if (p < text.len and (text[p] == '+' or text[p] == '-')) p += 1;
        const es = p;
        while (p < text.len and (text[p] -% '0') < 10) : (p += 1) {}
        if (p == es) return error.InvalidNumber;
    }
    return p;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "document: parse, query, iterate, and stringify" {
    const allocator = testing.allocator;
    const src =
        \\{"id": 42, "neg": -7, "pi": 3.14159, "ok": true, "no": false, "nil": null, "tags": ["a", "b\nc", "\ud83d\ude00"], "empty_arr": [], "empty_obj": {}}
    ;
    var doc = try Document.parse(allocator, src);
    defer doc.deinit();

    const root = doc.root();
    try testing.expectEqual(NodeTag.object, root.tag());
    try testing.expectEqual(@as(usize, 9), root.len());
    try testing.expectEqual(@as(?i64, 42), root.get("id").?.asInt());
    try testing.expectEqual(@as(?i64, -7), root.get("neg").?.asInt());
    try testing.expectEqual(@as(?f64, 3.14159), root.get("pi").?.asFloat());
    try testing.expectEqual(@as(?bool, true), root.get("ok").?.asBool());
    try testing.expectEqual(@as(?bool, false), root.get("no").?.asBool());
    try testing.expect(root.get("nil").?.isNull());

    const tags = root.get("tags").?;
    try testing.expectEqual(@as(usize, 3), tags.len());
    try testing.expectEqualStrings("a", tags.at(0).?.asString().?);
    try testing.expectEqualStrings("b\nc", tags.at(1).?.asString().?);
    try testing.expectEqualStrings("\u{1F600}", tags.at(2).?.asString().?);
    try testing.expectEqual(@as(u64, 13), root.countNodes());

    const out = try doc.stringify(allocator);
    defer allocator.free(out);
    try testing.expectEqualStrings(
        "{\"id\":42,\"neg\":-7,\"pi\":3.14159,\"ok\":true,\"no\":false,\"nil\":null,\"tags\":[\"a\",\"b\\nc\",\"\u{1F600}\"],\"empty_arr\":[],\"empty_obj\":{}}",
        out,
    );

    var reused: std.ArrayList(u8) = .empty;
    defer reused.deinit(allocator);
    const out2 = try doc.stringifyInto(allocator, &reused);
    try testing.expectEqualStrings(out, out2);
}

test "document: validate rejects malformed JSON with zero allocations" {
    try validate("{\"a\":[1,2,true,false,null,\"hi\\n\"]}");
    try testing.expectError(error.UnexpectedEnd, validate("{\"a\":"));
    try testing.expectError(error.InvalidNumber, validate("01"));
    try testing.expectError(error.TrailingData, validate("1 2"));
    try testing.expectError(error.InvalidString, validate("\"a\tb\""));
}

test "document: depth limit enforcement" {
    const allocator = testing.allocator;
    const deep = try allocator.alloc(u8, 4000);
    defer allocator.free(deep);
    @memset(deep[0..2000], '[');
    @memset(deep[2000..4000], ']');

    try testing.expectError(error.DepthExceeded, Document.parse(allocator, deep));
    try testing.expectError(error.DepthExceeded, validate(deep));

    var doc = try Document.parseWithOptions(allocator, deep, .{ .max_depth = 2048 });
    defer doc.deinit();
    try testing.expectEqual(@as(u64, 2000), doc.root().countNodes());
}
