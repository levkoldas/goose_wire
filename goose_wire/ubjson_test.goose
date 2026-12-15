import std;
import ubjson;
import workspace;
import tape;
import model;
import error;
import encode;
import integer;
import stream;

fn clean(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.frames.len == 0 && ws.indices.len == 0 && ws.bytes.len == 0);
    assert(ws.accounting.scratch_bytes == 0);
}
fn rejected(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    clean(ws);
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0 && doc.spans.len == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.error.format == goose_wire_model::Format.UBJSON);
}
fn negative(input: const u8[:], category: goose_wire_error::Category, offset: u64) {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var p = goose_wire_ubjson::Parser {};
    for split in 0..(input.len + 1) {
        assert(goose_wire_ubjson::begin(p, doc, ws));
        let first = goose_wire_ubjson::feed(p, input[..split], false, doc, ws);
        if first.status != goose_wire_ubjson::Status.Error {
            assert(first.consumed == split as u64 && first.status == goose_wire_ubjson::Status.NeedInput);
            let second = goose_wire_ubjson::feed(p, input[split..], true, doc, ws);
            assert(second.status == goose_wire_ubjson::Status.Error);
        }
        rejected(doc, ws);
        assert(ws.error.category == category && ws.error.offset == offset);
        assert(goose_wire_workspace::reset(ws));
    }
}
fn fixture(input: const u8[:], expected: const u8[:], options: goose_wire_ubjson::Options = goose_wire_ubjson::Options {}) {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_ubjson::parse_document(input, doc, ws, options));
    assert(doc.domain == goose_wire_model::Domain.Wire && doc.format == goose_wire_model::Format.UBJSON);
    assert(doc.source_length == input.len as u64 && doc.validation_flags == 7);
    assert(ws.accounting.input_bytes == doc.source_length && ws.accounting.result_bytes == doc.billed_bytes);
    clean(ws);
    var other = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_ubjson::Parser {};
    for split in 0..(input.len + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_ubjson::begin(p, other, ws, true, options));
        let first = goose_wire_ubjson::feed(p, input[..split], false, other, ws);
        assert(first.status == goose_wire_ubjson::Status.NeedInput && first.consumed == split as u64 && !other.published);
        let second = goose_wire_ubjson::feed(p, input[split..], true, other, ws);
        assert(second.status == goose_wire_ubjson::Status.ValueComplete && second.consumed == (input.len - split) as u64);
        assert(other.published && other.tokens == doc.tokens && other.bytes == doc.bytes && other.spans == doc.spans);
        clean(ws);
    }
    var out: u8[>..<] = [0xAE];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::write_value(goose_wire_tape::root(doc), out, ws, options));
    assert(out[0] == 0xAE && out[1..] == expected);
    assert(ws.accounting.output_bytes == expected.len as u64 && ws.accounting.result_bytes == expected.len as u64);
    clean(ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::parse_document(out[1..], other, ws, options));
    assert(other.tokens == doc.tokens && other.bytes == doc.bytes);
}
fn interoperability() {
    // Generated and decoded with @shelacek/ubjson 1.1.1 (draft 12):
    // https://www.npmjs.com/package/@shelacek/ubjson
    // encode(v) vs encode(v, {optimizeArrays:true, optimizeObjects:true}).
    // v = {k:'文', ns:[-128,0,127], ok:true, x:null}.
    let plain = "{i\x01kSi\x03\xE6\x96\x87i\x02ns[i\x80i\x00i\x7F]i\x02okTi\x01xZ}";
    let packed = "{#i\x04i\x01kSi\x03\xE6\x96\x87i\x02ns[$i#i\x03\x80\x00\x7Fi\x02okTi\x01xZ";
    fixture(plain, packed);
    fixture(packed, plain, goose_wire_ubjson::Options { containers: goose_wire_ubjson::Containers.Delimited });
    fixture("{i\x01ai\x01i\x01bi\x02i\x01ci\x03}", "{$i#i\x03i\x01a\x01i\x01b\x02i\x01c\x03");
    fixture("[Si\x03abcSi\x03xyz]", "[$S#i\x02i\x03abci\x03xyz");
    fixture("[[i\x01i\x02][i\x03i\x04]]", "[$[#i\x02$i#i\x02\x01\x02$i#i\x02\x03\x04");
    fixture("[d\x3F\xA0\x00\x00d\x40\x20\x00\x00]", "[$d#i\x02\x3F\xA0\x00\x00\x40\x20\x00\x00");
    fixture("[TTT]", "[$T#i\x03");
    fixture("[TTT]", "[#i\x03TTT", goose_wire_ubjson::Options { containers: goose_wire_ubjson::Containers.Counted });
    // decode(...,{useTypedArrays:true}) returns Uint8Array; false yields
    // [0,78,93,255]. The counted untyped form is a list in either mode.
    let binary_data = "[$U#i\x04\x00N]\xFF";
    let sequence = "[#i\x04U\x00UNU]U\xFF";
    fixture(binary_data, binary_data);
    fixture(sequence, sequence);
    let lists = goose_wire_ubjson::Options { uint8_arrays_as_bytes: false };
    fixture(sequence, binary_data, lists);
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_ubjson::parse_document(binary_data, doc, ws));
    assert(doc.tokens.len == 1 && doc.tokens[0].kind == goose_wire_model::BYTES && doc.bytes == "\x00N]\xFF");
    assert(doc.spans[0].end == 10 && ws.accounting.max_depth == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::parse_document(binary_data, doc, ws, lists));
    assert(doc.tokens[0].kind == goose_wire_model::SEQUENCE && doc.tokens[0].c == 4 && doc.tokens.len == 5);
    assert(doc.tokens[2].kind == goose_wire_model::U8 && doc.tokens[2].a == 78 && doc.tokens[4].a == 255);
    assert(doc.spans[3].start == 8 && doc.spans[3].end == 9);
    // Independently decoded with highPrecisionNumberHandling:'raw'.
    let decimal = "Hi\x1B-123456789123456789.000e-33";
    fixture(decimal, decimal);
    // nlohmann/json 3.12.0: to_ubjson([INT64_MIN,INT64_MAX,UINT64_MAX],true,true)
    // https://json.nlohmann.me/api/basic_json/to_ubjson/
    let wide = "[#i\x03L\x80\x00\x00\x00\x00\x00\x00\x00L\x7F\xFF\xFF\xFF\xFF\xFF\xFF\xFFHi\x1418446744073709551615";
    fixture(wide, wide);
    length_boundary(127, "Si\x7F");
    length_boundary(128, "SU\x80");
    length_boundary(255, "SU\xFF");
    length_boundary(256, "SI\x01\x00");
    length_boundary(32767, "SI\x7F\xFF");
    length_boundary(32768, "Sl\x00\x00\x80\x00");
}
fn length_boundary(length: i64, prefix: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..<] = [];
    input.append(prefix);
    input.resize(length + prefix.len, 'x');
    assert(goose_wire_ubjson::parse_document(input, doc, ws));
    assert(doc.tokens[0].b == length as u64 && doc.decoded_text_bytes == length as u64);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_ubjson::write_value(goose_wire_tape::root(doc), out, ws));
    assert(out == input && ws.accounting.max_probe_block <= 256);
}
fn values() {
    fixture("N[NNZNTNFNN]NN", "[#i\x03ZTF");
    fixture("[#i\x02NTNNF", "[#i\x02TF");
    fixture("{Ni\x00NNZN}", "{$Z#i\x01i\x00");
    fixture("[$N#I\x02\x00", "[#i\x00");
    fixture("{$N#i\x02i\x01aU\x01b", "{#i\x00");
    fixture("{$Z#i\x02i\x01ai\x01b", "{$Z#i\x02i\x01ai\x01b");
    fixture("{$F#i\x02i\x01ai\x01b", "{$F#i\x02i\x01ai\x01b");
    fixture("[$Z#i\x03", "[$Z#i\x03");
    fixture("[$F#i\x02", "[$F#i\x02");
    fixture("[$C#i\x03N]\x7F", "[$C#i\x03N]\x7F");
    fixture("[$I#i\x02\x00\x01\x01\x00", "[$I#i\x02\x00\x01\x01\x00");
    fixture("[$l#i\x02\x00\x00\x00\x00\x80\x00\x00\x00", "[$l#i\x02\x00\x00\x00\x00\x80\x00\x00\x00");
    fixture("[$H#i\x02i\x02-0i\x051e+99", "[$H#i\x02i\x02-0i\x051e+99");
    fixture("[$[#i\x02]T]", "[$[#i\x02#i\x00$T#i\x01");
    fixture("[$\x7B#i\x02}i\x01aT}", "[$\x7B#i\x02#i\x00$T#i\x01i\x01a");
    fixture("{$[#i\x02i\x01a]i\x01b$U#i\x00", "{$[#i\x02i\x01a#i\x00i\x01b$U#i\x00");
    fixture("[$i#i\x00", "[#i\x00");
    fixture("[$U#i\x00", "[$U#i\x00");
    fixture("SU\x03a\x00b", "Si\x03a\x00b");
    fixture("SI\x00\x00", "Si\x00");
    fixture("Sl\x00\x00\x00\x01x", "Si\x01x");
    fixture("SL\x00\x00\x00\x00\x00\x00\x00\x01x", "Si\x01x");
    fixture("[i\x80U\xFFI\x80\x00l\x80\x00\x00\x00L\x80\x00\x00\x00\x00\x00\x00\x00]",
            "[#i\x05i\x80U\xFFI\x80\x00l\x80\x00\x00\x00L\x80\x00\x00\x00\x00\x00\x00\x00");
    fixture("[$L#i\x02\x7F\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x80\x00\x00\x00\x00\x00\x00\x00",
            "[$L#i\x02\x7F\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x80\x00\x00\x00\x00\x00\x00\x00");
    let floats = "[$D#i\x02\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    fixture(floats, floats);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_ubjson::parse_document("N[I\xFF\x7Fl\xFF\xFF\x7F\xFFL\x80\x00\x00\x00\x00\x00\x00\x00]N", doc, ws));
    assert(doc.tokens[1].a as! i64 == -129 && doc.tokens[1].b == 0xFFFFFFFFFFFFFFFF);
    assert(doc.tokens[2].a as! i64 == -32769 && doc.tokens[2].b == 0xFFFFFFFFFFFFFFFF);
    assert(doc.tokens[3].a == 0x8000000000000000 && doc.tokens[3].b == 0xFFFFFFFFFFFFFFFF);
    assert(doc.spans[0].start == 1 && doc.spans[0].end == 20 && doc.source_length == 21);
    assert(goose_wire_workspace::reset(ws));
    let consumed, ok = goose_wire_ubjson::parse_next("N[$T#i\x02NZ", doc, ws);
    assert(ok && consumed == 7 && doc.tokens.len == 3 && doc.tokens[2].a == 1);
    assert(doc.spans[2].start == 7 && doc.spans[2].end == 7);
    assert(goose_wire_workspace::reset(ws));
    let allow = goose_wire_ubjson::Options { reject_duplicates: false };
    assert(goose_wire_ubjson::parse_document("{i\x01aTi\x01aF}", doc, ws, allow));
    assert(doc.tokens[0].c == 2 && doc.validation_flags == 3);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [2];
    assert(!goose_wire_ubjson::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && out.len == 1);
}
fn malformed() {
    negative("", goose_wire_error::Category.UnexpectedEnd, 0);
    negative("NN", goose_wire_error::Category.UnexpectedEnd, 2);
    negative("ZNT", goose_wire_error::Category.Syntax, 2);
    negative("!", goose_wire_error::Category.Syntax, 0);
    negative("[}", goose_wire_error::Category.Syntax, 1);
    negative("{i\x00}", goose_wire_error::Category.Syntax, 3);
    negative("{Si\x00T}", goose_wire_error::Category.Syntax, 1);
    negative("{i\x01aTi\x01aF}", goose_wire_error::Category.DuplicateField, 5);
    negative("{$Z#i\x02i\x00i\x00", goose_wire_error::Category.DuplicateField, 8);
    negative("[$i]", goose_wire_error::Category.Syntax, 3);
    negative("[$]#i\x00", goose_wire_error::Category.Syntax, 2);
    negative("[$?#i\x00", goose_wire_error::Category.Syntax, 2);
    negative("[#i\x01$i", goose_wire_error::Category.Syntax, 4);
    negative("[#i\x00]", goose_wire_error::Category.Syntax, 4);
    negative("{#i\x00}", goose_wire_error::Category.Syntax, 4);
    negative("[#i\x02T]", goose_wire_error::Category.Syntax, 5);
    negative("[$T#i\x01T", goose_wire_error::Category.Syntax, 6);
    negative("{#i\x01i\x01x", goose_wire_error::Category.UnexpectedEnd, 7);
    negative("[$I#i\x02\x00\x01\x80", goose_wire_error::Category.UnexpectedEnd, 9);
    negative("[#i\xFF", goose_wire_error::Category.InvalidLength, 3);
    negative("[#I\xFF\xFF", goose_wire_error::Category.InvalidLength, 3);
    negative("Sl\x80\x00\x00\x00", goose_wire_error::Category.InvalidLength, 2);
    negative("SL\x80\x00\x00\x00\x00\x00\x00\x00", goose_wire_error::Category.InvalidLength, 2);
    negative("Si\xFF", goose_wire_error::Category.InvalidLength, 2);
    negative("Sd", goose_wire_error::Category.Syntax, 1);
    negative("[#H", goose_wire_error::Category.Syntax, 2);
    negative("C\x80", goose_wire_error::Category.InvalidText, 1);
    negative("{i\x02\xC0\x80Z}", goose_wire_error::Category.InvalidText, 3);
    negative("Si\x03\xED\xA0\x80", goose_wire_error::Category.InvalidText, 3);
    negative("Si\x04abc", goose_wire_error::Category.UnexpectedEnd, 6);
    negative("Hi\x00", goose_wire_error::Category.Syntax, 3);
    negative("Hi\x02+1", goose_wire_error::Category.Syntax, 3);
    negative("Hi\x0201", goose_wire_error::Category.Syntax, 3);
    negative("Hi\x031e-", goose_wire_error::Category.Syntax, 3);
    negative("Hi\x031. ", goose_wire_error::Category.Syntax, 3);
    negative("Hi\x03NaN", goose_wire_error::Category.Syntax, 3);
    negative("d\x7F\x80\x00\x00", goose_wire_error::Category.Range, 0);
    negative("D\xFF\xF8\x00\x00\x00\x00\x00\x00", goose_wire_error::Category.Range, 0);
    negative("[$Z#L\x7F\xFF\xFF\xFF\xFF\xFF\xFF\xFF", goose_wire_error::Category.LimitExceeded, 0);
}
fn limit(input: const u8[:], limits: goose_wire_model::Limits) {
    var ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_ubjson::parse_document(input, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    rejected(doc, ws);
}
fn declared_sizes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_ubjson::Parser {};
    for input in ["[#i\x02TF", "[$S#i\x02i\x00i\x00", "[$H#i\x02i\x010i\x011",
                  "[$[#i\x02]]", "{$N#i\x01i\x00", "{$D#i\x01i\x00\x00\x00\x00\x00\x00\x00\x00\x00"] {
        let prefix = if input[1] == '$' { 6 } else { 4 };
        assert(goose_wire_workspace::reset(ws)); ws.limits.input_bytes = input.len as u64 - 1;
        assert(goose_wire_ubjson::begin(p, doc, ws));
        assert(goose_wire_ubjson::feed(p, input[..prefix], false, doc, ws).status == goose_wire_ubjson::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
        rejected(doc, ws);
        assert(goose_wire_workspace::reset(ws)); ws.limits.input_bytes++;
        assert(goose_wire_ubjson::parse_document(input, doc, ws));
    }
    limit("{$N#L\x7f\xff\xff\xff\xff\xff\xff\xff", goose_wire_model::Limits { members: 0xFFFFFFFFFFFFFFFF, input_bytes: 0xFFFFFFFFFFFFFFFF });
    for input in ["Si\x04abcd", "Hi\x041234", "[$U#i\x04abcd", "{$N#i\x01i\x04abcd"] {
        assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
        assert(goose_wire_ubjson::parse_document(input, doc, ws));
        let exact = ws.accounting.peak_result_bytes;
        assert(goose_wire_workspace::reset(ws)); ws.limits.result_bytes = exact - 1;
        assert(goose_wire_ubjson::begin(p, doc, ws));
        assert(goose_wire_ubjson::feed(p, input[..(input.len - 4)], false, doc, ws).status == goose_wire_ubjson::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
        rejected(doc, ws);
        assert(goose_wire_workspace::reset(ws)); ws.limits.result_bytes = exact;
        assert(goose_wire_ubjson::parse_document(input, doc, ws));
    }
}
fn limits_and_reuse() {
    limit("[[]]", goose_wire_model::Limits { depth: 1 });
    limit("[$U#i\x02ab", goose_wire_model::Limits { elements: 1 });
    limit("[$Z#i\x04", goose_wire_model::Limits { result_bytes: 239 });
    limit("[TT]", goose_wire_model::Limits { elements: 1 });
    limit("{i\x00Z}", goose_wire_model::Limits { members: 0 });
    limit("{$T#i\x01i\x00", goose_wire_model::Limits { members: 0 });
    limit("{i\x01aTi\x01bF}", goose_wire_model::Limits { key_work: 1 });
    limit("[Z]", goose_wire_model::Limits { scratch_bytes: 29 });
    limit("Si\x02hi", goose_wire_model::Limits { input_bytes: 4 });
    limit("Si\x02hi", goose_wire_model::Limits { string_bytes: 1 });
    limit("Hi\x0212", goose_wire_model::Limits { numeric_bytes: 1 });
    limit("[$T#i\x05", goose_wire_model::Limits { work: 9 });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_ubjson::Parser {};
    var keepalive: u8[>..<] = ['Z'];
    assert(goose_wire_ubjson::write_noop(keepalive, ws) && keepalive == "ZN");
    assert(ws.accounting.output_bytes == 1 && ws.accounting.result_bytes == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::begin(p, doc, ws));
    assert(goose_wire_ubjson::feed(p, "[T", false, doc, ws).status == goose_wire_ubjson::Status.NeedInput);
    p.exact = false;
    assert(goose_wire_ubjson::feed(p, "]T", true, doc, ws).status == goose_wire_ubjson::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws) && goose_wire_ubjson::begin(p, doc, ws));
    assert(goose_wire_ubjson::feed(p, "{i\x01a", false, doc, ws).status == goose_wire_ubjson::Status.NeedInput);
    ws.name_binding++;
    let changed = goose_wire_ubjson::feed(p, "Z}", true, doc, ws);
    assert(changed.status == goose_wire_ubjson::Status.Error && changed.consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::begin(p, doc, ws));
    assert(goose_wire_ubjson::feed(p, "[T", false, doc, ws).status == goose_wire_ubjson::Status.NeedInput);
    var stale = p;
    assert(goose_wire_ubjson::feed(p, "Si\x02x", false, doc, ws).status == goose_wire_ubjson::Status.NeedInput);
    assert(goose_wire_ubjson::feed(stale, "]", true, doc, ws).status == goose_wire_ubjson::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws)); ws.limits.input_bytes = 21;
    assert(goose_wire_ubjson::begin(p, doc, ws));
    assert(goose_wire_ubjson::feed(p, "[$L#i\x02", false, doc, ws).status == goose_wire_ubjson::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_ubjson::begin(p, doc, ws));
    assert(goose_wire_ubjson::feed(p, "[Si\x03ab", false, doc, ws).status == goose_wire_ubjson::Status.NeedInput);
    assert(!goose_wire_ubjson::cancel(p, doc, ws) && ws.state == goose_wire_model::State.Cancelled);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_cancellation(ws, 1));
    assert(!goose_wire_ubjson::parse_document("[Si\x03abc]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled);
    rejected(doc, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::parse_document("[Si\x03abc]", doc, ws));
    let root = goose_wire_tape::root(doc);
    var out: u8[>..<] = [42, 99];
    for i in 0..6 {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = goose_wire_model::Limits {};
        if i == 0 { ws.limits.output_bytes = 9; }
        if i == 1 { ws.limits.result_bytes = 9; }
        if i == 2 { ws.limits.string_bytes = 2; }
        if i == 3 { ws.limits.depth = 0; }
        if i == 4 { ws.limits.elements = 0; }
        if i == 5 { assert(goose_wire_workspace::configure_test_cancellation(ws, 1)); }
        assert(!goose_wire_ubjson::write_value(root, out, ws));
        assert(out.len == 2 && out[0] == 42 && out[1] == 99 && ws.accounting.result_bytes == 0);
        assert(ws.error.category == (if i == 5 { goose_wire_error::Category.Cancelled } else { goose_wire_error::Category.LimitExceeded }));
        clean(ws);
    }
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::parse_document("T", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_ubjson::write_value(root, out, ws) && ws.error.category == goose_wire_error::Category.APIState);
}
fn model_projection() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 3, 7));
    assert(goose_wire_encode::identity(doc, ws, 0, "Record", ""));
    assert(goose_wire_encode::text(doc, ws, "x"));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0));
    assert(goose_wire_encode::character(doc, ws, 0x20AC));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::text(doc, ws, "b"));
    assert(goose_wire_encode::bytes(doc, ws, "N\xFF"));
    assert(goose_wire_encode::text(doc, ws, "n"));
    let variant = goose_wire_encode::position(doc);
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::VARIANT_TUPLE, true, 3, 0));
    assert(goose_wire_encode::identity(doc, ws, variant, "Numbers", "Wide"));
    assert(goose_wire_encode::unsigned(doc, ws, goose_wire_model::U128, goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF }));
    assert(goose_wire_encode::signed128(doc, ws, goose_wire_integer::Int128 { 0, 0x8000000000000000 }));
    assert(goose_wire_encode::scalar(doc, ws, goose_wire_model::F32, 0x7F800000, 0));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::write_value(goose_wire_tape::root(doc), out, ws));
    assert(out == "{#i\x03i\x01xSi\x03\xE2\x82\xACi\x01b[$U#i\x02N\xFFi\x01n{#i\x01i\x04Wide[#i\x03Hi\x27340282366920938463463374607431768211455Hi\x28-170141183460469231731687303715884105728Z");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ubjson::parse_document(out, doc, ws));
    assert(doc.tokens[0].kind == goose_wire_model::MAP && doc.tokens[8].kind == goose_wire_model::SEQUENCE);
    assert(doc.tokens[9].kind == goose_wire_model::DECIMAL && doc.tokens[10].b == 40 && doc.tokens[11].kind == goose_wire_model::NULL);
}
struct Sink { bytes: u8[..128] = [], fail: i64 = -1, blocked: bool = false }
fn poll(sink: Sink&, offered: const u8[:]) -> goose_wire_stream::SinkPoll {
    if !sink.blocked { sink.blocked = true; return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    sink.bytes.push(offered[0]);
    return goose_wire_stream::SinkPoll { 1, if sink.fail == sink.bytes.len { goose_wire_stream::PollStatus.Error } else { goose_wire_stream::PollStatus.WouldBlock } };
}
fn streaming() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_ubjson::Parser {};
    let data = "{#i\x02i\x01x[$U#i\x03N\xFF]i\x01y[$S#i\x02i\x03abcI\x00\x03\xE2\x82\xAC";
    // Both values are arrays, so the reference encoder also optimizes the
    // outer object with $[ and omits the two opening array markers.
    let expected = "{$[#i\x02i\x01x$U#i\x03N\xFF]i\x01y$S#i\x02i\x03abci\x03\xE2\x82\xAC";
    assert(goose_wire_ubjson::begin(p, doc, ws));
    var one: u8[1] = [0];
    for byte in data {
        one[0] = byte;
        let read = goose_wire_ubjson::feed(p, one, false, doc, ws);
        assert(read.consumed == 1 && read.status == goose_wire_ubjson::Status.NeedInput);
        one[0] = 0;
    }
    assert(goose_wire_ubjson::feed(p, [], true, doc, ws).status == goose_wire_ubjson::Status.ValueComplete);
    assert(doc.bytes == "xN\xFF]yabc\xE2\x82\xAC");
    var w = goose_wire_ubjson::Writer {};
    for mode in 0..4 {
        assert(goose_wire_workspace::reset(ws));
        var sink = Sink { fail: if mode == 1 { 15 } else { -1 } };
        var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
        assert(goose_wire_ubjson::begin_write(w, goose_wire_tape::root(doc), ws));
        var result = goose_wire_ubjson::drain(w, doc, ws, lease, poll);
        assert(result == goose_wire_stream::DrainStatus.NeedOutput);
        if mode == 2 {
            assert(!goose_wire_ubjson::cancel(w, ws) && ws.error.category == goose_wire_error::Category.Cancelled);
        } else if mode == 3 {
            goose_wire_stream::retire(lease);
            assert(goose_wire_ubjson::drain(w, doc, ws, lease, poll) == goose_wire_stream::DrainStatus.Error);
            assert(ws.error.category == goose_wire_error::Category.APIState && sink.bytes.len == 0);
        } else {
            while result == goose_wire_stream::DrainStatus.NeedOutput { result = goose_wire_ubjson::drain(w, doc, ws, lease, poll); }
            if mode == 1 {
                assert(result == goose_wire_stream::DrainStatus.Error && ws.error.category == goose_wire_error::Category.IO);
                assert(sink.bytes == expected[..15] && w.progress.bytes_written == 15);
            } else {
                assert(result == goose_wire_stream::DrainStatus.Complete && sink.bytes == expected);
                assert(ws.accounting.output_bytes == expected.len as u64 && w.progress.bytes_written == expected.len as u64);
            }
        }
        clean(ws);
        assert(ws.accounting.result_bytes == 0);
    }
}
fn main() {
    declared_sizes();
    interoperability();
    values();
    malformed();
    limits_and_reuse();
    model_projection();
    streaming();
    print("UBJSON draft 12 reference, split, malformed, limit, model and backpressure cases passed");
}
