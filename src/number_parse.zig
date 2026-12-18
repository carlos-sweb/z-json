//! Single-pass RFC 8259 JSON number parser with native i64/u64 fast path,
//! exact POW10 fast path, and Eisel-Lemire `f64` conversion.

const std = @import("std");
const builtin = @import("builtin");
const tables = @import("pow10_tables.zig");

pub const ParsedNumber = union(enum) {
    int: i64,
    uint: u64,
    float: f64,

    pub inline fn toF64(self: ParsedNumber) f64 {
        return switch (self) {
            .int => |v| @floatFromInt(v),
            .uint => |v| @floatFromInt(v),
            .float => |v| v,
        };
    }
};

pub const ParseResult = struct {
    val: ParsedNumber,
    end: usize,
};

pub const NumberError = error{InvalidNumber};

const POW10_EXACT = [23]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

inline fn isDigit(c: u8) bool {
    return (c -% '0') < 10;
}

inline fn loadU64Le(ptr: [*]const u8) u64 {
    return std.mem.readInt(u64, ptr[0..8], .little);
}

inline fn isEightDigits(chunk: u64) bool {
    return (((chunk +% 0x4646464646464646) | (chunk -% 0x3030303030303030)) & 0x8080808080808080) == 0;
}

inline fn parseEightDigits(chunk_in: u64) u64 {
    var val = ((chunk_in & 0x0F0F0F0F0F0F0F0F) *% 2561) >> 8;
    val = ((val & 0x00FF00FF00FF00FF) *% 6553601) >> 16;
    return ((val & 0x0000FFFF0000FFFF) *% 42949672960001) >> 32;
}

/// Parse a strict RFC 8259 JSON number starting at `ptr[start]` in a buffer
/// terminated by at least 8 non-number sentinel bytes (`0x00`).
pub inline fn parsePadded(ptr: [*]const u8, start: usize) NumberError!ParseResult {
    var p = start;
    var neg = false;
    if (ptr[p] == '-') {
        neg = true;
        p += 1;
    }

    const first = ptr[p];
    if (!isDigit(first)) return error.InvalidNumber;

    var sig: u64 = 0;
    var digits: u32 = 0;
    var truncated = false;
    var exp10: i32 = 0;

    if (first == '0') {
        p += 1;
        // RFC 8259 forbids leading zeros like `01`, `00`.
        if (isDigit(ptr[p])) return error.InvalidNumber;
    } else {
        sig = first - '0';
        digits = 1;
        p += 1;
        // Fast scalar loop for the common 1..4 digit integer prefix (avoids
        // wasted 8-byte SWAR checks on coordinates like -114.07 or IDs < 10000).
        while (digits < 5) {
            const d = ptr[p] -% '0';
            if (d >= 10) break;
            sig = sig * 10 + d;
            digits += 1;
            p += 1;
        }
        if (digits == 5) {
            if (comptime builtin.cpu.arch.endian() == .little) {
                const c8 = loadU64Le(ptr + p);
                if (isEightDigits(c8)) {
                    sig = sig * 100_000_000 + parseEightDigits(c8);
                    digits = 13;
                    p += 8;
                }
            }
            while (true) {
                const c = ptr[p];
                const d = c -% '0';
                if (d >= 10) break;
                p += 1;
                if (digits < 19) {
                    sig = sig * 10 + d;
                    digits += 1;
                } else {
                    truncated = true;
                    if (exp10 < 10000) exp10 += 1;
                }
            }
        }
    }

    const c_after_int = ptr[p];

    // Fast path: pure integer (most common case in JSON IDs, counts, timestamps).
    if (c_after_int != '.' and c_after_int != 'e' and c_after_int != 'E') {
        if (!truncated) {
            if (!neg) {
                return .{ .val = .{ .uint = sig }, .end = p };
            }
            if (sig == 0) {
                // Preserve IEEE-754 negative zero (`-0`).
                return .{ .val = .{ .float = -0.0 }, .end = p };
            }
            const min_i64_mag: u64 = @as(u64, std.math.maxInt(i64)) + 1;
            if (sig <= min_i64_mag) {
                const signed: i64 = @bitCast(@as(u64, 0) -% sig);
                return .{ .val = .{ .int = signed }, .end = p };
            }
        } else if (!neg and exp10 == 1) {
            // Exact 20-digit unsigned integer up to UINT64_MAX (18446744073709551615).
            const last_d: u64 = ptr[p - 1] - '0';
            const mul_res = @mulWithOverflow(sig, 10);
            if (mul_res[1] == 0) {
                const add_res = @addWithOverflow(mul_res[0], last_d);
                if (add_res[1] == 0) {
                    return .{ .val = .{ .uint = add_res[0] }, .end = p };
                }
            }
        }
        return parseFloatFallback(ptr, start, p);
    }

    return parseFloatTail(ptr, start, p, neg, sig, digits, exp10, truncated);
}

