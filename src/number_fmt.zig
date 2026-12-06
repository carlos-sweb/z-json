//! Zero-allocation JSON number formatter writing directly to `dst: [*]u8`.
//!
//! - Integers (`u64` / `i64`): 2-digit pair lookup table (`00..99`).
//! - Floats (`f64`): safe-integer fast path + Giulietti's Schubfach algorithm
//!   producing the exact shortest round-trip decimal representation formatted
//!   according to JSON / ECMA-262 rules (`1e-6 <= |x| < 1e21` fixed, else
//!   scientific; `NaN`/`±Inf` -> `"null"`, `-0.0` -> `"0"`).
//!
//! Every function writes at most `MAX_NUMBER_BYTES` (32) bytes.

const std = @import("std");
const tables = @import("pow10_tables.zig");

pub const MAX_NUMBER_BYTES: usize = 40;

const DIGIT_PAIRS: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |i| {
        t[i * 2] = '0' + @as(u8, @intCast(i / 10));
        t[i * 2 + 1] = '0' + @as(u8, @intCast(i % 10));
    }
    break :blk t;
};

/// Write an unsigned 32-bit integer `< 10_000` (1..4 digits).
inline fn writeU32Max4(dst_in: [*]u8, v: u32) [*]u8 {
    var dst = dst_in;
    if (v < 100) {
        if (v < 10) {
            dst[0] = '0' + @as(u8, @intCast(v));
            return dst + 1;
        }
        const idx = @as(usize, v) * 2;
        dst[0] = DIGIT_PAIRS[idx];
        dst[1] = DIGIT_PAIRS[idx + 1];
        return dst + 2;
    }
    const hi = v / 100;
    const lo = v - hi * 100;
    if (hi < 10) {
        dst[0] = '0' + @as(u8, @intCast(hi));
        dst += 1;
    } else {
        const h_idx = @as(usize, hi) * 2;
        dst[0] = DIGIT_PAIRS[h_idx];
        dst[1] = DIGIT_PAIRS[h_idx + 1];
        dst += 2;
    }
    const l_idx = @as(usize, lo) * 2;
    dst[0] = DIGIT_PAIRS[l_idx];
    dst[1] = DIGIT_PAIRS[l_idx + 1];
    return dst + 2;
}

/// Write an unsigned 32-bit integer `< 100_000_000` (1..8 digits) using fast
/// 32-bit multiply-by-constant divisions + 2-digit pair LUT.
inline fn writeU32Max8(dst_in: [*]u8, v: u32) [*]u8 {
    if (v < 10_000) return writeU32Max4(dst_in, v);
    const top = v / 10_000;
    const bot = v - top * 10_000;
    const dst = writeU32Max4(dst_in, top);
    const b_hi = bot / 100;
    const b_lo = bot - b_hi * 100;
    const bh_idx = @as(usize, b_hi) * 2;
    const bl_idx = @as(usize, b_lo) * 2;
    dst[0] = DIGIT_PAIRS[bh_idx];
    dst[1] = DIGIT_PAIRS[bh_idx + 1];
    dst[2] = DIGIT_PAIRS[bl_idx];
    dst[3] = DIGIT_PAIRS[bl_idx + 1];
    return dst + 4;
}

/// Write exactly 8 zero-padded decimal digits for `v < 10^8`.
inline fn writeU32Pad8(dst: [*]u8, v: u32) [*]u8 {
    const hi = v / 10_000;
    const lo = v - hi * 10_000;
    const a = hi / 100;
    const b = hi - a * 100;
    const c = lo / 100;
    const d = lo - c * 100;
    dst[0] = DIGIT_PAIRS[@as(usize, a) * 2];
    dst[1] = DIGIT_PAIRS[@as(usize, a) * 2 + 1];
    dst[2] = DIGIT_PAIRS[@as(usize, b) * 2];
    dst[3] = DIGIT_PAIRS[@as(usize, b) * 2 + 1];
    dst[4] = DIGIT_PAIRS[@as(usize, c) * 2];
    dst[5] = DIGIT_PAIRS[@as(usize, c) * 2 + 1];
    dst[6] = DIGIT_PAIRS[@as(usize, d) * 2];
    dst[7] = DIGIT_PAIRS[@as(usize, d) * 2 + 1];
    return dst + 8;
}

