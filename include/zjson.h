#ifndef ZJSON_H
#define ZJSON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const uint8_t *ptr;
    size_t len;
} ZJsonSlice;

struct ZJsonHostVTable;

typedef int (*ZJsonMethodFn)(
    void *ctx,
    const struct ZJsonHostVTable *vtable,
    uint64_t this_bits,
    const uint64_t *args_ptr,
    size_t args_len,
    uint64_t *out_bits
);

typedef struct ZJsonHostVTable {
    uint8_t *(*alloc_raw)(void *ctx, size_t len, uint8_t align_log2);
    bool (*resize_raw)(void *ctx, uint8_t *ptr, size_t len, uint8_t align_log2, size_t new_len);
    uint8_t *(*remap_raw)(void *ctx, uint8_t *ptr, size_t len, uint8_t align_log2, size_t new_len);
    void (*free_raw)(void *ctx, uint8_t *ptr, size_t len, uint8_t align_log2);

    int (*install_json_namespace)(
        void *ctx,
        ZJsonMethodFn stringify_cb,
        ZJsonMethodFn parse_cb,
        ZJsonMethodFn raw_json_cb,
        ZJsonMethodFn is_raw_json_cb
    );

    int (*get_property)(void *ctx, uint64_t obj_bits, const uint8_t *key_ptr, size_t key_len, uint64_t *out_bits);
    int (*call_value)(
        void *ctx,
        uint64_t fn_bits,
        uint64_t this_bits,
        const uint64_t *args_ptr,
        size_t args_len,
        const uint8_t *name_ptr,
        size_t name_len,
        uint64_t *out_bits
    );
    int (*create_data_property)(void *ctx, uint64_t obj_bits, const uint8_t *key_ptr, size_t key_len, uint64_t val_bits, bool *out_ok);
    int (*delete_property)(void *ctx, uint64_t obj_bits, const uint8_t *key_ptr, size_t key_len);

    int (*own_enumerable_keys)(void *ctx, uint64_t obj_bits, ZJsonSlice **out_ptr, size_t *out_len);
    void (*free_keys)(void *ctx, ZJsonSlice *ptr, size_t len);

    int (*to_length)(void *ctx, uint64_t val_bits, size_t *out_len);
    int (*to_number_strict)(void *ctx, uint64_t val_bits, double *out_num);
    int (*to_display_string_js)(void *ctx, uint64_t val_bits, uint8_t **out_ptr, size_t *out_len);
    int (*number_to_string)(void *ctx, uint64_t val_bits, uint8_t **out_ptr, size_t *out_len);
    void (*free_bytes)(void *ctx, uint8_t *ptr, size_t len);

    int (*gc_new_string)(void *ctx, const uint8_t *ptr, size_t len, uint64_t *out_bits);
    int (*ordinary_object)(void *ctx, uint64_t *out_bits);
    int (*gc_new_raw_json_object)(void *ctx, const uint8_t *ptr, size_t len, uint64_t *out_bits);
    bool (*is_raw_json_object)(void *ctx, uint64_t val_bits);
    bool (*get_primitive_wrapper)(void *ctx, uint64_t val_bits, uint64_t *out_boxed_bits);
    int (*gc_adopt_tree)(void *ctx, uint64_t val_bits);

    bool (*is_object_like)(uint64_t val_bits);
    bool (*is_callable)(uint64_t val_bits);
    size_t (*heap_box_address)(uint64_t val_bits);

    int (*throw_error)(void *ctx, uint8_t kind, const uint8_t *msg_ptr, size_t msg_len);
} ZJsonHostVTable;

int zrun_json_install(void *ctx, const ZJsonHostVTable *vtable);
int zrun_json_parse_module(void *ctx, const ZJsonHostVTable *vtable, const uint8_t *src_ptr, size_t src_len, uint64_t *out_bits);
int zjson_validate(const uint8_t *src_ptr, size_t src_len);

#ifdef __cplusplus
}
#endif

#endif /* ZJSON_H */