noinline fn parseFloatFallback(ptr: [*]const u8, start: usize, end: usize) NumberError!ParseResult {
    const f = std.fmt.parseFloat(f64, ptr[start..end]) catch return error.InvalidNumber;
    return .{ .val = .{ .float = f }, .end = end };
}

inline fn parseFloatTail(
    ptr: [*]const u8,
    start: usize,
    p_in: usize,
    neg: bool,
    sig_in: u64,
    digits_in: u32,
    exp10_in: i32,
    truncated_in: bool,
) NumberError!ParseResult {
    var p = p_in;
    var sig = sig_in;
    var digits = digits_in;
    var exp10 = exp10_in;
    var truncated = truncated_in;

    if (ptr[p] == '.') {
        p += 1;
        const frac_start = p;
        // Skip leading fractional zeros when integer part was 0 (e.g. 0.000123).
        if (sig == 0) {
            while (ptr[p] == '0') {
                p += 1;
                if (exp10 > -10000) exp10 -= 1;
            }
        }
        // SWAR 8-digit batch for long fractional parts (e.g. GeoJSON coordinates).
        if (comptime builtin.cpu.arch.endian() == .little) {
            while (digits <= 11) {
                const c8 = loadU64Le(ptr + p);
                if (!isEightDigits(c8)) break;
                sig = sig * 100_000_000 + parseEightDigits(c8);
                digits += 8;
                exp10 -= 8;
                p += 8;
            }
        }
        while (digits < 19) {
            const d = ptr[p] -% '0';
            if (d >= 10) break;
            sig = sig * 10 + d;
            digits += 1;
            exp10 -= 1;
            p += 1;
        }
        while (isDigit(ptr[p])) {
            truncated = true;
            p += 1;
        }
        if (p == frac_start) return error.InvalidNumber;
    }

    if (ptr[p] == 'e' or ptr[p] == 'E') {
        p += 1;
        var exp_neg = false;
        if (ptr[p] == '-') {
            exp_neg = true;
            p += 1;
        } else if (ptr[p] == '+') {
            p += 1;
        }
        const exp_start = p;
        var exp_part: i32 = 0;
        while (true) {
            const c = ptr[p];
            const d = c -% '0';
            if (d >= 10) break;
            p += 1;
            if (exp_part < 10000) exp_part = exp_part * 10 + d;
        }
        if (p == exp_start) return error.InvalidNumber;
        exp10 += if (exp_neg) -exp_part else exp_part;
    }

    if (sig == 0) {
        return .{ .val = .{ .float = if (neg) -0.0 else 0.0 }, .end = p };
    }

    if (!truncated) {
        // Fast path 1: exact IEEE-754 scaling (covers ~99% of coordinates/prices).
        if (sig <= (@as(u64, 1) << 53)) {
            if (exp10 == 0) {
                const f: f64 = @floatFromInt(sig);
                return .{ .val = .{ .float = if (neg) -f else f }, .end = p };
            }
            if (exp10 > 0 and exp10 <= 22) {
                const f = @as(f64, @floatFromInt(sig)) * POW10_EXACT[@intCast(exp10)];
                return .{ .val = .{ .float = if (neg) -f else f }, .end = p };
            }
            if (exp10 < 0 and exp10 >= -22) {
                const f = @as(f64, @floatFromInt(sig)) / POW10_EXACT[@intCast(-exp10)];
                return .{ .val = .{ .float = if (neg) -f else f }, .end = p };
            }
        }
        // Fast path 2: Eisel-Lemire 128-bit conversion.
        if (eiselLemire(sig, exp10)) |f| {
            return .{ .val = .{ .float = if (neg) -f else f }, .end = p };
        }
    }

    // Exact fallback for >19 significant digits, subnormals, overflow, or halfway ties.
    const f = std.fmt.parseFloat(f64, ptr[start..p]) catch return error.InvalidNumber;
    return .{ .val = .{ .float = f }, .end = p };
}

