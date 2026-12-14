// Pinned APIs and algorithm/license provenance: glaze.lock.json.
// Glaze's default map reader does not provide decoded-key duplicate rejection.
// The independent simdjson DOM + decoded-key walk is always timed on decode.
#include <glaze/json.hpp>
#include <glaze/version.hpp>
static_assert(glz::version == glz::version_t{9, 1, 0}, "benchmark requires pinned Glaze v9.1.0");
#include <simdjson.h>

#include <algorithm>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_set>
#include <vector>

struct Record {
    uint64_t id{};
    std::string text;
};
template <> struct glz::meta<Record> {
    using T = Record;
    static constexpr auto value = glz::object("id", &T::id, "text", &T::text);
};
using Sequence = std::vector<uint64_t>;
// Unlike the default double-only generic, this preserves the complete u64/i64 range.
using Dynamic = glz::generic_u64;

class StrictPolicyError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};
class GlazeError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

// simdjson eagerly validates syntax, UTF-8, escapes and the complete input.
// Object keys here are already unescaped; string_views live through this walk.
static void guard_walk(simdjson::dom::element value) {
    switch (value.type()) {
        case simdjson::dom::element_type::ARRAY:
            for (auto child : value.get_array()) guard_walk(child);
            break;
        case simdjson::dom::element_type::OBJECT: {
            std::unordered_set<std::string_view> names;
            for (auto member : value.get_object()) {
                if (!names.insert(member.key).second)
                    throw StrictPolicyError("duplicate decoded object key");
                guard_walk(member.value);
            }
            break;
        }
        case simdjson::dom::element_type::DOUBLE:
            if (!std::isfinite(value.get_double().value()))
                throw StrictPolicyError("nonfinite JSON number");
            break;
        case simdjson::dom::element_type::STRING:
        case simdjson::dom::element_type::UINT64:
        case simdjson::dom::element_type::INT64:
        case simdjson::dom::element_type::BOOL:
        case simdjson::dom::element_type::NULL_VALUE:
            break;
    }
}
static void guard(simdjson::dom::parser &parser, const simdjson::padded_string &input) {
    guard_walk(parser.parse(input).value());
}
template <class T>
static void decode(T &value, const std::string &input, simdjson::dom::parser &parser,
                   const simdjson::padded_string &padded) {
    guard(parser, padded);
    constexpr glz::opts options{.error_on_missing_keys = true};
    if (const auto error = glz::read<options>(value, input))
        throw GlazeError(glz::format_error(error, input));
}
template <class T>
static void encode(const T &value, std::string &output) {
    // Preserve null members and encode every JSON control character legally.
    struct Options : glz::opts { bool escape_control_characters = true; };
    constexpr Options options{{.skip_null_members = false}};
    if (const auto error = glz::write<options>(value, output))
        throw GlazeError(glz::format_error(error));
}

// These are logical capacities exposed by actual std::string/std::vector objects,
// not allocated-byte counters. Map storage, variant storage and parser internals
// are deliberately excluded; SSO string capacity is included, not called a heap allocation.
static size_t exposed_capacity(const Dynamic &value) {
    return std::visit([](const auto &part) -> size_t {
        using T = std::remove_cvref_t<decltype(part)>;
        if constexpr (std::is_same_v<T, std::string>) {
            return part.capacity();
        } else if constexpr (std::is_same_v<T, Dynamic::array_t>) {
            size_t bytes = part.capacity() * sizeof(Dynamic);
            for (const auto &child : part) bytes += exposed_capacity(child);
            return bytes;
        } else if constexpr (std::is_same_v<T, Dynamic::object_t>) {
            size_t bytes = 0;
            for (const auto &[key, child] : part)
                bytes += key.capacity() + exposed_capacity(child);
            return bytes;
        } else {
            return 0;
        }
    }, value.data);
}
static size_t exposed_capacity(const Record &value) { return value.text.capacity(); }
static size_t exposed_capacity(const Sequence &value) { return value.capacity() * sizeof(uint64_t); }

static size_t iteration_count(std::string_view text) {
    size_t count{};
    const auto [end, error] = std::from_chars(text.data(), text.data() + text.size(), count);
    if (error != std::errc{} || end != text.data() + text.size() || !count)
        throw std::runtime_error("iteration count must be a positive integer");
    return count;
}

