//! Example 03: Load application configuration JSON into typed Zig structs with defaults.

const std = @import("std");
const zjson = @import("zjson");

const AppConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    workers: u16 = 4,
    enable_metrics: bool = false,
    db_path: []const u8 = "data/app.db",
    origins_count: usize = 0,
};

fn loadConfig(doc: *const zjson.Document) !AppConfig {
    const root = doc.root();
    if (root.tag() != .object) return error.InvalidConfig;

    var cfg = AppConfig{};

    if (root.get("server")) |srv| {
        if (srv.get("host")) |v| if (v.asString()) |s| {
            cfg.host = s;
        };
        if (srv.get("port")) |v| if (v.asUint()) |p| {
            cfg.port = std.math.cast(u16, p) orelse return error.InvalidPort;
        };
        if (srv.get("workers")) |v| if (v.asUint()) |w| {
            cfg.workers = std.math.cast(u16, w) orelse return error.InvalidWorkers;
        };
    }

    if (root.get("features")) |feat| {
        if (feat.get("metrics")) |v| if (v.asBool()) |b| {
            cfg.enable_metrics = b;
        };
    }

    if (root.get("database")) |db| {
        if (db.get("path")) |v| if (v.asString()) |s| {
            cfg.db_path = s;
        };
    }

    if (root.get("allowed_origins")) |origins| {
        cfg.origins_count = origins.len();
    }

    return cfg;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const raw_cfg =
        \\{
        \\  "server": { "host": "0.0.0.0", "port": 9443, "workers": 8 },
        \\  "database": { "path": "/var/lib/app/prod.db" },
        \\  "features": { "metrics": true },
        \\  "allowed_origins": ["https://app.example.com", "https://admin.example.com"]
        \\}
    ;

    var doc = try zjson.parse(allocator, raw_cfg);
    defer doc.deinit();

    const cfg = try loadConfig(&doc);
    std.debug.print(
        "[03] {s}:{d} workers={d} metrics={} db={s} origins={d}\n",
        .{ cfg.host, cfg.port, cfg.workers, cfg.enable_metrics, cfg.db_path, cfg.origins_count },
    );
}