/// Write an unsigned 64-bit integer directly to `dst` (max 20 bytes) using
/// at most two 64-bit splits and fast 32-bit chunk formatting.
pub inline fn writeU64(dst_in: [*]u8, value: u64) [*]u8 {
    if (value < 100_000_000) {
        return writeU32Max8(dst_in, @intCast(value));
    }
    if (value < 10_000_000_000_000_000) {
        const hi: u32 = @intCast(value / 100_000_000);
        const lo: u32 = @intCast(value - @as(u64, hi) * 100_000_000);
        const mid = writeU32Max8(dst_in, hi);
        return writeU32Pad8(mid, lo);
    }
    const top: u32 = @intCast(value / 10_000_000_000_000_000);
    const rem = value - @as(u64, top) * 10_000_000_000_000_000;
    const mid_v: u32 = @intCast(rem / 100_000_000);
    const lo_v: u32 = @intCast(rem - @as(u64, mid_v) * 100_000_000);
    const p1 = writeU32Max8(dst_in, top);
    const p2 = writeU32Pad8(p1, mid_v);
    return writeU32Pad8(p2, lo_v);
}

/// Write a signed 64-bit integer directly to `dst` (max 21 bytes).
pub inline fn writeI64(dst_in: [*]u8, value: i64) [*]u8 {
    if (value < 0) {
        dst_in[0] = '-';
        const mag: u64 = @as(u64, 0) -% @as(u64, @bitCast(value));
        return writeU64(dst_in + 1, mag);
    }
    return writeU64(dst_in, @intCast(value));
}

/// Write an IEEE-754 `f64` directly to `dst` (max 32 bytes, 0 allocations).
/// `NaN` and `±Inf` emit `"null"`; `-0.0` emits `"0"`.
pub inline fn writeF64(dst_in: [*]u8, val: f64) [*]u8 {
    const raw: u64 = @bitCast(val);
    const exp_bits: u32 = @intCast((raw >> 52) & 0x7FF);
    if (exp_bits == 0x7FF) {
        dst_in[0..4].* = "null".*;
        return dst_in + 4;
    }
    const abs_bits = raw & 0x7FFF_FFFF_FFFF_FFFF;
    if (abs_bits == 0) {
        dst_in[0] = '0';
        return dst_in + 1;
    }

    // Pure integer-domain check for exact safe integers |x| in [1, 2^53)
    // (avoids FP<->INT cross-domain cvttsd2si stalls on non-integer floats).
    if (exp_bits >= 1023 and exp_bits <= 1075) {
        const frac_bits: u6 = @intCast(1075 - exp_bits);
        const frac_mask: u64 = (@as(u64, 1) << frac_bits) - 1;
        if ((raw & frac_mask) == 0) {
            var dst = dst_in;
            if ((raw >> 63) != 0) {
                dst[0] = '-';
                dst += 1;
            }
            const mag: u64 = ((@as(u64, 1) << 52) | (raw & ((@as(u64, 1) << 52) - 1))) >> frac_bits;
            return writeU64(dst, mag);
        }
    }

    return writeF64Slow(dst_in, raw, exp_bits);
}

noinline fn writeF64Slow(dst_in: [*]u8, raw: u64, exp_bits: u32) [*]u8 {
    var dst = dst_in;
    if ((raw >> 63) != 0) {
        dst[0] = '-';
        dst += 1;
    }
    const dec = schubfachDecimal(exp_bits, raw & ((@as(u64, 1) << 52) - 1));
    return formatDecimal(dst, dec.digits, dec.exp10);
}

const Decimal = struct {
    digits: u64,
    exp10: i32,
};

inline fn floorLog2Pow10(k: i32) i32 {
    // Exact for all k in [-324..324]: floor(k * log2(10))
    // 108853 / 32768 = 3.32192993..., exact for |k| <= 1233 using 1741647 / 2^19!
    return @intCast((@as(i64, k) * 1741647) >> 19);
}

