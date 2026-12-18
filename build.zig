const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const Linkage = enum { static, dynamic, both };
    const linkage = b.option(Linkage, "linkage", "Library linkage: static, dynamic, or both") orelse .static;
    const is_windows = target.result.os.tag == .windows;
    const strip_lib = optimize != .debug;

    const zvalue_dep = b.dependency("zvalue", .{ .target = target, .optimize = optimize });
    const zbuffer_dep = b.dependency("zbuffer", .{ .target = target, .optimize = optimize });
    const zvalue_module = zvalue_dep.module("zvalue");
    const zbuffer_module = zbuffer_dep.module("zbuffer");

    const zjson_module = b.addModule("zjson", .{
        .root_source_file = b.path("src/zjson.zig"),
        .target = target,
        .optimize = optimize,
    });
    zjson_module.addImport("zvalue", zvalue_module);
    zjson_module.addImport("zbuffer", zbuffer_module);

    const lib_step = b.step("lib", "Build libzjson C-ABI library (static/dynamic)");
    const build_static = linkage == .static or linkage == .both;
    const build_dynamic = linkage == .dynamic or linkage == .both;

    if (build_static) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
        });
        mod.addImport("zvalue", zvalue_module);
        mod.addImport("zbuffer", zbuffer_module);
        const lib = b.addLibrary(.{
            .name = if (is_windows and linkage == .both) "zjson_static" else "zjson",
            .linkage = .static,
            .root_module = mod,
        });
        lib.installHeader(b.path("include/zjson.h"), "zjson.h");
        const inst = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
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
        mod.addImport("zvalue", zvalue_module);
        mod.addImport("zbuffer", zbuffer_module);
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

    const test_step = b.step("test", "Run all tests");

    const test_files = [_][]const u8{
        "tests/stringify_test.zig",
        "tests/parse_test.zig",
        "tests/roundtrip_test.zig",
        "tests/hardening_tests.zig",
    };

    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });

        unit_tests.root_module.addImport("zjson", zjson_module);
        unit_tests.root_module.addImport("zvalue", zvalue_module);
        unit_tests.root_module.addImport("zbuffer", zbuffer_module);

        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    // Also run the tests inlined in src/zjson.zig and its submodules.
    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zjson.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    src_tests.root_module.addImport("zvalue", zvalue_module);
    src_tests.root_module.addImport("zbuffer", zbuffer_module);
    const run_src_tests = b.addRunArtifact(src_tests);
    test_step.dependOn(&run_src_tests.step);

    // Cross-engine benchmark harness (bench/compare/zjson_bench.zig).
    // Links libc ONLY on the benchmark binary so std.heap.c_allocator matches
    // the glibc malloc used by yyjson, simdjson, and sonic-rs; zjson itself
    // remains 100% pure Zig with zero libc dependency.
    const xbench_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/zjson_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    xbench_mod.addImport("zjson", zjson_module);
    xbench_mod.addImport("zvalue", zvalue_module);
    const xbench_exe = b.addExecutable(.{
        .name = "zjson_xbench",
        .root_module = xbench_mod,
    });
    const install_xbench = b.addInstallArtifact(xbench_exe, .{});
    const xbench_step = b.step("xbench", "Build the cross-engine JSON benchmark binary");
    xbench_step.dependOn(&install_xbench.step);

    b.default_step = test_step;
}
