const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const Linkage = enum { static, dynamic, both };
    const linkage = b.option(Linkage, "linkage", "Library linkage: static, dynamic, or both") orelse .static;
    const is_windows = target.result.os.tag == .windows;
    const strip_lib = optimize != .debug;

    const zjson_module = b.addModule("zjson", .{
        .root_source_file = b.path("src/zjson.zig"),
        .target = target,
        .optimize = optimize,
    });

    // ── C-ABI library (`zig build lib -Dlinkage=static|dynamic|both`) ──────────
    const lib_step = b.step("lib", "Build libzjson C-ABI library (static/dynamic)");
    const build_static = linkage == .static or linkage == .both;
    const build_dynamic = linkage == .dynamic or linkage == .both;

    var static_lib_for_test: ?*std.Build.Step.Compile = null;

    if (build_static) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
        });
        const lib = b.addLibrary(.{
            .name = if (is_windows and linkage == .both) "zjson_static" else "zjson",
            .linkage = .static,
            .root_module = mod,
        });
        lib.installHeader(b.path("include/zjson.h"), "zjson.h");
        const inst = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
        static_lib_for_test = lib;
    }

    if (build_dynamic) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
            .link_libc = true,
        });
        const lib = b.addLibrary(.{
            .name = "zjson",
            .linkage = .dynamic,
            .root_module = mod,
        });
        lib.installHeader(b.path("include/zjson.h"), "zjson.h");
        const inst = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
    }

    // ── API docs (`zig build docs`) ────────────────────────────────────────────
    const docs_library = b.addLibrary(.{
        .name = "zjson",
        .root_module = zjson_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate Zig API documentation");
    docs_step.dependOn(&install_docs.step);

    // ── Unit tests + RFC 8259 conformance + C-ABI integration test ─────────────
    const test_step = b.step("test", "Run all Zig unit tests, RFC 8259 suite, and C-ABI test");

    const test_files = [_][]const u8{
        "tests/parse_test.zig",
        "tests/stringify_test.zig",
        "tests/roundtrip_test.zig",
        "tests/rfc8259_test.zig",
        "tests/hardening_tests.zig",
    };

    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zjson", .module = zjson_module }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zjson.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(src_tests).step);

    // C-ABI integration test (-std=c11 -Wall -Wextra -Werror)
    const c_test_step = b.step("test-c", "Run C-ABI integration test");
    const c_static = static_lib_for_test orelse blk: {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        });
        break :blk b.addLibrary(.{
            .name = "zjson",
            .linkage = .static,
            .root_module = mod,
        });
    };
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_mod.addCSourceFile(.{
        .file = b.path("tests/c_abi_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    c_mod.addIncludePath(b.path("include"));
    const c_exe = b.addExecutable(.{
        .name = "zjson_c_abi_test",
        .root_module = c_mod,
    });
    c_exe.root_module.linkLibrary(c_static);
    const run_c = b.addRunArtifact(c_exe);
    c_test_step.dependOn(&run_c.step);
    test_step.dependOn(&run_c.step);

    // ── Cross-engine benchmark harness (`zig build xbench`) ────────────────────
    // Links libc ONLY on the benchmark binary so std.heap.c_allocator matches
    // the glibc malloc used by yyjson (C) and sonic-rs (Rust); zjson itself
    // remains 100% pure Zig with zero libc dependency.
    const xbench_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/zjson_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    xbench_mod.addImport("zjson", zjson_module);
    const xbench_exe = b.addExecutable(.{
        .name = "zjson_xbench",
        .root_module = xbench_mod,
    });
    const install_xbench = b.addInstallArtifact(xbench_exe, .{});
    const xbench_step = b.step("xbench", "Build the cross-engine JSON benchmark binary");
    xbench_step.dependOn(&install_xbench.step);

    b.default_step = test_step;
}
