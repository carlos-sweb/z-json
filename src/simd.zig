//! Portable SIMD primitives and lookup tables for z-json.
//!
//! Uses `@Vector(32, u8)` (lowering to single AVX2 instructions on x86_64_v3
//! and 2x NEON / SSE2 vectors on other targets) over 32-byte padded buffers so
//! hot loops avoid tail-length checks and run at memory bandwidth.

const std = @import("std");

pub const PAD_BYTES: usize = 32;
pub const Vec32 = @Vector(32, u8);
pub const Vec32i8 = @Vector(32, i8);
pub const Vec16 = @Vector(16, u8);

/// 1 for JSON whitespace (' ', '\t', '\n', '\r'), 0 otherwise.
pub const is_ws: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    t[' '] = true;
    t['\t'] = true;
    t['\n'] = true;
    t['\r'] = true;
    break :blk t;
};

/// Hex digit value 0..15, or 0xFF for non-hex bytes.
pub const hex_val: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xFF);
    for ('0'..'9' + 1) |c| t[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| t[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| t[c] = @intCast(c - 'A' + 10);
    break :blk t;
};

/// Lowercase hex digits for `\u00XX` / `\uXXXX` escaping.
pub const hex_lower: [16]u8 = "0123456789abcdef".*;

/// Escape kind for JSON string serialization:
/// - 0: emit verbatim
/// - 1: 2-byte escape sequence (`\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`)
/// - 2: 6-byte `\u00XX` control character escape
/// - 3: 0xED lead byte (possible WTF-8 lone surrogate U+D800..U+DFFF)
pub const write_esc_kind: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 2;
    t['"'] = 1;
    t['\\'] = 1;
    t[0x08] = 1;
    t[0x0C] = 1;
    t['\n'] = 1;
    t['\r'] = 1;
    t['\t'] = 1;
    t[0xED] = 3;
    break :blk t;
};

/// Two-byte escape lookup table for `write_esc_kind == 1`.
pub const esc_two: [256][2]u8 = blk: {
    var t: [256][2]u8 = @splat(.{ 0, 0 });
    t['"'] = .{ '\\', '"' };
    t['\\'] = .{ '\\', '\\' };
    t[0x08] = .{ '\\', 'b' };
    t[0x0C] = .{ '\\', 'f' };
    t['\n'] = .{ '\\', 'n' };
    t['\r'] = .{ '\\', 'r' };
    t['\t'] = .{ '\\', 't' };
    break :blk t;
};

/// Skip JSON whitespace (` `, `\t`, `\n`, `\r`) in a buffer padded with at
/// least `PAD_BYTES` trailing `0x00` bytes (sentinel `0x00` is non-whitespace).
pub inline fn skipWsPadded(ptr: [*]const u8, pos: usize) usize {
    if (!is_ws[ptr[pos]]) return pos;
    var p = pos + 1;
    if (!is_ws[ptr[p]]) return p;
    p += 1;
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const ws = (v == @as(Vec32, @splat(' '))) |
            (v == @as(Vec32, @splat('\t'))) |
            (v == @as(Vec32, @splat('\n'))) |
            (v == @as(Vec32, @splat('\r')));
        const non_ws: u32 = ~@as(u32, @bitCast(ws));
        if (non_ws != 0) return p + @ctz(non_ws);
        p += 32;
    }
}

/// Skip whitespace when `ptr[pos]` is ALREADY known to be whitespace.
pub inline fn skipWsPaddedKnown(ptr: [*]const u8, pos: usize) usize {
    var p = pos + 1;
    if (!is_ws[ptr[p]]) return p;
    p += 1;
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const ws = (v == @as(Vec32, @splat(' '))) |
            (v == @as(Vec32, @splat('\t'))) |
            (v == @as(Vec32, @splat('\n'))) |
            (v == @as(Vec32, @splat('\r')));
        const non_ws: u32 = ~@as(u32, @bitCast(ws));
        if (non_ws != 0) return p + @ctz(non_ws);
        p += 32;
    }
}

/// Skip JSON whitespace in an unpadded slice.
pub inline fn skipWsBounded(input: []const u8, pos: usize) usize {
    var p = pos;
    if (p < input.len and !is_ws[input[p]]) return p;
    while (p + 32 <= input.len) {
        const v: Vec32 = input[p..][0..32].*;
        const ws = (v == @as(Vec32, @splat(' '))) |
            (v == @as(Vec32, @splat('\t'))) |
            (v == @as(Vec32, @splat('\n'))) |
            (v == @as(Vec32, @splat('\r')));
        const non_ws: u32 = ~@as(u32, @bitCast(ws));
        if (non_ws != 0) return p + @ctz(non_ws);
        p += 32;
    }
    while (p < input.len and is_ws[input[p]]) : (p += 1) {}
    return p;
}

