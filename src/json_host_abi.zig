//! C-ABI Host VTable for decoupled ECMA-262 JSON (`libzjson_builtin.{a,lib,so}`).
//!
//! This file deliberately imports ONLY `std` and `zvalue` — NEVER `interpreter.zig`,
//! `bytecode`, `builtins`, or any other interpreter module. That guarantees
//! `libzjson_builtin` compiles as a tiny, standalone library (~150-250 KB) with
//! zero duplicated VM/Interpreter code.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

pub const JsonSlice = extern struct {
    ptr: [*]const u8,
    len: usize,
};

pub const JsonMethodFn = *const fn (
    ctx: *anyopaque,
    vtable: *const JsonHostVTable,
    this_bits: u64,
    args_ptr: [*]const u64,
    args_len: usize,
    out_bits: *u64,
) callconv(.c) c_int;

pub const JsonHostVTable = extern struct {
    // Host GC allocator bridge (ensures zjson.parse allocates on Interpreter's gc_allocator).
    alloc_raw: *const fn (ctx: *anyopaque, len: usize, align_log2: u8) callconv(.c) ?[*]u8,
    resize_raw: *const fn (ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8, new_len: usize) callconv(.c) bool,
    remap_raw: *const fn (ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8, new_len: usize) callconv(.c) ?[*]u8,
    free_raw: *const fn (ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8) callconv(.c) void,

    // Namespace installation (global `JSON` with stringify/parse/rawJSON/isRawJSON).
    install_json_namespace: *const fn (
        ctx: *anyopaque,
        stringify_cb: JsonMethodFn,
        parse_cb: JsonMethodFn,
        raw_json_cb: JsonMethodFn,
        is_raw_json_cb: JsonMethodFn,
    ) callconv(.c) c_int,

    // Property & call operations.
    get_property: *const fn (ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize, out_bits: *u64) callconv(.c) c_int,
    call_value: *const fn (
        ctx: *anyopaque,
        fn_bits: u64,
        this_bits: u64,
        args_ptr: [*]const u64,
        args_len: usize,
        name_ptr: [*]const u8,
        name_len: usize,
        out_bits: *u64,
    ) callconv(.c) c_int,
    create_data_property: *const fn (ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize, val_bits: u64, out_ok: *bool) callconv(.c) c_int,
    delete_property: *const fn (ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize) callconv(.c) c_int,

    // Key enumeration (returned slices allocated by host, freed via free_keys).
    own_enumerable_keys: *const fn (ctx: *anyopaque, obj_bits: u64, out_ptr: *?[*]JsonSlice, out_len: *usize) callconv(.c) c_int,
    free_keys: *const fn (ctx: *anyopaque, ptr: ?[*]JsonSlice, len: usize) callconv(.c) void,

    // Coercions & string formatting.
    to_length: *const fn (ctx: *anyopaque, val_bits: u64, out_len: *usize) callconv(.c) c_int,
    to_number_strict: *const fn (ctx: *anyopaque, val_bits: u64, out_num: *f64) callconv(.c) c_int,
    to_display_string_js: *const fn (ctx: *anyopaque, val_bits: u64, out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int,
    number_to_string: *const fn (ctx: *anyopaque, val_bits: u64, out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int,
    free_bytes: *const fn (ctx: *anyopaque, ptr: ?[*]u8, len: usize) callconv(.c) void,

    // Value/object creation & GC adoption.
    gc_new_string: *const fn (ctx: *anyopaque, ptr: [*]const u8, len: usize, out_bits: *u64) callconv(.c) c_int,
    ordinary_object: *const fn (ctx: *anyopaque, out_bits: *u64) callconv(.c) c_int,
    gc_new_raw_json_object: *const fn (ctx: *anyopaque, ptr: [*]const u8, len: usize, out_bits: *u64) callconv(.c) c_int,
    is_raw_json_object: *const fn (ctx: *anyopaque, val_bits: u64) callconv(.c) bool,
    get_primitive_wrapper: *const fn (ctx: *anyopaque, val_bits: u64, out_boxed_bits: *u64) callconv(.c) bool,
    gc_adopt_tree: *const fn (ctx: *anyopaque, val_bits: u64) callconv(.c) c_int,

    // Value predicates & identity.
    is_object_like: *const fn (val_bits: u64) callconv(.c) bool,
    is_callable: *const fn (val_bits: u64) callconv(.c) bool,
    heap_box_address: *const fn (val_bits: u64) callconv(.c) usize,

    // Error throwing (kind: 0 = type_error, 1 = syntax_error).
    throw_error: *const fn (ctx: *anyopaque, kind: u8, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) c_int,
};

pub const HostError = error{
    JsThrow,
    OutOfMemory,
};

fn checkStatus(rc: c_int) HostError!void {
    return switch (rc) {
        0 => {},
        -3 => error.OutOfMemory,
        else => error.JsThrow,
    };
}

pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const JsonHostVTable,

    pub fn gcAllocator(self: Host) Allocator {
        active_vtable = self.vtable;
        return .{
            .ptr = self.ctx,
            .vtable = &host_alloc_vtable,
        };
    }

    pub fn getProperty(self: Host, obj: JSValue, key: []const u8) HostError!JSValue {
        var bits: u64 = 0;
        try checkStatus(self.vtable.get_property(self.ctx, obj.bits, key.ptr, key.len, &bits));
        return .{ .bits = bits };
    }

    pub fn callValue(self: Host, fn_val: JSValue, this_val: JSValue, args: []const JSValue, name: []const u8) HostError!JSValue {
        var arg_bits_buf: [4]u64 = undefined;
        std.debug.assert(args.len <= arg_bits_buf.len);
        for (args, 0..) |a, idx| arg_bits_buf[idx] = a.bits;
        var out_bits: u64 = 0;
        try checkStatus(self.vtable.call_value(
            self.ctx,
            fn_val.bits,
            this_val.bits,
            &arg_bits_buf,
            args.len,
            name.ptr,
            name.len,
            &out_bits,
        ));
        return .{ .bits = out_bits };
    }

    pub fn createDataProperty(self: Host, obj: JSValue, key: []const u8, val: JSValue) HostError!bool {
        var ok: bool = false;
        try checkStatus(self.vtable.create_data_property(self.ctx, obj.bits, key.ptr, key.len, val.bits, &ok));
        return ok;
    }

    pub fn deleteProperty(self: Host, obj: JSValue, key: []const u8) HostError!void {
        try checkStatus(self.vtable.delete_property(self.ctx, obj.bits, key.ptr, key.len));
    }

    pub const KeysHandle = struct {
        host: Host,
        ptr: ?[*]JsonSlice,
        len: usize,

        pub fn slice(self: KeysHandle) []const JsonSlice {
            return if (self.ptr) |p| p[0..self.len] else &.{};
        }

        pub fn deinit(self: KeysHandle) void {
            self.host.vtable.free_keys(self.host.ctx, self.ptr, self.len);
        }
    };

    pub fn ownEnumerableKeys(self: Host, obj: JSValue) HostError!KeysHandle {
        var ptr: ?[*]JsonSlice = null;
        var len: usize = 0;
        try checkStatus(self.vtable.own_enumerable_keys(self.ctx, obj.bits, &ptr, &len));
        return .{ .host = self, .ptr = ptr, .len = len };
    }

    pub fn toLength(self: Host, val: JSValue) HostError!usize {
        var out_len: usize = 0;
        try checkStatus(self.vtable.to_length(self.ctx, val.bits, &out_len));
        return out_len;
    }

    pub fn toNumberStrict(self: Host, val: JSValue) HostError!f64 {
        var out_num: f64 = 0;
        try checkStatus(self.vtable.to_number_strict(self.ctx, val.bits, &out_num));
        return out_num;
    }

    pub const BytesHandle = struct {
        host: Host,
        ptr: ?[*]u8,
        len: usize,

        pub fn slice(self: BytesHandle) []const u8 {
            return if (self.ptr) |p| p[0..self.len] else "";
        }

        pub fn deinit(self: BytesHandle) void {
            self.host.vtable.free_bytes(self.host.ctx, self.ptr, self.len);
        }
    };

    pub fn toDisplayStringJS(self: Host, val: JSValue) HostError!BytesHandle {
        var ptr: ?[*]u8 = null;
        var len: usize = 0;
        try checkStatus(self.vtable.to_display_string_js(self.ctx, val.bits, &ptr, &len));
        return .{ .host = self, .ptr = ptr, .len = len };
    }

    pub fn numberToString(self: Host, val: JSValue) HostError!BytesHandle {
        var ptr: ?[*]u8 = null;
        var len: usize = 0;
        try checkStatus(self.vtable.number_to_string(self.ctx, val.bits, &ptr, &len));
        return .{ .host = self, .ptr = ptr, .len = len };
    }

    pub fn gcNewString(self: Host, s: []const u8) HostError!JSValue {
        var bits: u64 = 0;
        try checkStatus(self.vtable.gc_new_string(self.ctx, s.ptr, s.len, &bits));
        return .{ .bits = bits };
    }

    pub fn ordinaryObject(self: Host) HostError!JSValue {
        var bits: u64 = 0;
        try checkStatus(self.vtable.ordinary_object(self.ctx, &bits));
        return .{ .bits = bits };
    }

    pub fn gcNewRawJsonObject(self: Host, raw: []const u8) HostError!JSValue {
        var bits: u64 = 0;
        try checkStatus(self.vtable.gc_new_raw_json_object(self.ctx, raw.ptr, raw.len, &bits));
        return .{ .bits = bits };
    }

    pub fn isRawJsonObject(self: Host, val: JSValue) bool {
        return self.vtable.is_raw_json_object(self.ctx, val.bits);
    }

    pub fn getPrimitiveWrapper(self: Host, val: JSValue) ?JSValue {
        var bits: u64 = 0;
        if (self.vtable.get_primitive_wrapper(self.ctx, val.bits, &bits)) {
            return .{ .bits = bits };
        }
        return null;
    }

    pub fn gcAdoptTree(self: Host, val: JSValue) HostError!void {
        try checkStatus(self.vtable.gc_adopt_tree(self.ctx, val.bits));
    }

    pub fn isObjectLike(self: Host, val: JSValue) bool {
        return self.vtable.is_object_like(val.bits);
    }

    pub fn isCallable(self: Host, val: JSValue) bool {
        return self.vtable.is_callable(val.bits);
    }

    pub fn heapBoxAddress(self: Host, val: JSValue) usize {
        return self.vtable.heap_box_address(val.bits);
    }

    pub fn throwTypeError(self: Host, msg: []const u8) HostError {
        const rc = self.vtable.throw_error(self.ctx, 0, msg.ptr, msg.len);
        return if (rc == -3) error.OutOfMemory else error.JsThrow;
    }

    pub fn throwSyntaxError(self: Host, msg: []const u8) HostError {
        const rc = self.vtable.throw_error(self.ctx, 1, msg.ptr, msg.len);
        return if (rc == -3) error.OutOfMemory else error.JsThrow;
    }
};

var active_vtable: ?*const JsonHostVTable = null;

fn hostAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const vt = active_vtable orelse return null;
    return vt.alloc_raw(ctx, len, @backingInt(alignment));
}

fn hostResize(ctx: *anyopaque, buf: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    const vt = active_vtable orelse return false;
    return vt.resize_raw(ctx, buf.ptr, buf.len, @backingInt(alignment), new_len);
}

fn hostRemap(ctx: *anyopaque, buf: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    const vt = active_vtable orelse return null;
    return vt.remap_raw(ctx, buf.ptr, buf.len, @backingInt(alignment), new_len);
}

fn hostFree(ctx: *anyopaque, buf: []u8, alignment: Alignment, _: usize) void {
    const vt = active_vtable orelse return;
    vt.free_raw(ctx, buf.ptr, buf.len, @backingInt(alignment));
}

const host_alloc_vtable: Allocator.VTable = .{
    .alloc = hostAlloc,
    .resize = hostResize,
    .remap = hostRemap,
    .free = hostFree,
};
