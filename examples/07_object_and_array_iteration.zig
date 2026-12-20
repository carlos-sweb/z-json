//! Example 07: Dynamic object and array iteration with O(1) subtree jumps and node counting.

const std = @import("std");
const zjson = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const catalog =
        \\{
        \\  "currency": "USD",
        \\  "products": [
        \\    {"sku": "KB-01", "price": 79.99, "stock": 14},
        \\    {"sku": "MS-02", "price": 39.50, "stock": 0},
        \\    {"sku": "MN-03", "price": 249.00, "stock": 5}
        \\  ],
        \\  "warehouse": {"region": "us-east", "active": true}
        \\}
    ;

    var doc = try zjson.parse(allocator, catalog);
    defer doc.deinit();

    const root = doc.root();
    std.debug.print("[07] top-level keys={d} total_value_nodes={d}\n", .{ root.len(), root.countNodes() });

    // Iterate top-level object entries dynamically
    var obj_it = root.objectIterator();
    while (obj_it.next()) |entry| {
        std.debug.print("[07] key=\"{s}\" tag={s} len={d}\n", .{
            entry.key,
            @tagName(entry.value.tag()),
            entry.value.len(),
        });
    }

    // Iterate array of products and compute inventory value
    var inventory_value: f64 = 0.0;
    var prod_it = root.get("products").?.arrayIterator();
    while (prod_it.next()) |prod| {
        const price = prod.get("price").?.asFloat().?;
        const stock: f64 = @floatFromInt(prod.get("stock").?.asInt().?);
        inventory_value += price * stock;
    }

    std.debug.print("[07] total inventory value: ${d:.2}\n", .{inventory_value});
}