/// Single-byte JSON escape decode table: maps escape char after `\` to decoded
/// byte, or `0xFF` for invalid / `\u` escapes.
pub const esc_decode: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xFF);
    t['"'] = '"';
    t['\\'] = '\\';
    t['/'] = '/';
    t['b'] = 0x08;
    t['f'] = 0x0C;
    t['n'] = '\n';
    t['r'] = '\r';
    t['t'] = '\t';
    break :blk t;
};

pub const StringScanResult = struct {
    pos: usize,
    has_non_ascii: bool,
    has_ed: bool = false,
};

/// Scan forward from `pos` (inside a JSON string, right after opening `"`)
/// until the first `"`, `\`, or control byte `< 0x20` (including the trailing
/// `0x00` sentinel in a 32-byte padded buffer).
///
/// Uses a single signed-`i8` comparison (`sv < 0x20`) to detect BOTH control
/// bytes (`0x00..0x1F`) and non-ASCII bytes (`0x80..0xFF`) in one AVX2
/// `vpcmpgtb` instruction; pure ASCII strings (~98% of JSON) never touch the
/// slower non-ASCII path. Clean UTF-8 strings without `0xED` (possible WTF-8
/// lone surrogates) report `has_ed = false` so stringify can copy them verbatim.
pub inline fn findStringSpecialPadded(ptr: [*]const u8, pos: usize) StringScanResult {
    var p = pos;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl_i8: Vec32i8 = @splat(0x20);

    // Fast path: assume pure ASCII until a byte >= 0x80 is actually seen.
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sv: Vec32i8 = @bitCast(v);
        const special = (v == v_quote) | (v == v_bs) | (sv < v_ctrl_i8);
        const mask: u32 = @bitCast(special);
        if (mask != 0) {
            const hit = p + @ctz(mask);
            const ch = ptr[hit];
            if (ch < 0x80) {
                return .{ .pos = hit, .has_non_ascii = false, .has_ed = false };
            }
            // Hit a non-ASCII UTF-8 byte; switch to non-ASCII scan from `hit + 1`.
            const has_ed_init: u32 = @intFromBool(ch == 0xED);
            p = hit + 1;
            const v_ctrl_u8: Vec32 = @splat(0x20);
            const v_ed: Vec32 = @splat(0xED);
            var ed_seen: u32 = has_ed_init;
            while (true) {
                const v2: Vec32 = ptr[p..][0..32].*;
                const sp2 = (v2 == v_quote) | (v2 == v_bs) | (v2 < v_ctrl_u8);
                const m2: u32 = @bitCast(sp2);
                const ed2: u32 = @bitCast(v2 == v_ed);
                if (m2 != 0) {
                    const off = @ctz(m2);
                    const prefix_mask: u32 = (@as(u32, 1) << @intCast(off)) -% 1;
                    ed_seen |= ed2 & prefix_mask;
                    return .{ .pos = p + off, .has_non_ascii = true, .has_ed = ed_seen != 0 };
                }
                ed_seen |= ed2;
                p += 32;
            }
        }
        p += 32;
    }
}

/// Same as `findStringSpecialPadded` for unpadded slices.
pub inline fn findStringSpecialBounded(input: []const u8, pos: usize) StringScanResult {
    var p = pos;
    var non_ascii: bool = false;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl_i8: Vec32i8 = @splat(0x20);
    while (p + 32 <= input.len) {
        const v: Vec32 = input[p..][0..32].*;
        const sv: Vec32i8 = @bitCast(v);
        const special = (v == v_quote) | (v == v_bs) | (sv < v_ctrl_i8);
        const mask: u32 = @bitCast(special);
        if (mask != 0) {
            const hit = p + @ctz(mask);
            if (input[hit] < 0x80) {
                return .{ .pos = hit, .has_non_ascii = non_ascii };
            }
            non_ascii = true;
            p = hit + 1;
            break;
        }
        p += 32;
    }
    if (non_ascii) {
        const v_ctrl_u8: Vec32 = @splat(0x20);
        while (p + 32 <= input.len) {
            const v: Vec32 = input[p..][0..32].*;
            const special = (v == v_quote) | (v == v_bs) | (v < v_ctrl_u8);
            const mask: u32 = @bitCast(special);
            if (mask != 0) {
                return .{ .pos = p + @ctz(mask), .has_non_ascii = true };
            }
            p += 32;
        }
    }
    while (p < input.len) : (p += 1) {
        const c = input[p];
        if (c == '"' or c == '\\' or c < 0x20) {
            return .{ .pos = p, .has_non_ascii = non_ascii };
        }
        if (c >= 0x80) non_ascii = true;
    }
    return .{ .pos = p, .has_non_ascii = non_ascii };
}

