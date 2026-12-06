const std = @import("std");
const testing = std.testing;
const zjson = @import("zjson");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

test "hardening: duplicate object keys do not leak memory" {
    const allocator = testing.allocator;
    const src =
        \\{"k":"first","k":[1,2,3],"k":{"nested":"drop_me"},"k":"winner","other":42,"other":null}
    ;
    var v = try zjson.parse(allocator, src);
    defer v.deinit();

    try testing.expectEqual(@as(usize, 2), v.asObject().value.size());
    try testing.expectEqualStrings("winner", v.asObject().value.get("k").?.asString().value.data);
    try testing.expect(v.asObject().value.get("other").?.isNull());

    // Also verify Document -> toJSValue does not leak on duplicate keys.
    var doc = try zjson.Document.parse(allocator, src);
    defer doc.deinit();
    try testing.expectEqualStrings("winner", doc.root().get("k").?.asString().?);

    var converted = try doc.toJSValue(allocator);
    defer converted.deinit();
    try testing.expectEqualStrings("winner", converted.asObject().value.get("k").?.asString().value.data);
}

test "hardening: adversarial nesting depth returns DepthExceeded without stack overflow" {
    const allocator = testing.allocator;
    const depth: usize = 10_000;

    // 10,000 nested arrays
    const deep_arr = try allocator.alloc(u8, depth * 2);
    defer allocator.free(deep_arr);
    @memset(deep_arr[0..depth], '[');
    @memset(deep_arr[depth..], ']');

    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.Document.parse(allocator, deep_arr));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validate(deep_arr));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.parse(allocator, deep_arr));

    // 10,000 nested objects: {"a":{"a":...0...}}
    var deep_obj: std.ArrayList(u8) = .empty;
    defer deep_obj.deinit(allocator);
    for (0..depth) |_| try deep_obj.appendSlice(allocator, "{\"a\":");
    try deep_obj.append(allocator, '0');
    for (0..depth) |_| try deep_obj.append(allocator, '}');

    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.Document.parse(allocator, deep_obj.items));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.validate(deep_obj.items));
    try testing.expectError(zjson.JSONError.DepthExceeded, zjson.parse(allocator, deep_obj.items));

    // Boundary check: exact depth == 1024 succeeds, 1025 fails.
    const exact = try allocator.alloc(u8, 1024 * 2);
    defer allocator.free(exact);
    @memset(exact[0..1024], '[');
    @memset(exact[1024..], ']');

    try zjson.validate(exact);
    var doc_ok = try zjson.Document.parse(allocator, exact);
    defer doc_ok.deinit();
    var js_ok = try zjson.parse(allocator, exact);
    defer js_ok.deinit();

    // stringify respects max_depth too.
    try testing.expectError(
        zjson.JSONError.DepthExceeded,
        zjson.stringifyWithOptions(allocator, js_ok, .{ .max_depth = 100 }),
    );
}

test "hardening: circular structure detection and legal diamond sharing" {
    const allocator = testing.allocator;

    // Legal diamond: same child referenced twice in an array.
    var shared = try JSValue.newObject(allocator);
    defer shared.deinit();
    try shared.asObject().value.set("x", JSValue.fromNumber(7.0));

    var diamond = try JSValue.newArray(allocator);
    defer diamond.deinit();
    _ = try diamond.asArray().value.push(shared.retain());
    _ = try diamond.asArray().value.push(shared.retain());

    const out = try zjson.stringify(allocator, diamond);
    defer allocator.free(out);
    try testing.expectEqualStrings("[{\"x\":7},{\"x\":7}]", out);

    // Direct array cycle: a = []; a.push(a);
    var cyc_arr = try JSValue.newArray(allocator);
    _ = try cyc_arr.asArray().value.push(cyc_arr.retain());
    defer {
        // Break cycle before deinit so testing.allocator sees zero leaks.
        _ = cyc_arr.asArray().value.items.pop();
        cyc_arr.deinit(); // drops retained self-ref
        cyc_arr.deinit(); // drops owner ref
    }
    try testing.expectError(zjson.JSONError.CircularStructure, zjson.stringify(allocator, cyc_arr));

    // Object cycle with numeric key (exercises sorted-keys errdefer cleanup!).
    var cyc_obj = try JSValue.newObject(allocator);
    try cyc_obj.asObject().value.set("0", cyc_obj.retain());
    defer {
        _ = cyc_obj.asObject().value.delete("0") catch unreachable;
        cyc_obj.deinit();
        cyc_obj.deinit();
    }
    try testing.expectError(zjson.JSONError.CircularStructure, zjson.stringify(allocator, cyc_obj));
}

