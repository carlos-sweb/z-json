//! Example 08: Exact 64-bit signed/unsigned integers (e.g. Snowflake IDs) and IEEE-754 floats.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const input =
        \\{
        \\  "i64_min": -9223372036854775808,
        \\  "i64_max": 9223372036854775807,
        \\  "u64_max": 18446744073709551615,
        \\  "snowflake_id": 17324598123456789012,
        \\  "pi": 3.141592653589793,
        \\  "tiny": 1e-308
        \\}
    ;

    var doc = try zjson.parse(allocator, input);
    defer doc.deinit();

    const root = doc.root();
    const min_i = root.get("i64_min").?.asInt().?;
    const max_i = root.get("i64_max").?.asInt().?;
    const max_u = root.get("u64_max").?.asUint().?;
    const snowflake = root.get("snowflake_id").?.asUint().?;
    const pi = root.get("pi").?.asFloat().?;
    const tiny = root.get("tiny").?.asFloat().?;

    std.debug.print(
        "[08] i64_min={d} i64_max={d} u64_max={d} snowflake={d} pi={d} tiny={e}\n",
        .{ min_i, max_i, max_u, snowflake, pi, tiny },
    );

    // Lossless round-trip check
    const out = try doc.stringify(allocator);
    defer allocator.free(out);
    std.debug.print("[08] roundtrip: {s}\n", .{out});
}
