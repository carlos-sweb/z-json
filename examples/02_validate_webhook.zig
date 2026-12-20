//! Example 02: Zero-heap webhook ingress validation before allocating a DOM.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(_: std.process.Init) !void {
    const payloads = [_]struct { label: []const u8, body: []const u8 }{
        .{ .label = "valid_event", .body = "{\"event\":\"invoice.paid\",\"amount\":4990}" },
        .{ .label = "trailing_comma", .body = "{\"event\":\"invoice.paid\",}" },
        .{ .label = "trailing_junk", .body = "{\"ok\":true} extra" },
        .{ .label = "lone_surrogate", .body = "{\"bad\":\"\\uD800\"}" },
        .{ .label = "too_deep", .body = "[[[[[[[[[[1]]]]]]]]]]" },
    };

    var accepted: usize = 0;
    var rejected: usize = 0;

    for (payloads) |p| {
        if (zjson.validateWithOptions(p.body, .{ .max_depth = 8, .strict_utf8 = true })) |_| {
            accepted += 1;
            std.debug.print("[02] ACCEPT {s}\n", .{p.label});
        } else |err| {
            rejected += 1;
            std.debug.print("[02] REJECT {s} -> {s}\n", .{ p.label, @errorName(err) });
        }
    }

    std.debug.print("[02] summary: accepted={d} rejected={d}\n", .{ accepted, rejected });
}
