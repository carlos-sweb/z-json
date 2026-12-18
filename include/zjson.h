#ifndef ZJSON_H
#define ZJSON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZJsonDocument ZJsonDocument;

typedef struct {
    const char *ptr;
    size_t len;
} zjson_str_t;

typedef enum {
    ZJSON_TAG_NULL       = 0,
    ZJSON_TAG_BOOL_FALSE = 1,
    ZJSON_TAG_BOOL_TRUE  = 2,
    ZJSON_TAG_INT        = 3,
    ZJSON_TAG_UINT       = 4,
    ZJSON_TAG_FLOAT      = 5,
    ZJSON_TAG_STRING     = 6,
    ZJSON_TAG_ARRAY      = 7,
    ZJSON_TAG_OBJECT     = 8
} zjson_tag_t;

#define ZJSON_INVALID_INDEX ((size_t)-1)

uint32_t zjson_abi_version(void);
const char *zjson_version(void);

/* Zero-heap RFC 8259 syntax validation (returns 0 on valid, non-zero on error). */
int zjson_validate(const char *input, size_t input_len, bool strict_utf8);

/* Single-allocation flat-arena parser (returns NULL on syntax/OOM error). */
ZJsonDocument *zjson_parse(const char *input, size_t input_len);
ZJsonDocument *zjson_parse_opts(const char *input, size_t input_len,
                                uint32_t max_depth, bool strict_utf8);
void zjson_free(ZJsonDocument *doc);

/* Serialization (indent_spaces == 0: compact SIMD fast-path; > 0: pretty-print). */
zjson_str_t zjson_stringify(const ZJsonDocument *doc, size_t indent_spaces);
void zjson_string_free(zjson_str_t s);

/* O(1) flat-arena tape inspection. */
size_t zjson_doc_root(const ZJsonDocument *doc);
size_t zjson_doc_node_count(const ZJsonDocument *doc);

zjson_tag_t zjson_node_tag(const ZJsonDocument *doc, size_t idx);
bool zjson_node_bool(const ZJsonDocument *doc, size_t idx);
int64_t zjson_node_i64(const ZJsonDocument *doc, size_t idx);
uint64_t zjson_node_u64(const ZJsonDocument *doc, size_t idx);
double zjson_node_f64(const ZJsonDocument *doc, size_t idx);
zjson_str_t zjson_node_str(const ZJsonDocument *doc, size_t idx);
size_t zjson_node_len(const ZJsonDocument *doc, size_t idx);

/* O(1) array iteration and indexed access. */
size_t zjson_array_first(const ZJsonDocument *doc, size_t arr_idx);
size_t zjson_array_next(const ZJsonDocument *doc, size_t arr_idx, size_t elem_idx);
size_t zjson_array_at(const ZJsonDocument *doc, size_t arr_idx, size_t index);

/* O(1) object iteration and key lookup. */
size_t zjson_object_first(const ZJsonDocument *doc, size_t obj_idx);
size_t zjson_object_next(const ZJsonDocument *doc, size_t obj_idx, size_t key_idx);
zjson_str_t zjson_object_key(const ZJsonDocument *doc, size_t key_idx);
size_t zjson_object_val(const ZJsonDocument *doc, size_t key_idx);
size_t zjson_object_get(const ZJsonDocument *doc, size_t obj_idx,
                        const char *key, size_t key_len);

#ifdef __cplusplus
}
#endif

#endif /* ZJSON_H */
