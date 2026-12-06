// simdjson (C++) benchmark harness following the common JSON stdout protocol.
// Usage: simdjson_bench <corpus_dir> [--mode dom|ondemand]

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>
#include "simdjson.h"

static const char *CASE_IDS[] = {
    "twitter_like",
    "canada_like",
    "citm_like",
    "strings_clean",
    "strings_escaped",
    "small_api",
};

static uint64_t now_ns() {
    using namespace std::chrono;
    return (uint64_t)duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
}

static uint64_t count_dom(simdjson::dom::element el) {
    switch (el.type()) {
        case simdjson::dom::element_type::ARRAY: {
            uint64_t n = 1;
            for (auto child : simdjson::dom::array(el)) n += count_dom(child);
            return n;
        }
        case simdjson::dom::element_type::OBJECT: {
            uint64_t n = 1;
            for (auto field : simdjson::dom::object(el)) n += count_dom(field.value);
            return n;
        }
        default:
            return 1;
    }
}

static uint64_t count_ondemand(simdjson::ondemand::value val) {
    auto t = val.type();
    if (t.error()) return 0;
    switch (t.value()) {
        case simdjson::ondemand::json_type::array: {
            uint64_t n = 1;
            for (auto item : val.get_array()) n += count_ondemand(item.value());
            return n;
        }
        case simdjson::ondemand::json_type::object: {
            uint64_t n = 1;
            for (auto field : val.get_object()) n += count_ondemand(field.value());
            return n;
        }
        case simdjson::ondemand::json_type::string: {
            std::string_view sv;
            if (val.get_string(sv) == simdjson::SUCCESS) return 1;
            return 0;
        }
        case simdjson::ondemand::json_type::number: {
            double d = 0;
            if (val.get_double().get(d) == simdjson::SUCCESS) return 1;
            return 0;
        }
        case simdjson::ondemand::json_type::boolean: {
            bool b = false;
            if (val.get_bool().get(b) == simdjson::SUCCESS) return 1;
            return 0;
        }
        case simdjson::ondemand::json_type::null: {
            if (val.is_null().value()) return 1;
            return 0;
        }
        default:
            return 0;
    }
}

static uint64_t count_ondemand_doc(simdjson::ondemand::document &doc) {
    auto t = doc.type();
    if (t.error()) return 0;
    if (t.value() == simdjson::ondemand::json_type::object) {
        uint64_t n = 1;
        for (auto field : doc.get_object()) n += count_ondemand(field.value());
        return n;
    }
    if (t.value() == simdjson::ondemand::json_type::array) {
        uint64_t n = 1;
        for (auto item : doc.get_array()) n += count_ondemand(item.value());
        return n;
    }
    return 1;
}

int main(int argc, char **argv) {
    const char *corpus_dir = (argc > 1) ? argv[1] : "bench/compare/corpus";
    bool ondemand = false;
    for (int i = 2; i < argc; i++) {
        if (std::strcmp(argv[i], "--mode") == 0 && i + 1 < argc) {
            if (std::strcmp(argv[i + 1], "ondemand") == 0) ondemand = true;
        }
    }

    const char *eng = ondemand ? "simdjson_ondemand" : "simdjson_dom";
    std::printf("{\"engine\":\"%s\",\"version\":\"%s\",\"cases\":{", eng, SIMDJSON_VERSION);

    simdjson::dom::parser dom_parser;
    simdjson::ondemand::parser od_parser;

    for (int i = 0; i < 6; i++) {
        std::string path = std::string(corpus_dir) + "/" + CASE_IDS[i] + ".json";
        simdjson::padded_string padded;
        auto err = simdjson::padded_string::load(path).get(padded);
        if (err) {
            std::fprintf(stderr, "simdjson load failed: %s\n", path.c_str());
            return 1;
        }
        size_t len = padded.size();
        bool is_small = len < 4096;
        int parse_iters = is_small ? 40000 : (len < 800000 ? 60 : 25);
        int str_iters   = is_small ? 20000 : (len < 800000 ? 30 : 12);

        uint64_t checksum = 0;
        double parse_samples[5];
        double str_ns = 0.0, str_mbps = 0.0;
        size_t str_bytes = 0;
        bool has_str = false;

        if (!ondemand) {
            simdjson::dom::element root;
            if (dom_parser.parse(padded).get(root)) return 1;
            checksum = count_dom(root);
            std::string serialized = simdjson::to_string(root);
            str_bytes = serialized.size();
            has_str = true;

            for (int s = 0; s < 5; s++) {
                uint64_t t0 = now_ns();
                for (int it = 0; it < parse_iters; it++) {
                    simdjson::dom::element el;
                    if (dom_parser.parse(padded).get(el)) return 1;
                    asm volatile("" : : "r"(el) : "memory");
                }
                parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
            }

            if (dom_parser.parse(padded).get(root)) return 1;
            double str_samples[5];
            for (int s = 0; s < 5; s++) {
                uint64_t t0 = now_ns();
                for (int it = 0; it < str_iters; it++) {
                    std::string out = simdjson::to_string(root);
                    asm volatile("" : : "r"(out.data()) : "memory");
                }
                str_samples[s] = (double)(now_ns() - t0) / (double)str_iters;
            }
            std::sort(str_samples, str_samples + 5);
            str_ns = str_samples[2];
            str_mbps = ((double)str_bytes / (1024.0 * 1024.0)) / (str_ns / 1e9);
        } else {
            simdjson::ondemand::document doc;
            if (od_parser.iterate(padded).get(doc)) return 1;
            checksum = count_ondemand_doc(doc);

            for (int s = 0; s < 5; s++) {
                uint64_t t0 = now_ns();
                volatile uint64_t acc = 0;
                for (int it = 0; it < parse_iters; it++) {
                    simdjson::ondemand::document d;
                    if (od_parser.iterate(padded).get(d)) return 1;
                    acc += count_ondemand_doc(d);
                }
                (void)acc;
                parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
            }
        }

        std::sort(parse_samples, parse_samples + 5);
        double parse_ns = parse_samples[2];
        double parse_mbps = ((double)len / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        if (i != 0) std::putchar(',');
        if (has_str) {
            std::printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,"
                        "\"stringify_mbps\":%.2f,\"stringify_ns\":%.1f,\"stringify_bytes\":%zu,\"checksum\":%llu}",
                        CASE_IDS[i], len, parse_mbps, parse_ns, str_mbps, str_ns, str_bytes,
                        (unsigned long long)checksum);
        } else {
            std::printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,"
                        "\"stringify_mbps\":null,\"stringify_ns\":null,\"stringify_bytes\":null,\"checksum\":%llu}",
                        CASE_IDS[i], len, parse_mbps, parse_ns, (unsigned long long)checksum);
        }
    }
    std::printf("}}\n");
    return 0;
}