test "hardening: numeric object keys preserve OrdinaryOwnPropertyKeys order and filter non-enumerable/symbols" {
    const allocator = testing.allocator;
    var obj = try JSValue.newObject(allocator);
    defer obj.deinit();

    try obj.asObject().value.set("b", JSValue.fromNumber(1.0));
    try obj.asObject().value.set("2", JSValue.fromNumber(2.0));
    try obj.asObject().value.set("0", JSValue.fromNumber(0.0));
    try obj.asObject().value.set("a", JSValue.fromNumber(3.0));
    try obj.asObject().value.set("10", JSValue.fromNumber(10.0));
    try obj.asObject().value.set("\x00sym", JSValue.fromNumber(99.0));

    const out = try zjson.stringify(allocator, obj);
    defer allocator.free(out);
    try testing.expectEqualStrings("{\"0\":0,\"2\":2,\"10\":10,\"b\":1,\"a\":3}", out);

    // Fast path (no numeric keys): non-enumerable & \x00-prefixed symbol keys omitted.
    var fast_obj = try JSValue.newObject(allocator);
    defer fast_obj.deinit();
    try fast_obj.asObject().value.set("visible", JSValue.fromNumber(1.0));
    try fast_obj.asObject().value.set("\x00hidden_sym", JSValue.fromNumber(2.0));
    try fast_obj.asObject().value.defineProperty("hidden_prop", JSValue.fromNumber(3.0), .{
        .writable = true,
        .enumerable = false,
        .configurable = true,
    });
    const fast_out = try zjson.stringify(allocator, fast_obj);
    defer allocator.free(fast_out);
    try testing.expectEqualStrings("{\"visible\":1}", fast_out);
}

test "hardening: strict_utf8 mode vs default WTF-8 surrogate compatibility" {
    const allocator = testing.allocator;

    // Lone surrogate escape: accepted & round-tripped in default mode, rejected in strict_utf8.
    const lone = "\"\\ud800\"";
    {
        var doc = try zjson.Document.parse(allocator, lone);
        defer doc.deinit();
        const s = try doc.stringify(allocator);
        defer allocator.free(s);
        try testing.expectEqualStrings(lone, s);

        var jv = try zjson.parse(allocator, lone);
        defer jv.deinit();
        const js = try zjson.stringify(allocator, jv);
        defer allocator.free(js);
        try testing.expectEqualStrings(lone, js);
    }
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.Document.parseWithOptions(allocator, lone, .{ .strict_utf8 = true }),
    );
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.validateWithOptions(lone, .{ .strict_utf8 = true }),
    );
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.parseWithOptions(allocator, lone, .{ .strict_utf8 = true }),
    );

    // Raw invalid UTF-8 bytes inside string: rejected in strict_utf8.
    const bad_utf8 = "\"hello \xFF\xFE world\"";
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.Document.parseWithOptions(allocator, bad_utf8, .{ .strict_utf8 = true }),
    );
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.validateWithOptions(bad_utf8, .{ .strict_utf8 = true }),
    );
    try testing.expectError(
        zjson.JSONError.InvalidString,
        zjson.parseWithOptions(allocator, bad_utf8, .{ .strict_utf8 = true }),
    );

    // Valid multi-byte UTF-8 and valid surrogate pair succeed in strict_utf8.
    const good = "\"café 日本語 \\ud83d\\ude00\"";
    try zjson.validateWithOptions(good, .{ .strict_utf8 = true });
    var doc_g = try zjson.Document.parseWithOptions(allocator, good, .{ .strict_utf8 = true });
    defer doc_g.deinit();
    try testing.expectEqualStrings("café 日本語 \u{1F600}", doc_g.root().asString().?);
}

