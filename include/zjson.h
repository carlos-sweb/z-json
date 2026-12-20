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

/* Error codes returned by zjson_validate(). */
typedef enum {
    ZJSON_ERR_INVALID_ARG      = -1,
    ZJSON_OK                   = 0,
    ZJSON_ERR_UNEXPECTED_TOKEN = 1,
    ZJSON_ERR_UNEXPECTED_END   = 2,
    ZJSON_ERR_INVALID_NUMBER   = 3,
    ZJSON_ERR_INVALID_STRING   = 4,
    ZJSON_ERR_TRAILING_DATA    = 5,
    ZJSON_ERR_DEPTH_EXCEEDED   = 6,
    ZJSON_ERR_OUT_OF_MEMORY    = 7
} zjson_status_t;

#define ZJSON_INVALID_INDEX ((size_t)-1)
#define ZJSON_TAG_INVALID   ((uint32_t)0xFFFFFFFFu)

uint32_t zjson_abi_version(void);
const char *zjson_version(void);

/* Zero-heap RFC 8259 syntax validation (depth ceiling: 1024).
 * Returns ZJSON_OK (0) on valid JSON, or a non-zero zjson_status_t code. */
int zjson_validate(const char *input, size_t input_len, bool strict_utf8);

/* Single-allocation flat-arena parser (returns NULL on syntax or OOM error).
 * In zjson_parse_opts(), max_depth == 0 uses the default limit (1024). */
ZJsonDocument *zjson_parse(const char *input, size_t input_len);
ZJsonDocument *zjson_parse_opts(const char *input, size_t input_len,
                                uint32_t max_depth, bool strict_utf8);
void zjson_free(ZJsonDocument *doc);

/* Serialization (indent_spaces == 0: compact SIMD fast-path; > 0: pretty-print, clamped to 16).
 * Returns {NULL, 0} if doc is NULL or allocation fails.
 * Caller owns the returned buffer and MUST release it with zjson_string_free(). */
zjson_str_t zjson_stringify(const ZJsonDocument *doc, size_t indent_spaces);
void zjson_string_free(zjson_str_t s);

/* O(1) flat-arena tape inspection. */
size_t zjson_doc_root(const ZJsonDocument *doc);
size_t zjson_doc_node_count(const ZJsonDocument *doc);

/* Returns one of zjson_tag_t, or ZJSON_TAG_INVALID if doc is NULL or idx is out of bounds. */
uint32_t zjson_node_tag(const ZJsonDocument *doc, size_t idx);
bool zjson_node_bool(const ZJsonDocument *doc, size_t idx);
int64_t zjson_node_i64(const ZJsonDocument *doc, size_t idx);
uint64_t zjson_node_u64(const ZJsonDocument *doc, size_t idx);
double zjson_node_f64(const ZJsonDocument *doc, size_t idx);
/* Returns a BORROWED view into doc (valid until zjson_free(doc); do NOT call zjson_string_free). */
zjson_str_t zjson_node_str(const ZJsonDocument *doc, size_t idx);
size_t zjson_node_len(const ZJsonDocument *doc, size_t idx);

/* O(1) array iteration and indexed access. */
size_t zjson_array_first(const ZJsonDocument *doc, size_t arr_idx);
size_t zjson_array_next(const ZJsonDocument *doc, size_t arr_idx, size_t elem_idx);
size_t zjson_array_at(const ZJsonDocument *doc, size_t arr_idx, size_t index);

/* O(1) object iteration and key lookup. */
size_t zjson_object_first(const ZJsonDocument *doc, size_t obj_idx);
size_t zjson_object_next(const ZJsonDocument *doc, size_t obj_idx, size_t key_idx);
/* Returns a BORROWED key view into doc (valid until zjson_free(doc)). */
zjson_str_t zjson_object_key(const ZJsonDocument *doc, size_t key_idx);
size_t zjson_object_val(const ZJsonDocument *doc, size_t key_idx);
size_t zjson_object_get(const ZJsonDocument *doc, size_t obj_idx,
                        const char *key, size_t key_len);

#ifdef __cplusplus
}
#endif

#endif /* ZJSON_H */