/// Decode 4 ASCII hex digits into a `u16`, returning `null` on any invalid digit.
pub inline fn parseHex4(src: *const [4]u8) ?u16 {
    const h0 = hex_val[src[0]];
    const h1 = hex_val[src[1]];
    const h2 = hex_val[src[2]];
    const h3 = hex_val[src[3]];
    if ((h0 | h1 | h2 | h3) == 0xFF) return null;
    return (@as(u16, h0) << 12) | (@as(u16, h1) << 8) | (@as(u16, h2) << 4) | h3;
}

/// Encode a lone UTF-16 surrogate (`0xD800..0xDFFF`) as 3-byte WTF-8.
pub inline fn encodeWtf8Surrogate(dst: *[3]u8, surrogate: u16) void {
    dst[0] = 0xE0 | @as(u8, @intCast(surrogate >> 12));
    dst[1] = 0x80 | @as(u8, @intCast((surrogate >> 6) & 0x3F));
    dst[2] = 0x80 | @as(u8, @intCast(surrogate & 0x3F));
}

/// If `bytes` begins with a 3-byte WTF-8 lone surrogate (`0xED 0xA0..0xBF 0x80..0xBF`),
/// returns the surrogate `u16` value; otherwise `null`.
pub inline fn decodeWtf8Surrogate(bytes: []const u8) ?u16 {
    if (bytes.len < 3) return null;
    if (bytes[0] != 0xED) return null;
    if (bytes[1] < 0xA0 or bytes[1] > 0xBF) return null;
    if ((bytes[2] & 0xC0) != 0x80) return null;
    const value: u21 = (@as(u21, bytes[0] & 0x0F) << 12) | (@as(u21, bytes[1] & 0x3F) << 6) | (bytes[2] & 0x3F);
    return @intCast(value);
}

/// Write a JSON-quoted string directly into `dst` using speculative 32-byte
/// SIMD stores (`yyjson` technique) without false stops on normal UTF-8 bytes.
///
/// Precondition: `dst` has at least `src.len * 6 + 2 + 32` writable bytes.
pub inline fn writeQuotedStringRaw(dst_in: [*]u8, src: []const u8) [*]u8 {
    var dst = dst_in;
    dst[0] = '"';
    dst += 1;

    var i: usize = 0;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl: Vec32 = @splat(0x20);
    const v_ed: Vec32 = @splat(0xED);

    while (i + 32 <= src.len) {
        const v: Vec32 = src[i..][0..32].*;
        dst[0..32].* = v;
        const special = (v == v_quote) | (v == v_bs) | (v < v_ctrl) | (v == v_ed);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            i += 32;
            dst += 32;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src, &i);
        // Drain consecutive special bytes without reloading 32 bytes each time.
        while (i < src.len and write_esc_kind[src[i]] != 0) {
            dst = writeSpecialByte(dst, src, &i);
        }
    }

    const v16_quote: Vec16 = @splat('"');
    const v16_bs: Vec16 = @splat('\\');
    const v16_ctrl: Vec16 = @splat(0x20);
    const v16_ed: Vec16 = @splat(0xED);

    while (i + 16 <= src.len) {
        const v: Vec16 = src[i..][0..16].*;
        dst[0..16].* = v;
        const special = (v == v16_quote) | (v == v16_bs) | (v < v16_ctrl) | (v == v16_ed);
        const mask: u16 = @bitCast(special);
        if (mask == 0) {
            i += 16;
            dst += 16;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src, &i);
        while (i < src.len and write_esc_kind[src[i]] != 0) {
            dst = writeSpecialByte(dst, src, &i);
        }
    }

    while (i < src.len) {
        const c = src[i];
        if (write_esc_kind[c] == 0) {
            dst[0] = c;
            dst += 1;
            i += 1;
        } else {
            dst = writeSpecialByte(dst, src, &i);
        }
    }

    dst[0] = '"';
    return dst + 1;
}

/// Write a clean ASCII JSON string (known to contain no `"`, `\`, `<0x20`, or
/// `>=0x80` bytes) using inline 32-byte AVX2 copies (zero libc call overhead).
/// Precondition: `dst` has at least `src.len + 2` writable bytes.
pub inline fn writeCleanStringRaw(dst_in: [*]u8, src: []const u8) [*]u8 {
    var dst = dst_in;
    dst[0] = '"';
    dst += 1;
    const len = src.len;
    const s = src.ptr;
    if (len >= 32) {
        if (len <= 256) {
            var i: usize = 0;
            while (i + 32 <= len) : (i += 32) {
                dst[i..][0..32].* = s[i..][0..32].*;
            }
            // Overlapping final 32-byte tail copy (safe since len >= 32).
            dst[len - 32 ..][0..32].* = s[len - 32 ..][0..32].*;
        } else {
            @memcpy(dst[0..len], src);
        }
        dst += len;
    } else if (len >= 16) {
        dst[0..16].* = s[0..16].*;
        dst[len - 16 ..][0..16].* = s[len - 16 ..][0..16].*;
        dst += len;
    } else if (len >= 8) {
        dst[0..8].* = s[0..8].*;
        dst[len - 8 ..][0..8].* = s[len - 8 ..][0..8].*;
        dst += len;
    } else if (len >= 4) {
        dst[0..4].* = s[0..4].*;
        dst[len - 4 ..][0..4].* = s[len - 4 ..][0..4].*;
        dst += len;
    } else if (len > 0) {
        dst[0] = s[0];
        if (len >= 2) dst[1] = s[1];
        if (len == 3) dst[2] = s[2];
        dst += len;
    }
    dst[0] = '"';
    return dst + 1;
}