template <class T>
static void benchmark(std::string_view operation, bool warm, const std::string &input,
                      size_t count, const char *output_path, const char *sample_id) {
    const bool decoding = operation == "decode";
    if (!decoding && operation != "encode") throw std::runtime_error("unknown operation");
    // One padded copy for the guard, made before every timed interval.
    const simdjson::padded_string padded(input.data(), input.size());
    simdjson::dom::parser reused_guard;
    T source{}, reused_value{};
    if (!decoding) decode(source, input, reused_guard, padded);
    else if (warm) decode(reused_value, input, reused_guard, padded);
    std::string output;
    if (warm && !decoding) encode(source, output);
    std::vector<uint64_t> latencies;
    latencies.reserve(count);
    uint64_t elapsed = 0, checksum = 0;
    size_t output_peak = 0, decoded_peak = 0;
    for (size_t i = 0; i < count; ++i) {
        if (warm) output.clear();
        else std::string{}.swap(output);
        T cold_value{};
        simdjson::dom::parser cold_guard;
        T &value = warm ? reused_value : cold_value;
        auto &parser = warm ? reused_guard : cold_guard;
        const auto start = std::chrono::steady_clock::now();
        if (decoding) decode(value, input, parser, padded);
        else encode(source, output);
        const auto stop = std::chrono::steady_clock::now();
        const auto ns = static_cast<uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(stop - start).count());
        latencies.push_back(ns);
        elapsed += ns;
        if (decoding) {
            decoded_peak = std::max(decoded_peak, exposed_capacity(value));
            encode(value, output); // Consume/verify decoded data outside the measured interval.
        }
        output_peak = std::max(output_peak, output.capacity());
        checksum += output.size();
    }
    std::ofstream result(output_path, std::ios::binary);
    if (!result || !result.write(output.data(), static_cast<std::streamsize>(output.size())))
        throw std::runtime_error("cannot write result");
    result.close();
    if (!result) throw std::runtime_error("cannot close result");
    output.clear();
    std::string escaped_sample;
    encode(std::string_view(sample_id), escaped_sample);
    std::cout << "{\"native_ns\":" << elapsed << ",\"iterations\":" << count
              << ",\"source_bytes\":" << input.size() << ",\"checksum\":" << checksum
              << ",\"sample_id\":" << escaped_sample
              << ",\"parser_passes_per_operation\":" << (decoding ? 2 : 0)
              << ",\"strict_guard\":\"simdjson DOM and recursive decoded-key duplicate/finite checks\""
              << ",\"strict_guard_passes_per_operation\":" << (decoding ? 1 : 0)
              << ",\"setup_padded_source_copy_bytes\":" << input.size()
              << ",\"output_vec_high_water_capacity_bytes\":" << output_peak
              << ",\"output_vec_retained_capacity_after_clear_bytes\":" << output.capacity()
              << ",\"output_capacity_instrumentation\":\"std::string::capacity, excludes terminator\""
              << ",\"decoded_exposed_string_vector_high_water_capacity_bytes\":";
    if (decoding) std::cout << decoded_peak; else std::cout << "null";
    std::cout << ",\"decoded_exposed_string_vector_retained_capacity_bytes\":";
    if (decoding) std::cout << (warm ? exposed_capacity(reused_value) : 0);
    else std::cout << "null";
    std::cout << ",\"decoded_capacity_instrumentation\":\"sum of exposed string capacities and vector capacities times element size; includes SSO; excludes maps, variants, parser and allocator overhead\""
              << ",\"parser_input_high_water_capacity_bytes\":null"
              << ",\"parser_input_retained_capacity_bytes\":null"
              << ",\"parser_capacity_instrumentation\":\"not reported; no aggregate allocator measurement\""
              << ",\"payload_copy_bytes_total\":null"
              << ",\"payload_copy_instrumentation\":\"not exposed by selected Glaze APIs\""
              << ",\"implementation\":\"Glaze v9.1.0 with simdjson v5.0.5 strict guard\""
              << ",\"decode_reuse\":\"read into persistent destination in reused mode; actual nested retention is library dependent\""
              << ",\"latencies_ns\":[";
    for (size_t i = 0; i < latencies.size(); ++i) {
        if (i) std::cout << ',';
        std::cout << latencies[i];
    }
    std::cout << "]}\n";
}

