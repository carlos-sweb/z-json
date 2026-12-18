//! C-ABI entrypoint for `libzjson.{a,lib,so,dll}`.
//!
//! Exports:
//!   - `zrun_json_install`      (ECMA-262 JSON namespace via JsonHostVTable)
//!   - `zrun_json_parse_module` (ESM `import ... with { type: "json" }`)
//!   - `zjson_validate`         (standalone zero-allocation RFC 8259 validator)
//!
//! Zero dependency on `z-interpreter` or VM internals.

const zjson = @import("zjson.zig");
const abi = @import("json_host_abi.zig");
const builtins = @import("json_builtins.zig");

export fn zrun_json_install(ctx: *anyopaque, vtable: *const abi.JsonHostVTable) callconv(.c) c_int {
    return builtins.installWithHost(.{ .ctx = ctx, .vtable = vtable });
}

export fn zrun_json_parse_module(
    ctx: *anyopaque,
    vtable: *const abi.JsonHostVTable,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) callconv(.c) c_int {
    return builtins.parseModuleWithHost(.{ .ctx = ctx, .vtable = vtable }, src_ptr[0..src_len], out_bits);
}

/// Validates RFC 8259 JSON text with zero heap allocations.
/// Returns 0 if valid, -1 if invalid.
export fn zjson_validate(src_ptr: [*]const u8, src_len: usize) callconv(.c) c_int {
    zjson.validate(src_ptr[0..src_len]) catch return -1;
    return 0;
}