inline fn writeSpecialByte(dst_in: [*]u8, src: []const u8, i_ptr: *usize) [*]u8 {
    var dst = dst_in;
    const i = i_ptr.*;
    const c = src[i];
    switch (write_esc_kind[c]) {
        1 => {
            const pair = esc_two[c];
            dst[0] = pair[0];
            dst[1] = pair[1];
            i_ptr.* = i + 1;
            return dst + 2;
        },
        2 => {
            dst[0] = '\\';
            dst[1] = 'u';
            dst[2] = '0';
            dst[3] = '0';
            dst[4] = hex_lower[c >> 4];
            dst[5] = hex_lower[c & 0xF];
            i_ptr.* = i + 1;
            return dst + 6;
        },
        3 => {
            if (decodeWtf8Surrogate(src[i..])) |surrogate| {
                dst[0] = '\\';
                dst[1] = 'u';
                dst[2] = hex_lower[@intCast((surrogate >> 12) & 0xF)];
                dst[3] = hex_lower[@intCast((surrogate >> 8) & 0xF)];
                dst[4] = hex_lower[@intCast((surrogate >> 4) & 0xF)];
                dst[5] = hex_lower[@intCast(surrogate & 0xF)];
                i_ptr.* = i + 3;
                return dst + 6;
            }
            dst[0] = c;
            i_ptr.* = i + 1;
            return dst + 1;
        },
        else => unreachable,
    }
}

/// Validate strict UTF-8 (RFC 3629: rejects surrogates, overlong encodings,
/// code points > U+10FFFF, and truncated sequences).
pub fn isValidUtf8(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "simd: skipWsPadded skips arbitrary whitespace runs" {
    var buf: [128]u8 = @splat(0);
    @memset(buf[0..45], ' ');
    buf[45] = '\t';
    buf[46] = '\n';
    buf[47] = '\r';
    buf[48] = '{';
    try testing.expectEqual(@as(usize, 48), skipWsPadded(&buf, 0));
    try testing.expectEqual(@as(usize, 48), skipWsPadded(&buf, 48));
    try testing.expectEqual(@as(usize, 48), skipWsBounded(buf[0..49], 0));
}

test "simd: findStringSpecialPadded finds quote, backslash, control, and tracks non-ASCII" {
    var buf: [128]u8 = @splat(0);
    const s = "abcdefghijklmnopqrstuvwxyz0123456789\"rest";
    @memcpy(buf[0..s.len], s);
    const r1 = findStringSpecialPadded(&buf, 0);
    try testing.expectEqual(@as(usize, 36), r1.pos);
    try testing.expect(!r1.has_non_ascii);

    buf[10] = 0xC3;
    buf[11] = 0xA9;
    const r2 = findStringSpecialPadded(&buf, 0);
    try testing.expectEqual(@as(usize, 36), r2.pos);
    try testing.expect(r2.has_non_ascii);
}

test "simd: writeQuotedStringRaw handles clean 64B strings, escapes, and WTF-8 surrogates" {
    var out: [512]u8 = undefined;
    const clean = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ01";
    const end1 = writeQuotedStringRaw(&out, clean);
    const len1 = @intFromPtr(end1) - @intFromPtr(&out);
    try testing.expectEqualStrings("\"" ++ clean ++ "\"", out[0..len1]);

    var wtf8: [3]u8 = undefined;
    encodeWtf8Surrogate(&wtf8, 0xD800);
    var mixed: [12]u8 = undefined;
    @memcpy(mixed[0..4], "a\"b\n");
    @memcpy(mixed[4..7], &wtf8);
    @memcpy(mixed[7..12], "\x01\\end");
    const end2 = writeQuotedStringRaw(&out, &mixed);
    const len2 = @intFromPtr(end2) - @intFromPtr(&out);
    try testing.expectEqualStrings("\"a\\\"b\\n\\ud800\\u0001\\\\end\"", out[0..len2]);
}
