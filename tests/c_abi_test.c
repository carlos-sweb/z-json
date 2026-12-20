#include "zjson.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            abort();                                                              \
        }                                                                         \
    } while (0)

static void expect_str(zjson_str_t s, const char *expected) {
    size_t elen = strlen(expected);
    CHECK(s.len == elen);
    if (elen > 0) {
        CHECK(s.ptr != NULL);
        CHECK(memcmp(s.ptr, expected, elen) == 0);
    }
}

int main(void) {
    /* Version & ABI checks */
    CHECK(zjson_abi_version() == 1);
    CHECK(strcmp(zjson_version(), "1.0.1") == 0);

    /* Validation checks */
    const char *valid_json = "{\"name\":\"z-json\",\"nums\":[1,-2,3.5,18446744073709551615],\"ok\":true,\"no\":false,\"nil\":null}";
    CHECK(zjson_validate(valid_json, strlen(valid_json), true) == 0);
    CHECK(zjson_validate("[1,]", 4, true) != 0);
    CHECK(zjson_validate("\"\\uD800\"", 8, true) != 0);
    CHECK(zjson_validate("\"\\uD800\"", 8, false) == 0);
    CHECK(zjson_validate(NULL, 5, true) != 0);

    /* Parse + O(1) tape navigation */
    ZJsonDocument *doc = zjson_parse(valid_json, strlen(valid_json));
    CHECK(doc != NULL);

    size_t root = zjson_doc_root(doc);
    CHECK(root == 0);
    CHECK(zjson_doc_node_count(doc) > 0);
    CHECK(zjson_node_tag(doc, root) == ZJSON_TAG_OBJECT);
    CHECK(zjson_node_len(doc, root) == 5);

    /* Object lookup */
    size_t name_idx = zjson_object_get(doc, root, "name", 4);
    CHECK(name_idx != ZJSON_INVALID_INDEX);
    CHECK(zjson_node_tag(doc, name_idx) == ZJSON_TAG_STRING);
    expect_str(zjson_node_str(doc, name_idx), "z-json");

    size_t ok_idx = zjson_object_get(doc, root, "ok", 2);
    CHECK(zjson_node_tag(doc, ok_idx) == ZJSON_TAG_BOOL_TRUE);
    CHECK(zjson_node_bool(doc, ok_idx) == true);

    size_t no_idx = zjson_object_get(doc, root, "no", 2);
    CHECK(zjson_node_tag(doc, no_idx) == ZJSON_TAG_BOOL_FALSE);
    CHECK(zjson_node_bool(doc, no_idx) == false);

    size_t nil_idx = zjson_object_get(doc, root, "nil", 3);
    CHECK(zjson_node_tag(doc, nil_idx) == ZJSON_TAG_NULL);

    /* O(1) object iteration */
    size_t seen_keys = 0;
    for (size_t k = zjson_object_first(doc, root);
         k != ZJSON_INVALID_INDEX;
         k = zjson_object_next(doc, root, k)) {
        zjson_str_t ks = zjson_object_key(doc, k);
        size_t v = zjson_object_val(doc, k);
        CHECK(ks.len > 0);
        CHECK(v != ZJSON_INVALID_INDEX);
        seen_keys++;
    }
    CHECK(seen_keys == 5);

    /* O(1) array iteration + indexed access */
    size_t nums_idx = zjson_object_get(doc, root, "nums", 4);
    CHECK(zjson_node_tag(doc, nums_idx) == ZJSON_TAG_ARRAY);
    CHECK(zjson_node_len(doc, nums_idx) == 4);

    size_t e0 = zjson_array_first(doc, nums_idx);
    CHECK(zjson_node_i64(doc, e0) == 1);
    size_t e1 = zjson_array_next(doc, nums_idx, e0);
    CHECK(zjson_node_i64(doc, e1) == -2);
    size_t e2 = zjson_array_next(doc, nums_idx, e1);
    CHECK(fabs(zjson_node_f64(doc, e2) - 3.5) < 1e-12);
    size_t e3 = zjson_array_next(doc, nums_idx, e2);
    CHECK(zjson_node_u64(doc, e3) == UINT64_MAX);
    CHECK(zjson_array_next(doc, nums_idx, e3) == ZJSON_INVALID_INDEX);
    CHECK(zjson_array_at(doc, nums_idx, 1) == e1);
    CHECK(zjson_array_at(doc, nums_idx, 99) == ZJSON_INVALID_INDEX);

    /* Compact stringify */
    zjson_str_t compact = zjson_stringify(doc, 0);
    expect_str(compact, valid_json);
    zjson_string_free(compact);

    /* Pretty stringify */
    zjson_str_t pretty = zjson_stringify(doc, 2);
    CHECK(pretty.len > compact.len);
    CHECK(zjson_validate(pretty.ptr, pretty.len, true) == 0);
    zjson_string_free(pretty);

    /* Defensive NULL / out-of-bounds / INVALID_INDEX overflow checks */
    CHECK(zjson_doc_root(NULL) == ZJSON_INVALID_INDEX);
    CHECK(zjson_node_len(NULL, 0) == 0);
    CHECK(zjson_object_get(doc, root, "missing", 7) == ZJSON_INVALID_INDEX);
    CHECK(zjson_parse(NULL, 10) == NULL);

    CHECK(zjson_object_val(doc, ZJSON_INVALID_INDEX) == ZJSON_INVALID_INDEX);
    CHECK(zjson_object_next(doc, root, ZJSON_INVALID_INDEX) == ZJSON_INVALID_INDEX);
    CHECK(zjson_object_val(doc, zjson_doc_node_count(doc) - 1) == ZJSON_INVALID_INDEX);
    CHECK(zjson_node_tag(doc, ZJSON_INVALID_INDEX) == ZJSON_TAG_INVALID);
    CHECK(zjson_node_tag(NULL, 0) == ZJSON_TAG_INVALID);

    zjson_str_t bad_str = zjson_stringify(NULL, 0);
    CHECK(bad_str.ptr == NULL && bad_str.len == 0);
    zjson_string_free(bad_str);

    zjson_free(doc);
    zjson_free(NULL);

    printf("zjson C-ABI v1 test passed!\n");
    return 0;
}
