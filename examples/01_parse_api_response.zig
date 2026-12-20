//! Example 01: Parse a REST API response and extract nested fields safely.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const payload =
        \\{
        \\  "status": "ok",
        \\  "request_id": "req_9f83a1",
        \\  "user": {
        \\    "id": 42,
        \\    "name": "Ada Lovelace",
        \\    "verified": true,
        \\    "balance": 128.75,
        \\    "nickname": null,
        \\    "roles": ["admin", "maintainer"]
        \\  }
        \\}
    ;

    var doc = try zjson.parse(allocator, payload);
    defer doc.deinit();

    const root = doc.root();
    const user = root.get("user") orelse return error.MissingUser;

    const id = user.get("id").?.asInt().?;
    const name = user.get("name").?.asString().?;
    const verified = user.get("verified").?.asBool().?;
    const balance = user.get("balance").?.asFloat().?;
    const has_nick = !user.get("nickname").?.isNull();
    const first_role = user.get("roles").?.at(0).?.asString().?;

    std.debug.print(
        "[01] status={s} user=#{d} {s} verified={} balance={d:.2} nick={} primary_role={s}\n",
        .{ root.get("status").?.asString().?, id, name, verified, balance, has_nick, first_role },
    );
}