inline fn mulRop(g1: u64, g0: u64, u_sh: u64) u64 {
    const p0: u128 = @as(u128, g0) * @as(u128, u_sh);
    const p1: u128 = @as(u128, g1) * @as(u128, u_sh) + (p0 >> 64);
    const hi: u64 = @truncate(p1 >> 63);
    const sticky: u64 = @intFromBool((p1 & ((@as(u128, 1) << 63) - 1)) != 0);
    return hi | sticky;
}

/// Giulietti's Schubfach algorithm: returns shortest `(digits, exp10)` such
/// that `digits * 10^exp10` rounds back to the original positive finite `f64`.
inline fn schubfachDecimal(exp_bits: u32, man_bits: u64) Decimal {
    var c: u64 = undefined;
    var q: i32 = undefined;
    var out_boundary = false;

    if (exp_bits != 0) {
        c = (@as(u64, 1) << 52) | man_bits;
        q = @as(i32, @intCast(exp_bits)) - 1075;
        out_boundary = (man_bits == 0 and exp_bits > 1);
    } else {
        c = man_bits;
        q = -1074;
    }

    const cb: u64 = c << 2;
    const cb_l: u64 = cb - (if (out_boundary) @as(u64, 1) else @as(u64, 2));
    const cb_r: u64 = cb + 2;
    const even: bool = (c & 1) == 0;

    const k: i32 = if (out_boundary)
        @intCast((@as(i64, q) * 1262611 - 524031) >> 22)
    else
        @intCast((@as(i64, q) * 1262611) >> 22);

    const neg_k: i32 = -k;
    const r_neg_k: i32 = floorLog2Pow10(neg_k);
    const sh: u6 = @intCast(q + r_neg_k);

    const g = tables.schubfach_g[@intCast(neg_k - tables.SCHUBFACH_MIN_K)];
    const vb = mulRop(g.hi, g.lo, cb << sh);
    const vbl = mulRop(g.hi, g.lo, cb_l << sh);
    const vbr = mulRop(g.hi, g.lo, cb_r << sh);

    const lower = vbl + @intFromBool(!even);
    const upper = vbr - @intFromBool(!even);

    const s = vb >> 2;
    var digits: u64 = undefined;
    var exp10: i32 = undefined;

    if (s >= 100) {
        const s_div10 = s / 10;
        const sp10 = s_div10 * 10;
        const upin = lower <= (sp10 << 2);
        const wpin = ((sp10 + 10) << 2) <= upper;
        if (upin != wpin) {
            digits = s_div10 + @intFromBool(!upin);
            exp10 = k + 1;
            return .{ .digits = digits, .exp10 = exp10 };
        }
    }

    const u = s;
    const w = s + 1;
    const upin = lower <= (u << 2);
    const wpin = (w << 2) <= upper;
    if (upin != wpin) {
        digits = if (upin) u else w;
        exp10 = k;
        return .{ .digits = digits, .exp10 = exp10 };
    }

    const cmp: i128 = @as(i128, vb) - @as(i128, (u + w) << 1);
    digits = if (cmp < 0 or (cmp == 0 and (u & 1) == 0)) u else w;
    exp10 = k;
    return .{ .digits = digits, .exp10 = exp10 };
}

