import std;
import model;
import error;
import workspace;
import tape;
import json_format;
import cbor;
import cbor_stream;
import encode;
import direct_binary;
import siphash;
import name_index;

// Independent published SipHash-2-4 vectors, key bytes 00..0f and messages
// 00..(length-1): https://github.com/veorq/SipHash/blob/master/vectors.h
fn known_vectors() {
    let expected: u64[17] = [
        0x726FDB47DD0E0E31, 0x74F839C593DC67FD, 0x0D6C8009D9A94F5A,
        0x85676696D7FB7E2D, 0xCF2794E0277187B7, 0x18765564CD99A68D,
        0xCBC9466E58FEE3CE, 0xAB0200F58B01D137, 0x93F5F5799A932462,
        0x9E0082DF0BA9E4B0, 0x7A5DBBC594DDB9F3, 0xF4B32F46226BADA7,
        0x751E8FBC860EE5FB, 0x14EA5627C0843D90, 0xF723CA908E7AF2EE,
        0xA129CA6149BE45E5, 0x3F2ACC7F57C29BDB
    ];
    var input: u8[16] = [0; 16];
    for i in 16 { input[i] = i as u8; }
    for length in 17 {
        assert(goose_wire_siphash::hash24(0x0706050403020100, 0x0F0E0D0C0B0A0908, input[..length]) == expected[length]);
    }
}
fn fixture_key() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var key: u8[16] = [0; 16];
    for i in 16 { key[i] = i as u8; }
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_name_index::configure_test_host_key(ws, key));
    assert(!goose_wire_name_index::configure_test_host_key(ws, key));
    assert(ws.error.category == goose_wire_error::Category.APIState);
}
fn object<A>(out: A&, count: i64) {
    out.push('{');
    for i in count {
        if i != 0 { out.push(','); }
        out.append("\"field-"); format(out, i); out.append("\":0");
    }
    out.push('}');
}
fn promotion_and_growth() {
    let counts: i64[6] = [8, 9, 12, 13, 24, 25];
    let capacities: u64[6] = [0, 16, 16, 32, 32, 64];
    for count, index in counts {
        var input: u8[>..] = [];
        object(input, count);
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var owner = goose_wire_tape::DocumentOwner {};
        assert(goose_wire_json::parse_document(input, owner, ws));
        assert(ws.name_profile == goose_wire_model::DynamicNameProfile.HostSecret && ws.name_binding != 0);
        assert(ws.accounting.peak_components.duplicate_indexes == count as u64 * 4 + capacities[index] * 5);
        assert(ws.indices.len == 0 && ws.bytes.len == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
        assert(ws.accounting.scratch_bytes == 0 && owner.published);
        assert(capacities[index] == 0 || count as u64 <= capacities[index] - capacities[index] / 4);
    }
}
fn decoded_names(profile: goose_wire_model::DynamicNameProfile) {
    let bad: const u8[:][3] = [
        "{\"\":0,\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"\":1}",
        "{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0,\"\\u0061\":1}",
        "{\"𝄞\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0,\"\\uD834\\uDD1E\":1}"
    ];
    for input in bad {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var owner = goose_wire_tape::DocumentOwner {};
        assert(goose_wire_workspace::configure_name_profile(ws, profile));
        assert(!goose_wire_json::parse_document(input, owner, ws));
        assert(ws.error.category == goose_wire_error::Category.DuplicateField && !owner.published);
        assert(ws.indices.len == 0 && ws.bytes.len == 0 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws));
        let validation = goose_wire_json::validate(input, ws);
        assert(!validation.valid && ws.error.category == goose_wire_error::Category.DuplicateField);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::configure_name_profile(ws, profile));
    assert(goose_wire_json::parse_document("{\"\":0,\"\\u00e9\":0,\"e\\u0301\":0,\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0}", owner, ws));
    assert(owner.tokens[0].c == 9);
    if profile == goose_wire_model::DynamicNameProfile.BoundedSort {
        assert(ws.name_binding == 0 && ws.accounting.peak_components.duplicate_indexes == 72);
        assert(goose_wire_workspace::reset(ws));
        ws.limits.key_work = 19;
        assert(!goose_wire_json::parse_document("{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0}", owner, ws));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.key_work == 19);
        assert(!owner.published && ws.accounting.scratch_bytes == 0);
    }
}
// Nine distinct, equal-length UTF-8 names with identical bucket and control
// fingerprint under the explicit fixture key. The bounded search is test data
// construction, independent of the production table's probe/equality logic.
fn colliding_names(names: u8[:]) {
    let digits = "0123456789abcdef";
    var found: i64 = 0;
    var key: u8[9] = ['n', '0', '0', '0', '0', '0', '0', '0', '0'];
    for candidate in 262144 {
        for i in 8 { key[i + 1] = digits[((candidate as u64 >> (i * 4)) & 15) as i64]; }
        let hash = goose_wire_siphash::hash24(0x0706050403020100, 0x0F0E0D0C0B0A0908, key);
        if hash & 15 == 0 && hash >> 57 == 0 {
            for i in 9 { names[found * 9 + i] = key[i]; }
            found++;
            if found == 9 { break; }
        }
    }
    assert(found == 9);
}
fn collision_object<A>(out: A&, names: const u8[:], duplicate: bool) {
    out.push('{');
    for i in 9 {
        if i != 0 { out.push(','); }
        out.push('"'); out.append(names[(i * 9)..(i * 9 + 9)]); out.append("\":0");
    }
    if duplicate { out.append(",\""); out.append(names[..9]); out.append("\":1"); }
    out.push('}');
}
fn collect_names(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 36, 0));
    var child: u32 = 1;
    for i in 9 {
        ws.indices.push(child);
        child = owner.tokens[owner.tokens[child as i64].next as i64].next;
    }
}
fn collisions_and_probe_budget() {
    var names: u8[81] = [0; 81];
    colliding_names(names);
    var input: u8[>..] = [];
    collision_object(input, names, false);
    var parsed = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document(input, owner, parsed));
    let first = owner.tokens[1];
    assert(owner.bytes[(first.a as i64)..((first.a + first.b) as i64)] == names[..9]);
    var prefix: u64 = 0;
    while prefix < 9 && names[prefix as i64] == names[9 + prefix as i64] { prefix++; }
    assert(prefix < 9);
    var budget_ws = goose_wire_workspace::DecodeWorkspace {};
    var budget_owner = goose_wire_tape::DocumentOwner {};
    budget_ws.limits.key_work = 49 + prefix;
    assert(!goose_wire_json::parse_document(input, budget_owner, budget_ws));
    assert(budget_ws.error.category == goose_wire_error::Category.LimitExceeded && !budget_owner.published);
    assert(budget_ws.accounting.key_work == 49 + prefix && budget_ws.accounting.scratch_bytes == 0);
    // Validation 9 + table initialization 16 + two hashes 20 + two probes 2
    // + equality overhead 1 + (prefix + 1) bytes. The next probe must fail.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.key_work = 49 + prefix;
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 0));
    collect_names(owner, ws);
    assert(!goose_wire_name_index::check(owner, ws, 0, 9, 77));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 77);
    assert(ws.accounting.key_work == 49 + prefix);
    assert(ws.indices.len == 9 && ws.bytes.len == 0 && ws.accounting.scratch_bytes == 36);
    assert(ws.accounting.scratch_components.duplicate_indexes == 36);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits { scratch_bytes: 115 };
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 0));
    collect_names(owner, ws);
    assert(!goose_wire_name_index::check(owner, ws, 0, 9, 78));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.peak_scratch_bytes == 36);
    assert(ws.indices.len == 9 && ws.bytes.len == 0);
    input.resize(0, 0);
    collision_object(input, names, true);
    assert(goose_wire_workspace::reset(parsed));
    assert(!goose_wire_json::parse_document(input, owner, parsed));
    assert(parsed.error.category == goose_wire_error::Category.DuplicateField && !owner.published);
}
fn cbor_names() {
    var names: u8[81] = [0; 81];
    colliding_names(names);
    var input: u8[>..] = [0xA9];
    for i in 9 { input.push(0x69); input.append(names[(i * 9)..(i * 9 + 9)]); input.push(0); }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(input, owner, ws, ws.limits));
    assert(owner.published && ws.name_binding != 0 && ws.accounting.peak_components.duplicate_indexes >= 116);
    var stream_ws = goose_wire_workspace::DecodeWorkspace {};
    var stream_owner = goose_wire_tape::DocumentOwner {};
    var stream_parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(stream_parser, stream_owner, stream_ws));
    assert(goose_wire_cbor_stream::feed(stream_parser, input, true, stream_owner, stream_ws).status == goose_wire_cbor_stream::Status.ValueComplete);
    assert(stream_owner.published && stream_ws.accounting.peak_components.duplicate_indexes >= 116);
    var fallback_ws = goose_wire_workspace::DecodeWorkspace {};
    var fallback_owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::configure_name_profile(fallback_ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(goose_wire_cbor::parse_document(input, fallback_owner, fallback_ws, fallback_ws.limits));
    assert(fallback_owner.published && fallback_ws.name_binding == 0);
    assert(goose_wire_workspace::reset(ws));
    input[0] = 0xAA;
    input.push(0x69); input.append(names[..9]); input.push(1);
    assert(!goose_wire_cbor::parse_document(input, owner, ws, ws.limits));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && !owner.published);
    assert(goose_wire_workspace::reset(ws));
    let chunked: u8[10] = [0xBF, 0x61, 'a', 0, 0x7F, 0x61, 'a', 0xFF, 1, 0xFF];
    assert(!goose_wire_cbor::parse_document(chunked, owner, ws, ws.limits));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
}
fn offset_growth() {
    for select in 0..2 {
        var input: u8[>..] = [];
        input.append("{\"early\":0,");
        for i in 12 {
            if i != 0 { input.push(','); }
            input.append("\"growth-"); format(input, i); input.push('-');
            for j in 2048 { input.push('a'); }
            input.append("\":\"");
            for j in 8192 { input.push('x'); }
            input.push('\"');
        }
        input.append(",\"\\u0065arly\":1}");
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var owner = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        if select != 0 { assert(goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort)); }
        assert(goose_wire_json::begin(parser, owner, ws));
        assert(goose_wire_json::feed(parser, input[..11], false, owner, ws).status == goose_wire_json::Status.NeedInput);
        let first_name = owner.tokens[1];
        assert(first_name.a == 0 && first_name.b == 5 && ws.indices.len == 1);
        assert(goose_wire_json::feed(parser, input[11..], true, owner, ws).status == goose_wire_json::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.DuplicateField && !owner.published);
        assert(owner.bytes.len > 65536 && owner.tokens[1] == first_name);
        assert(owner.bytes[(first_name.a as i64)..((first_name.a + first_name.b) as i64)] == "early");
        assert(ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn suspension_bindings() {
    for mutate_profile in 0..2 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var owner = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, owner, ws));
        assert(goose_wire_json::feed(parser, "{\"a\":", false, owner, ws).status == goose_wire_json::Status.NeedInput);
        let admitted = ws.accounting.input_bytes;
        if mutate_profile == 0 { ws.name_profile = goose_wire_model::DynamicNameProfile.BoundedSort; }
        else { ws.name_binding++; }
        let result = goose_wire_json::feed(parser, "0}", true, owner, ws);
        assert(result.status == goose_wire_json::Status.Error && result.consumed == 0);
        assert(ws.error.category == goose_wire_error::Category.APIState && ws.accounting.input_bytes == admitted && !owner.published);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, owner, ws));
    let prefix: u8[4] = [0xBF, 0x61, 'a', 0];
    assert(goose_wire_cbor_stream::feed(parser, prefix, false, owner, ws).status == goose_wire_cbor_stream::Status.NeedInput);
    ws.name_binding++;
    let close: u8[1] = [0xFF];
    let result = goose_wire_cbor_stream::feed(parser, close, true, owner, ws);
    assert(result.status == goose_wire_cbor_stream::Status.Error && result.consumed == 0 && !owner.published);
    assert(ws.error.category == goose_wire_error::Category.APIState && ws.accounting.input_bytes == 4);
}
fn configuration_and_encoder_binding() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("null", owner, ws));
    let binding = ws.name_binding;
    assert(!goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(ws.name_profile == goose_wire_model::DynamicNameProfile.HostSecret && ws.name_binding == binding);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::parse_document("null", owner, ws));
    assert(ws.name_binding == binding && binding != 0);
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    assert(goose_wire_encode::begin(encoder, write_ws, write_ws.limits));
    write_ws.name_binding++;
    let bytes, readable = goose_wire_encode::output_view(encoder, write_ws);
    assert(!readable && bytes.len == 0 && write_ws.error.category == goose_wire_error::Category.APIState);
}
fn main() {
    known_vectors();
    fixture_key();
    promotion_and_growth();
    decoded_names(goose_wire_model::DynamicNameProfile.HostSecret);
    decoded_names(goose_wire_model::DynamicNameProfile.BoundedSort);
    collisions_and_probe_budget();
    cbor_names();
    offset_growth();
    suspension_bindings();
    configuration_and_encoder_binding();
    print("name index conformance passed");
}