static void policy() {
    const std::vector<std::string> invalid = {
        R"({"a":1,"\u0061":2})", R"({"outer":{"a":1,"a":2}})",
        R"("\ud800")", R"("\udc00")", std::string("\"\xff\"", 3),
        "[] true", "[1,]", "{\"a\":}", "/*comment*/[]", "01",
        "NaN", "Infinity", "-Infinity", "1e999", "-1e999"
    };
    for (const auto &input : invalid) {
        simdjson::dom::parser parser;
        const simdjson::padded_string padded(input.data(), input.size());
        Dynamic value;
        bool rejected = false;
        try { decode(value, input, parser, padded); }
        catch (const simdjson::simdjson_error &) { rejected = true; }
        catch (const StrictPolicyError &) { rejected = true; }
        catch (const GlazeError &) { rejected = true; }
        if (!rejected) throw std::runtime_error("strict JSON policy accepted invalid input");
    }
    for (const std::string input : {
             R"({"a":null,"b":[true,false,0,-1,1.5],"astral":"\ud83d\ude00"})",
             R"({"max":18446744073709551615,"min":-9223372036854775808})", "[] \r\n\t"}) {
        simdjson::dom::parser parser;
        const simdjson::padded_string padded(input.data(), input.size());
        Dynamic value;
        decode(value, input, parser, padded);
        std::string output;
        encode(value, output);
        const simdjson::padded_string encoded(output.data(), output.size());
        guard(parser, encoded);
    }
    for (const std::string input : {"[-1]", "[18446744073709551616]", "[true]", "[1.0]"}) {
        simdjson::dom::parser parser;
        const simdjson::padded_string padded(input.data(), input.size());
        Sequence value;
        bool rejected = false;
        try { decode(value, input, parser, padded); }
        catch (const simdjson::simdjson_error &) { rejected = true; }
        catch (const StrictPolicyError &) { rejected = true; }
        catch (const GlazeError &) { rejected = true; }
        if (!rejected) throw std::runtime_error("typed sequence policy accepted invalid u64");
    }
    {
        const std::string input = "[0,4294967296,18446744073709551615]";
        simdjson::dom::parser parser;
        const simdjson::padded_string padded(input.data(), input.size());
        Sequence value;
        decode(value, input, parser, padded);
        if (value != Sequence{0, 4294967296ULL, UINT64_MAX})
            throw std::runtime_error("typed sequence changed u64 boundary values");
    }
    {
        std::string controls;
        for (unsigned byte = 0; byte < 32; ++byte) controls.push_back(static_cast<char>(byte));
        controls += "\"\\";
        std::string output;
        encode(controls, output);
        simdjson::dom::parser parser;
        const simdjson::padded_string padded(output.data(), output.size());
        if (parser.parse(padded).value().get_string().value() != controls)
            throw std::runtime_error("string control characters changed on write");
        Dynamic decoded;
        decode(decoded, output, parser, padded);
        std::string projected;
        encode(decoded, projected);
        const simdjson::padded_string dynamic_output(projected.data(), projected.size());
        if (parser.parse(dynamic_output).value().get_string().value() != controls)
            throw std::runtime_error("dynamic control characters changed on roundtrip");
    }
    std::cout << "{\"policy_probes\":\"passed\",\"decoded_key_duplicates\":\"reject\","
                 "\"invalid_utf8\":\"reject\",\"unpaired_surrogates\":\"reject\","
                 "\"syntax\":\"strict\",\"trailing_input\":\"reject\",\"nonfinite\":\"reject\","
                 "\"decode_parser_passes\":2,\"guard\":\"simdjson v5.0.5 DOM + decoded-key walk\","
                 "\"implementation\":\"Glaze v9.1.0\"}\n";
}

int main(int argc, char **argv) {
    try {
        if (argc == 2 && std::string_view(argv[1]) == "policy") { policy(); return 0; }
        if (argc != 8)
            throw std::runtime_error("usage: glaze-reference record|sequence|dynamic decode|encode cold|reused INPUT COUNT OUTPUT SAMPLE");
        const std::string_view mode(argv[3]);
        if (mode != "cold" && mode != "reused") throw std::runtime_error("unknown storage mode");
        const size_t count = iteration_count(argv[5]);
        std::ifstream file(argv[4], std::ios::binary);
        if (!file) throw std::runtime_error("cannot read input");
        const std::string input((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
        if (file.bad()) throw std::runtime_error("input read failed");
        const std::string_view shape(argv[1]);
        if (shape == "record") benchmark<Record>(argv[2], mode == "reused", input, count, argv[6], argv[7]);
        else if (shape == "sequence") benchmark<Sequence>(argv[2], mode == "reused", input, count, argv[6], argv[7]);
        else if (shape == "dynamic") benchmark<Dynamic>(argv[2], mode == "reused", input, count, argv[6], argv[7]);
        else throw std::runtime_error("unknown shape");
        return 0;
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