inline fn formatDecimal(dst_in: [*]u8, digits: u64, exp10: i32) [*]u8 {
    // 32-byte padded local buffer allows branchless 16-byte vector copies.
    var d_buf: [32]u8 = undefined;
    const d_end = writeU64(&d_buf, digits);
    const orig_n: usize = @intFromPtr(d_end) - @intFromPtr(&d_buf);
    const dec_exp: i32 = exp10 + @as(i32, @intCast(orig_n));

    var n = orig_n;
    while (n > 1 and d_buf[n - 1] == '0') : (n -= 1) {}

    var dst = dst_in;

    // Fixed notation for 1e-6 <= |x| < 1e21 (ECMA-262 & standard JSON).
    if (dec_exp >= 1 and dec_exp <= 21) {
        const de: usize = @intCast(dec_exp);
        if (n <= de) {
            dst[0..16].* = d_buf[0..16].*;
            if (n > 16) dst[16] = d_buf[16];
            dst += n;
            const zeros = de - n;
            if (zeros > 0) {
                @memset(dst[0..zeros], '0');
                dst += zeros;
            }
            return dst;
        }
        // de < n <= 17 -> de in 1..16, frac in 1..16: 2 branchless 16-byte stores!
        dst[0..16].* = d_buf[0..16].*;
        dst[de] = '.';
        dst[de + 1 ..][0..16].* = d_buf[de..][0..16].*;
        return dst + n + 1;
    }

    if (dec_exp <= 0 and dec_exp > -6) {
        dst[0] = '0';
        dst[1] = '.';
        dst += 2;
        const zeros: usize = @intCast(-dec_exp);
        if (zeros > 0) {
            @memset(dst[0..zeros], '0');
            dst += zeros;
        }
        dst[0..16].* = d_buf[0..16].*;
        if (n > 16) dst[16] = d_buf[16];
        return dst + n;
    }

    // Scientific notation: `d[.ddd]e[+/-]ee`
    dst[0] = d_buf[0];
    dst += 1;
    if (n > 1) {
        dst[0] = '.';
        dst += 1;
        dst[0..16].* = d_buf[1..17].*;
        dst += n - 1;
    }
    dst[0] = 'e';
    const sci_exp = dec_exp - 1;
    if (sci_exp >= 0) {
        dst[1] = '+';
        return writeU32Max4(dst + 2, @intCast(sci_exp));
    } else {
        dst[1] = '-';
        return writeU32Max4(dst + 2, @intCast(-sci_exp));
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const number_parse = @import("number_parse.zig");

fn fmtSlice(buf: *[MAX_NUMBER_BYTES]u8, val: f64) []const u8 {
    const end = writeF64(buf, val);
    return buf[0 .. @intFromPtr(end) - @intFromPtr(buf)];
}

test "number_fmt: edge cases, integers, and scientific thresholds" {
    var buf: [MAX_NUMBER_BYTES]u8 = undefined;
    try testing.expectEqualStrings("0", fmtSlice(&buf, 0.0));
    try testing.expectEqualStrings("0", fmtSlice(&buf, -0.0));
    try testing.expectEqualStrings("null", fmtSlice(&buf, std.math.nan(f64)));
    try testing.expectEqualStrings("null", fmtSlice(&buf, std.math.inf(f64)));
    try testing.expectEqualStrings("null", fmtSlice(&buf, -std.math.inf(f64)));
    try testing.expectEqualStrings("42", fmtSlice(&buf, 42.0));
    try testing.expectEqualStrings("-123456789", fmtSlice(&buf, -123456789.0));
    try testing.expectEqualStrings("0.1", fmtSlice(&buf, 0.1));
    try testing.expectEqualStrings("0.3", fmtSlice(&buf, 0.3));
    try testing.expectEqualStrings("-123.456789", fmtSlice(&buf, -123.456789));
    try testing.expectEqualStrings("0.000001", fmtSlice(&buf, 1e-6));
    try testing.expectEqualStrings("1e-7", fmtSlice(&buf, 1e-7));
    try testing.expectEqualStrings("100000000000000000000", fmtSlice(&buf, 1e20));
    try testing.expectEqualStrings("1e+21", fmtSlice(&buf, 1e21));
    try testing.expectEqualStrings("5e-324", fmtSlice(&buf, 5e-324));
    try testing.expectEqualStrings("1.7976931348623157e+308", fmtSlice(&buf, 1.7976931348623157e308));
}

test "number_fmt: 100% bit-exact round-trip across 50,000 random f64 values" {
    var prng = std.Random.DefaultPrng.init(0x20260607);
    const rng = prng.random();
    var buf: [MAX_NUMBER_BYTES]u8 = undefined;
    var padded: [64]u8 = @splat(0);

    for (0..50000) |_| {
        const exp = rng.intRangeAtMost(u64, 0, 0x7FE);
        const man = rng.int(u52);
        if (exp == 0 and man == 0) continue;
        const sign: u64 = @as(u64, @intFromBool(rng.boolean())) << 63;
        const bits: u64 = sign | (exp << 52) | man;
        const x: f64 = @bitCast(bits);

        const s = fmtSlice(&buf, x);
        @memset(&padded, 0);
        @memcpy(padded[0..s.len], s);
        const parsed = try number_parse.parsePadded(&padded, 0);
        try testing.expectEqual(s.len, parsed.end);
        try testing.expectEqual(bits, @as(u64, @bitCast(parsed.val.toF64())));
    }
}
