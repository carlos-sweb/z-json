//! Example 04: Process NDJSON (newline-delimited JSON) structured logs.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const ndjson =
        \\{"ts":1700000001,"svc":"auth","level":"info","ms":4.2,"msg":"login ok"}
        \\{"ts":1700000002,"svc":"billing","level":"error","ms":182.5,"msg":"gateway timeout"}
        \\{"ts":1700000003,"svc":"auth","level":"warn","ms":21.0,"msg":"slow hash"}
        \\{"ts":1700000004,"svc":"billing","level":"error","ms":95.3,"msg":"retry failed"}
        \\{"ts":1700000005,"svc":"search","level":"info","ms":8.1,"msg":"query ok"}
    ;

    var total: usize = 0;
    var errors: usize = 0;
    var sum_ms: f64 = 0.0;
    var max_ms: f64 = 0.0;

    var lines = std.mem.splitScalar(u8, ndjson, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        var doc = try zjson.parse(allocator, trimmed);
        defer doc.deinit();

        const root = doc.root();
        const level = root.get("level").?.asString().?;
        const ms = root.get("ms").?.asFloat().?;

        total += 1;
        sum_ms += ms;
        if (ms > max_ms) max_ms = ms;

        if (std.mem.eql(u8, level, "error")) {
            errors += 1;
            std.debug.print(
                "[04] ERROR svc={s} ms={d:.1} msg=\"{s}\"\n",
                .{ root.get("svc").?.asString().?, ms, root.get("msg").?.asString().? },
            );
        }
    }

    const avg_ms = sum_ms / @as(f64, @floatFromInt(total));
    std.debug.print(
        "[04] processed={d} errors={d} avg_ms={d:.2} max_ms={d:.1}\n",
        .{ total, errors, avg_ms, max_ms },
    );
}
