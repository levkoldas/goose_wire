// API: https://github.com/simdjson/simdjson/blob/v5.0.5/doc/basics.md
#include <simdjson.h>
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unordered_set>
#include <vector>

static uint64_t consume(simdjson::dom::element value, unsigned depth = 0) {
    if (depth > 128) throw std::runtime_error("depth budget");
    uint64_t checksum = 1;
    switch (value.type()) {
        case simdjson::dom::element_type::ARRAY:
            for (auto child : value.get_array()) checksum += consume(child, depth + 1);
            break;
        case simdjson::dom::element_type::OBJECT: {
            std::unordered_set<std::string_view> names;
            for (auto member : value.get_object()) {
                if (!names.insert(member.key).second) throw std::runtime_error("duplicate decoded name");
                checksum += member.key.size() + consume(member.value, depth + 1);
            }
            break;
        }
        case simdjson::dom::element_type::STRING: checksum += value.get_string().value().size(); break;
        case simdjson::dom::element_type::UINT64: checksum += value.get_uint64().value(); break;
        case simdjson::dom::element_type::INT64: checksum += static_cast<uint64_t>(value.get_int64().value()); break;
        case simdjson::dom::element_type::DOUBLE: checksum += value.get_double().value() != 0.0; break;
        case simdjson::dom::element_type::BOOL: checksum += value.get_bool().value(); break;
        case simdjson::dom::element_type::NULL_VALUE: break;
    }
    return checksum;
}
static void select_implementation(std::string_view mode) {
    const auto &available = simdjson::get_available_implementations();
    const auto *fallback = available["fallback"];
    if (!fallback || !fallback->supported_by_runtime_system()) throw std::runtime_error("fallback implementation unavailable");
    const auto *native = available.detect_best_supported();
    if (!native->supported_by_runtime_system() || native->name() == "fallback") throw std::runtime_error("native implementation unavailable");
    if (mode == "fallback") simdjson::get_active_implementation() = fallback;
    else if (mode == "native") simdjson::get_active_implementation() = native;
    else throw std::runtime_error("unknown implementation");
}
static void policy() {
    const std::vector<std::string> invalid = {R"({"a":1,"\u0061":2})", R"("\ud800")", std::string("\"\xff\"", 3), "[] true"};
    std::string native_name;
    for (const std::string_view mode : {"native", "fallback"}) {
        select_implementation(mode);
        if (mode == "native") native_name = simdjson::get_active_implementation()->name();
        for (const auto &input : invalid) {
            simdjson::dom::parser parser;
            simdjson::padded_string padded(input.data(), input.size());
            bool rejected = false;
            try { consume(parser.parse(padded).value()); }
            catch (const simdjson::simdjson_error &) { rejected = true; }
            catch (const std::runtime_error &) { rejected = true; }
            if (!rejected) throw std::runtime_error("strict policy probe accepted invalid input");
        }
    }
    std::cout << "{\"policy_probes\":\"passed\",\"native_implementation\":\"" << native_name
              << "\",\"fallback_implementation\":\"" << simdjson::get_active_implementation()->name() << "\"}\n";
}
int main(int argc, char **argv) {
    try {
        if (argc == 2 && std::string_view(argv[1]) == "policy") { policy(); return 0; }
        if (argc != 7) throw std::runtime_error("usage: simdjson-reference native|fallback cold|reused INPUT COUNT OUTPUT SAMPLE");
        select_implementation(argv[1]);
        std::ifstream file(argv[3], std::ios::binary);
        if (!file) throw std::runtime_error("cannot read input");
        const std::string input((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
        const simdjson::padded_string padded(input.data(), input.size());
        const size_t count = std::stoull(argv[4]);
        if (!count) throw std::runtime_error("nonpositive iteration count");
        simdjson::dom::parser reused;
        std::vector<uint64_t> times;
        times.reserve(count);
        std::string output;
        uint64_t checksum = 0, elapsed = 0;
        size_t capacity_peak = 0;
        const bool warm = std::string_view(argv[2]) == "reused";
        if (warm) consume(reused.parse(padded).value());
        else if (std::string_view(argv[2]) != "cold") throw std::runtime_error("unknown storage mode");
        for (size_t i = 0; i < count; ++i) {
            simdjson::dom::parser cold;
            auto &parser = warm ? reused : cold;
            const auto start = std::chrono::steady_clock::now();
            const auto document = parser.parse(padded).value();
            checksum += consume(document); // includes duplicate verification in timing
            const auto stop = std::chrono::steady_clock::now();
            const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(stop - start).count();
            times.push_back(static_cast<uint64_t>(ns)); elapsed += ns;
            capacity_peak = std::max(capacity_peak, parser.capacity());
            if (i + 1 == count) output = simdjson::to_string(document); // outside timing
        }
        std::ofstream result(argv[5], std::ios::binary);
        if (!result.write(output.data(), output.size())) throw std::runtime_error("cannot write result");
        std::cout << "{\"native_ns\":" << elapsed << ",\"iterations\":" << count
                  << ",\"source_bytes\":" << input.size() << ",\"checksum\":" << checksum
                  << ",\"parser_input_high_water_capacity_bytes\":" << capacity_peak
                  << ",\"parser_input_retained_capacity_bytes\":" << reused.capacity()
                  << ",\"setup_padded_source_copy_bytes\":" << input.size()
                  << ",\"payload_copy_bytes_total\":null,\"parser_passes_per_operation\":1"
                  << ",\"implementation\":\"" << simdjson::get_active_implementation()->name() << "\",\"latencies_ns\":[";
        for (size_t i = 0; i < times.size(); ++i) { if (i) std::cout << ','; std::cout << times[i]; }
        std::cout << "]}\n";
        return 0;
    } catch (const std::exception &error) { std::cerr << error.what() << '\n'; return 1; }
}