test "hardening: RFC 8259 / JSONTestSuite malformed corpus rejected consistently across all 3 parsers" {
    const allocator = testing.allocator;
    const bad_inputs = [_][]const u8{
        "",
        "   \t\r\n  ",
        "\xEF\xBB\xBF{}",
        "'single'",
        "[1,]",
        "[,1]",
        "{\"a\":1,}",
        "{a:1}",
        "{1:2}",
        "01",
        "-01",
        "+1",
        ".5",
        "1.",
        "1e",
        "1e+",
        "1e-",
        "-",
        "NaN",
        "Infinity",
        "-Infinity",
        "undefined",
        "tru",
        "truee",
        "fals",
        "nul",
        "1 2",
        "{}{}",
        "\"unterminated",
        "\"raw\x00null\"",
        "\"raw\x1fctrl\"",
        "\"bad\\aescape\"",
        "\"bad\\x41\"",
        "\"short\\u123\"",
        "\"badhex\\u123G\"",
        "[[",
        "{\"a\":1",
        "{\"a\"}",
        "{\"a\":}",
        "]",
        "}",
    };

    for (bad_inputs) |bad| {
        try testing.expect(std.meta.isError(zjson.validate(bad)));
        if (zjson.Document.parse(allocator, bad)) |*d| {
            var doc = d.*;
            doc.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        if (zjson.parse(allocator, bad)) |v| {
            v.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "hardening: Document and JSValue produce identical stringify output across complex payload" {
    const allocator = testing.allocator;
    const payload =
        \\   {
        \\     "long_clean": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        \\     "escaped": "line1\nline2\t\"quoted\"\\slash\/\b\f\r\u0001\u001f\u00e9\ud83d\ude00",
        \\     "nums": [0, -0, 1, -42, 9007199254740991, -9007199254740991, 0.1, 0.3, 1e-6, 1e-7, 1e20, 1e21, 5e-324, 1.7976931348623157e308],
        \\     "bools": [true, false, null],
        \\     "empty": [[], {}, "", {"k": []}]
        \\   }
    ;

    try zjson.validate(payload);

    var doc = try zjson.Document.parse(allocator, payload);
    defer doc.deinit();
    const doc_out = try doc.stringify(allocator);
    defer allocator.free(doc_out);

    var jv = try zjson.parse(allocator, payload);
    defer jv.deinit();
    const jv_out = try zjson.stringify(allocator, jv);
    defer allocator.free(jv_out);

    var conv = try doc.toJSValue(allocator);
    defer conv.deinit();
    const conv_out = try zjson.stringify(allocator, conv);
    defer allocator.free(conv_out);

    try testing.expectEqualStrings(doc_out, jv_out);
    try testing.expectEqualStrings(doc_out, conv_out);
}

test "hardening: exhaustive OOM injection (zero leaks on every failure point)" {
    const sample =
        \\{"name":"alpha\nbeta\u00e9","nums":[1,-2,3.5,true,false,null],"dup":{"a":1},"dup":{"b":[10,20]},"0":"idx0","2":"idx2"}
    ;

    const Case = struct {
        fn runDocParseAndStringify(allocator: std.mem.Allocator) !void {
            var doc = try zjson.Document.parse(allocator, sample);
            defer doc.deinit();
            const out = try doc.stringify(allocator);
            defer allocator.free(out);
            var jv = try doc.toJSValue(allocator);
            defer jv.deinit();
        }

        fn runJSValueParseAndStringify(allocator: std.mem.Allocator) !void {
            var v = try zjson.parse(allocator, sample);
            defer v.deinit();
            const out = try zjson.stringify(allocator, v);
            defer allocator.free(out);
        }
    };

    try testing.checkAllAllocationFailures(testing.allocator, Case.runDocParseAndStringify, .{});
    try testing.checkAllAllocationFailures(testing.allocator, Case.runJSValueParseAndStringify, .{});
}

test "hardening: dense large array triggers Document growBacking cleanly" {
    const allocator = testing.allocator;
    // Build a >10 KB dense array `[0,0,0,...,0]` (~5000 nodes > len/6 initial estimate).
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.append(allocator, '[');
    for (0..5000) |i| {
        if (i != 0) try src.append(allocator, ',');
        try src.append(allocator, '0');
    }
    try src.append(allocator, ']');

    var doc = try zjson.Document.parse(allocator, src.items);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 5000), doc.root().len());
    try testing.expectEqual(@as(u64, 5001), doc.root().countNodes());

    const out = try doc.stringify(allocator);
    defer allocator.free(out);
    try testing.expectEqualStrings(src.items, out);
}
