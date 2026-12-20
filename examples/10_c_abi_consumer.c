/* Example 10: Real-world C11 consumer of libzjson.a + include/zjson.h.
 * Validates and parses an order payload, sums line items via O(1) iterators,
 * checks defensive error sentinels, and pretty-prints the document. */

#include "zjson.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
    const char *order_json =
        "{"
        "\"order_id\":\"ORD-2026-0091\","
        "\"customer\":\"Grace Hopper\","
        "\"items\":["
        "{\"sku\":\"CPU-1\",\"qty\":2,\"unit_price\":299.50},"
        "{\"sku\":\"RAM-32\",\"qty\":4,\"unit_price\":64.25}"
        "]"
        "}";

    int status = zjson_validate(order_json, strlen(order_json), true);
    if (status != ZJSON_OK) {
        fprintf(stderr, "invalid JSON (status=%d)\n", status);
        return 1;
    }

    ZJsonDocument *doc = zjson_parse(order_json, strlen(order_json));
    if (!doc) {
        fprintf(stderr, "parse failed\n");
        return 1;
    }

    size_t root = zjson_doc_root(doc);
    zjson_str_t order_id = zjson_node_str(doc, zjson_object_get(doc, root, "order_id", 8));
    zjson_str_t customer = zjson_node_str(doc, zjson_object_get(doc, root, "customer", 8));

    size_t items_idx = zjson_object_get(doc, root, "items", 5);
    double total = 0.0;
    if (zjson_node_tag(doc, items_idx) == ZJSON_TAG_ARRAY) {
        for (size_t item = zjson_array_first(doc, items_idx);
             item != ZJSON_INVALID_INDEX;
             item = zjson_array_next(doc, items_idx, item)) {
            int64_t qty = zjson_node_i64(doc, zjson_object_get(doc, item, "qty", 3));
            double price = zjson_node_f64(doc, zjson_object_get(doc, item, "unit_price", 10));
            total += (double)qty * price;
        }
    }

    /* Missing key cleanly returns ZJSON_INVALID_INDEX and ZJSON_TAG_INVALID */
    size_t missing = zjson_object_get(doc, root, "coupon", 6);
    bool has_coupon = (zjson_node_tag(doc, missing) != ZJSON_TAG_INVALID);

    printf("[10] C11 libzjson v%s | order=%.*s customer=%.*s total=$%.2f coupon=%s\n",
           zjson_version(),
           (int)order_id.len, order_id.ptr,
           (int)customer.len, customer.ptr,
           total,
           has_coupon ? "yes" : "no");

    zjson_str_t pretty = zjson_stringify(doc, 2);
    if (pretty.ptr != NULL) {
        printf("[10] pretty output (%zu bytes):\n%.*s\n",
               pretty.len, (int)pretty.len, pretty.ptr);
        zjson_string_free(pretty);
    }

    zjson_free(doc);
    return 0;
}
