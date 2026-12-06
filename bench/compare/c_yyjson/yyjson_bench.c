/* yyjson (C) benchmark harness following the common JSON stdout protocol. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include "yyjson.h"

static const char *CASE_IDS[] = {
    "twitter_like",
    "canada_like",
    "citm_like",
    "strings_clean",
    "strings_escaped",
    "small_api",
};
#define NUM_CASES 6

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) exit(1);
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) exit(1);
    buf[sz] = '\0';
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static uint64_t count_nodes(yyjson_val *val) {
    if (yyjson_is_arr(val)) {
        uint64_t n = 1;
        size_t idx, max;
        yyjson_val *item;
        yyjson_arr_foreach(val, idx, max, item) {
            n += count_nodes(item);
        }
        return n;
    }
    if (yyjson_is_obj(val)) {
        uint64_t n = 1;
        size_t idx, max;
        yyjson_val *k, *v;
        yyjson_obj_foreach(val, idx, max, k, v) {
            (void)k;
            n += count_nodes(v);
        }
        return n;
    }
    return 1;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

int main(int argc, char **argv) {
    const char *corpus_dir = (argc > 1) ? argv[1] : "bench/compare/corpus";
    printf("{\"engine\":\"yyjson\",\"version\":\"%s\",\"cases\":{", YYJSON_VERSION_STRING);

    for (int i = 0; i < NUM_CASES; i++) {
        char path[512];
        snprintf(path, sizeof(path), "%s/%s.json", corpus_dir, CASE_IDS[i]);
        size_t len = 0;
        char *buf = read_file(path, &len);

        int is_small = len < 4096;
        int parse_iters = is_small ? 40000 : (len < 800000 ? 60 : 25);
        int str_iters   = is_small ? 40000 : (len < 800000 ? 60 : 25);

        yyjson_doc *warm = yyjson_read(buf, len, 0);
        if (!warm) { fprintf(stderr, "yyjson parse failed: %s\n", CASE_IDS[i]); return 1; }
        uint64_t checksum = count_nodes(yyjson_doc_get_root(warm));
        size_t out_len = 0;
        char *warm_out = yyjson_write(warm, 0, &out_len);
        if (!warm_out) return 1;
        free(warm_out);

        double parse_samples[5];
        for (int s = 0; s < 5; s++) {
            uint64_t t0 = now_ns();
            for (int it = 0; it < parse_iters; it++) {
                yyjson_doc *d = yyjson_read(buf, len, 0);
                if (!d) return 1;
                yyjson_doc_free(d);
            }
            parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
        }
        qsort(parse_samples, 5, sizeof(double), cmp_double);
        double parse_ns = parse_samples[2];
        double parse_mbps = ((double)len / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        double str_samples[5];
        for (int s = 0; s < 5; s++) {
            uint64_t t0 = now_ns();
            for (int it = 0; it < str_iters; it++) {
                size_t slen = 0;
                char *out = yyjson_write(warm, 0, &slen);
                if (!out) return 1;
                free(out);
            }
            str_samples[s] = (double)(now_ns() - t0) / (double)str_iters;
        }
        qsort(str_samples, 5, sizeof(double), cmp_double);
        double str_ns = str_samples[2];
        double str_mbps = ((double)out_len / (1024.0 * 1024.0)) / (str_ns / 1e9);

        yyjson_doc_free(warm);
        free(buf);

        if (i != 0) putchar(',');
        printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,"
               "\"stringify_mbps\":%.2f,\"stringify_ns\":%.1f,\"stringify_bytes\":%zu,\"checksum\":%llu}",
               CASE_IDS[i], len, parse_mbps, parse_ns, str_mbps, str_ns, out_len,
               (unsigned long long)checksum);
    }
    printf("}}\n");
    return 0;
}