/// Parse a strict RFC 8259 JSON number from an unpadded slice (used by `jsvalue_bridge`).
pub fn parseBounded(input: []const u8, start: usize) NumberError!ParseResult {
    // 64 bytes max fast copy + 8 trailing zero bytes for SWAR 8-byte loads.
    var tmp: [72]u8 = @splat(0);
    var end = start;
    if (end < input.len and input[end] == '-') end += 1;
    while (end < input.len) : (end += 1) {
        const c = input[end];
        if (isDigit(c) or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-') continue;
        break;
    }
    const n = end - start;
    if (n == 0) return error.InvalidNumber;
    if (n <= 64) {
        @memcpy(tmp[0..n], input[start..end]);
        const r = try parsePadded(&tmp, 0);
        return .{ .val = r.val, .end = start + r.end };
    }
    // Very long number (> 63 chars): validate grammar directly and parseFloat.
    var p = start;
    if (p < input.len and input[p] == '-') p += 1;
    if (p >= input.len or !isDigit(input[p])) return error.InvalidNumber;
    if (input[p] == '0') {
        p += 1;
        if (p < input.len and isDigit(input[p])) return error.InvalidNumber;
    } else {
        while (p < input.len and isDigit(input[p])) : (p += 1) {}
    }
    if (p < input.len and input[p] == '.') {
        p += 1;
        const fs = p;
        while (p < input.len and isDigit(input[p])) : (p += 1) {}
        if (p == fs) return error.InvalidNumber;
    }
    if (p < input.len and (input[p] == 'e' or input[p] == 'E')) {
        p += 1;
        if (p < input.len and (input[p] == '+' or input[p] == '-')) p += 1;
        const es = p;
        while (p < input.len and isDigit(input[p])) : (p += 1) {}
        if (p == es) return error.InvalidNumber;
    }
    const f = std.fmt.parseFloat(f64, input[start..p]) catch return error.InvalidNumber;
    return .{ .val = .{ .float = f }, .end = p };
}

/// Validate strict RFC 8259 JSON number grammar without computing the float value.
pub inline fn skipNumberPadded(ptr: [*]const u8, start: usize) NumberError!usize {
    var p = start;
    if (ptr[p] == '-') p += 1;
    const first = ptr[p];
    if (!isDigit(first)) return error.InvalidNumber;
    if (first == '0') {
        p += 1;
        if (isDigit(ptr[p])) return error.InvalidNumber;
    } else {
        p += 1;
        while (isDigit(ptr[p])) : (p += 1) {}
    }
    if (ptr[p] == '.') {
        p += 1;
        const fs = p;
        while (isDigit(ptr[p])) : (p += 1) {}
        if (p == fs) return error.InvalidNumber;
    }
    if (ptr[p] == 'e' or ptr[p] == 'E') {
        p += 1;
        if (ptr[p] == '+' or ptr[p] == '-') p += 1;
        const es = p;
        while (isDigit(ptr[p])) : (p += 1) {}
        if (p == es) return error.InvalidNumber;
    }
    return p;
}

inline fn eiselLemire(sig: u64, q: i32) ?f64 {
    if (q < tables.POW5_MIN_EXP or q > tables.POW5_MAX_EXP) return null;
    const lz: u6 = @intCast(@clz(sig));
    const w: u64 = sig << lz;

    const entry = tables.pow5_parse[@intCast(q - tables.POW5_MIN_EXP)];
    const prod1: u128 = @as(u128, w) * @as(u128, entry.hi);
    var upper: u64 = @truncate(prod1 >> 64);
    var lower: u64 = @truncate(prod1);

    if ((upper & 0x1FF) == 0x1FF) {
        const prod2: u128 = @as(u128, w) * @as(u128, entry.lo);
        const mid: u64 = @truncate(prod2 >> 64);
        const add_res = @addWithOverflow(lower, mid);
        lower = add_res[0];
        upper += add_res[1];
        if (lower == std.math.maxInt(u64) and (upper & 0x1FF) == 0x1FF) {
            return null;
        }
    }

    const upperbit: u6 = @intCast(upper >> 63);
    const shift: u6 = upperbit + 9;
    var ret_m54: u64 = upper >> shift;

    // Ambiguous halfway check: fall back to exact parser.
    const rem_mask: u64 = (@as(u64, 1) << shift) - 1;
    if ((ret_m54 & 1) == 1 and (upper & rem_mask) == 0 and lower <= 1) {
        return null;
    }

    // Round to nearest even (54 -> 53 bits).
    ret_m54 += (ret_m54 & 1);
    var mantissa: u64 = ret_m54 >> 1;

    var exp2: i32 = ((217706 * q) >> 16) + 63 + 1023 - @as(i32, lz) + @as(i32, upperbit);
    if (mantissa >= (@as(u64, 1) << 53)) {
        mantissa >>= 1;
        exp2 += 1;
    }
    if (exp2 <= 0 or exp2 >= 0x7FF) return null;

    const bits: u64 = (@as(u64, @intCast(exp2)) << 52) | (mantissa & ((@as(u64, 1) << 52) - 1));
    return @bitCast(bits);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "number_parse: integers, negative zero, and strict RFC 8259 rejections" {
    var buf: [64]u8 = @splat(0);

    const cases = [_]struct { s: []const u8, exp: f64 }{
        .{ .s = "0", .exp = 0.0 },
        .{ .s = "-0", .exp = -0.0 },
        .{ .s = "42", .exp = 42.0 },
        .{ .s = "-9223372036854775808", .exp = -9223372036854775808.0 },
        .{ .s = "18446744073709551615", .exp = 18446744073709551615.0 },
        .{ .s = "-123.456789", .exp = -123.456789 },
        .{ .s = "1e-324", .exp = 0.0 },
        .{ .s = "5e-324", .exp = 5e-324 },
        .{ .s = "1.7976931348623157e308", .exp = 1.7976931348623157e308 },
        .{ .s = "1e500", .exp = std.math.inf(f64) },
    };
    for (cases) |c| {
        @memset(&buf, 0);
        @memcpy(buf[0..c.s.len], c.s);
        const r = try parsePadded(&buf, 0);
        try testing.expectEqual(c.s.len, r.end);
        try testing.expectEqual(@as(u64, @bitCast(c.exp)), @as(u64, @bitCast(r.val.toF64())));
    }

    const bad = [_][]const u8{ "+1", "01", "00", "1.", ".5", "1e", "1e+", "-", "--1" };
    for (bad) |s| {
        @memset(&buf, 0);
        @memcpy(buf[0..s.len], s);
        try testing.expectError(error.InvalidNumber, parsePadded(&buf, 0));
    }
}

test "number_parse: bit-exact differential vs std.fmt.parseFloat on 20,000 floats" {
    var prng = std.Random.DefaultPrng.init(0x20260606);
    const rng = prng.random();
    var buf: [64]u8 = @splat(0);
    for (0..20000) |_| {
        const sig = rng.intRangeAtMost(u64, 1, 9_999_999_999_999_999_999);
        const exp = rng.intRangeAtMost(i32, -315, 300);
        const neg = rng.boolean();
        const s = std.fmt.bufPrint(&buf, "{s}{d}e{d}", .{ if (neg) "-" else "", sig, exp }) catch unreachable;
        buf[s.len] = 0;
        const got = try parsePadded(&buf, 0);
        const ref = try std.fmt.parseFloat(f64, s);
        try testing.expectEqual(s.len, got.end);
        try testing.expectEqual(@as(u64, @bitCast(ref)), @as(u64, @bitCast(got.val.toF64())));
    }
}
