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
        if (!build_static) {
            lib.installHeader(b.path("include/zjson.h"), "zjson.h");
        }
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
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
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

    // ── Examples (`zig build examples` / `zig build run-examples`) ─────────────
    const examples_step = b.step("examples", "Build all 10 Zig + C11 usage examples");
    const run_examples_step = b.step("run-examples", "Build and run all 10 Zig + C11 usage examples");

    const zig_examples = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "ex01_parse_api_response", .path = "examples/01_parse_api_response.zig" },
        .{ .name = "ex02_validate_webhook", .path = "examples/02_validate_webhook.zig" },
        .{ .name = "ex03_config_loader", .path = "examples/03_config_loader.zig" },
        .{ .name = "ex04_ndjson_log_processor", .path = "examples/04_ndjson_log_processor.zig" },
        .{ .name = "ex05_pretty_print_and_minify", .path = "examples/05_pretty_print_and_minify.zig" },
        .{ .name = "ex06_buffer_reuse_batch", .path = "examples/06_buffer_reuse_batch.zig" },
        .{ .name = "ex07_object_and_array_iteration", .path = "examples/07_object_and_array_iteration.zig" },
        .{ .name = "ex08_large_integers_and_floats", .path = "examples/08_large_integers_and_floats.zig" },
        .{ .name = "ex09_deep_nesting_and_wtf8", .path = "examples/09_deep_nesting_and_wtf8.zig" },
    };

    inline for (zig_examples) |ex| {
        const ex_mod = b.createModule(.{
            .root_source_file = b.path(ex.path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zjson", .module = zjson_module }},
        });
        const ex_exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = ex_mod,
        });
        const inst = b.addInstallArtifact(ex_exe, .{});
        examples_step.dependOn(&inst.step);
        const run = b.addRunArtifact(ex_exe);
        run_examples_step.dependOn(&run.step);
    }

    const c_ex_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_ex_mod.addCSourceFile(.{
        .file = b.path("examples/10_c_abi_consumer.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
    });
    c_ex_mod.addIncludePath(b.path("include"));
    const c_ex_exe = b.addExecutable(.{
        .name = "ex10_c_abi_consumer",
        .root_module = c_ex_mod,
    });
    c_ex_exe.root_module.linkLibrary(c_static);
    const inst_c_ex = b.addInstallArtifact(c_ex_exe, .{});
    examples_step.dependOn(&inst_c_ex.step);
    run_examples_step.dependOn(&b.addRunArtifact(c_ex_exe).step);

    b.default_step = test_step;
}
