namespace goose_wire_avro;
import std;
import binary;
import avro_schema;
import avro_binary;
import model;
import error;
import workspace;
import tape;
import json_format;
import unicode;
import integer;
import number;
import name_index;

// Avro JSON: bytes/fixed map each unsigned byte to a Unicode scalar, not
// base64 or UTF-8. Union labels are fullnames and null is never wrapped.
// https://avro.apache.org/docs/1.12.0/specification/#json-encoding
// The default tape projection keeps the same union discriminator and native
// BYTES/float/integer tokens. Model optionals can select a nullable branch
// with SOME or NONE. Defaults are an untagged *schema* grammar, not data.
enum Encoding { Binary, JSON, SingleObject }
struct Options { encoding: Encoding = Encoding.Binary, unwrap_nullable: bool = false }
enum Source { Tape, JsonData, DefaultValue }
struct Writer { source: Source = Source.Tape, json: bool = false, unwrap_nullable: bool = false }
fn mismatch(ws: goose_wire_workspace::DecodeWorkspace&, msg: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, msg);
}
fn integer_value(d: goose_wire_tape::DocumentOwner&, i: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let token = d.tokens[i];
    if token.kind == goose_wire_model::DECIMAL {
        if !goose_wire_number::admit_bytes(0, token.b, ws, i) { return 0, false; }
        if token.b <= 20 {
            let number, valid = goose_wire_integer::parse_signed_decimal(payload(d, i));
            let n, ok = goose_wire_integer::to_i64(number);
            if valid && ok { return n, true; }
        }
    } else if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let n, ok = goose_wire_integer::to_i64(goose_wire_integer::Int128 { token.a, token.b });
        if ok { return n, true; }
    } else if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        if token.b == 0 && token.a <= 0x7FFFFFFFFFFFFFFF { return token.a as i64, true; }
    } else { return 0, mismatch(ws, "expected signed Avro integer"); }
    return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "out of range or nonintegral Avro integer");
}
fn float_value(d: goose_wire_tape::DocumentOwner&, i: u32, narrow: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    let token = d.tokens[i];
    if token.kind == goose_wire_model::DECIMAL {
        if narrow {
            let v, ok = goose_wire_number::parse_f32(payload(d, i), ws);
            return binary::bits_of_f32(v), ok;
        }
        let v, ok = goose_wire_number::parse_f64(payload(d, i), ws);
        return binary::bits_of_f64(v), ok;
    }
    if token.kind == goose_wire_model::TEXT {
        let text = payload(d, i);
        if text == "NaN" { return if narrow { 0x7FC00000 } else { 0x7FF8000000000000 }, true; }
        if text == "Infinity" { return if narrow { 0x7F800000 } else { 0x7FF0000000000000 }, true; }
        if text == "-Infinity" { return if narrow { 0xFF800000 } else { 0xFFF0000000000000 }, true; }
    } else if token.kind == goose_wire_model::F32 {
        if narrow { return token.a, true; }
        return binary::bits_of_f64(binary::f32_of_bits(token.a as u32)), true;
    } else if token.kind == goose_wire_model::F64 {
        if !narrow { return token.a, true; }
        let v = binary::f64_of_bits(token.a) as! f32;
        if binary::bits_of_f64(v) != token.a { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "lossy double to float conversion"); }
        return binary::bits_of_f32(v), true;
    } else if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::U128 {
        let v, ok = integer_value(d, i, ws);
        if !ok { return 0, false; }
        // Datum writers never silently narrow a Model integer. IEEE rounding
        // across types is permitted separately by Avro reader promotion.
        let magnitude = goose_wire_integer::magnitude(goose_wire_integer::from_i64(v)).lo;
        let precision = if narrow { 24 } else { 53 };
        if magnitude != 0 && 64 - clz(magnitude) - ctz(magnitude) > precision {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "lossy integer to floating conversion");
        }
        if narrow { return binary::bits_of_f32(v), true; }
        return binary::bits_of_f64(v), true;
    }
    return 0, mismatch(ws, "expected Avro floating-point number");
}
fn json_float(out: u8[>..<]&, bits: u64, narrow: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var text: u8[..128] = [];
    let finite = if narrow { goose_wire_number::append_f32(text, binary::f32_of_bits(bits as u32)) }
        else { goose_wire_number::append_f64(text, binary::f64_of_bits(bits)) };
    if finite { return emit(out, text, ws); }
    let negative = if narrow { bits >> 31 != 0 } else { bits >> 63 != 0 };
    let nan = if narrow { bits & 0x7FFFFF != 0 } else { bits & 0xFFFFFFFFFFFFF != 0 };
    if nan {
        if bits != (if narrow { 0x7FC00000 } else { 0x7FF8000000000000 }) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "Avro JSON cannot retain a NaN payload or sign");
        }
        return emit(out, "\"NaN\"", ws);
    }
    return emit(out, if negative { "\"-Infinity\"" } else { "\"Infinity\"" }, ws);
}
fn json_bytes(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !emit(out, "\"", ws) { return false; }
    let digits = "0123456789abcdef";
    var start: i64 = 0;
    for c, pos in text {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if c >= 0x20 && c < 0x7F && c != '"' && c != '\\' { continue; }
        let escape: u8[6] = ['\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]];
        if !emit(out, text[start..pos], ws) || !emit(out, escape, ws) { return false; }
        start = pos + 1;
    }
    return emit(out, text[start..], ws) && emit(out, "\"", ws);
}
fn write_string_bytes(t: Type, text: const u8[:], json: bool, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if t.kind == Kind.Fixed && t.size != text.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "incorrect Avro fixed size"); }
    if !goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes, 0, "Avro string limit") || !logical_bytes(t, text, ws) { return false; }
    if json {
        if t.kind == Kind.String { return emit_string(text, out, ws); }
        return json_bytes(out, text, ws);
    }
    if t.kind == Kind.Fixed { return emit(out, text, ws); }
    return put_bytes(out, text, ws);
}
fn write_octets(t: Type, text: const u8[:], json: bool, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    defer assert(release_frame(ws, saved));
    var converted: u8[>..<] = [];
    // ASCII is already the Avro byte representation; only materialize
    // a conversion if a multibyte scalar actually occurs.
    var prefix: i64 = 0;
    while prefix < text.len && text[prefix] < 128 {
        if !goose_wire_workspace::work(ws, 1, prefix as u64) { return false; }
        prefix++;
    }
    if prefix == text.len { return write_string_bytes(t, text, json, out, ws); }
    if !goose_wire_workspace::admit_extent(ws, 0, prefix as u64, ws.limits.string_bytes, 0, "Avro string limit") ||
       !goose_wire_workspace::reserve(ws, prefix as u64, 0) || !copy_chunks(converted, text[..prefix], ws) { return false; }
    var pos = prefix;
    while pos < text.len {
        if !goose_wire_workspace::admit_extent(ws, converted.len as u64, 1, ws.limits.string_bytes, pos as u64, "Avro string limit") ||
           !goose_wire_workspace::work(ws, 1, pos as u64) || !goose_wire_workspace::reserve(ws, 1, pos as u64) { return false; }
        let cp, end, ok = goose_wire_unicode::scan_scalar(text, pos);
        if !ok || cp > 255 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, pos as u64, "Avro byte code point exceeds 255"); }
        converted.push(cp as u8); pos = end;
    }
    return write_string_bytes(t, converted, json, out, ws);
}
fn nullable(s: Schema&, t: Type) -> i64 {
    if t.kind != Kind.Union || t.count != 2 { return -1; }
    if s.types[s.entries[t.start].target].kind == Kind.Null { return 1; }
    if s.types[s.entries[t.start + 1].target].kind == Kind.Null { return 0; }
    return -1;
}
fn is_null(kind: u8) -> bool {
    return kind == goose_wire_model::NULL || kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT;
}
fn add_key(ws: goose_wire_workspace::DecodeWorkspace&, idx: u32) -> bool {
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0) { return false; }
    ws.indices.push(idx); return true;
}
fn step_path(ws: goose_wire_workspace::DecodeWorkspace&, key: const u8[:], index: i64 = -1) -> bool {
    if ws.path.len >= 128 { return true; }
    if !goose_wire_workspace::reserve(ws, storage_size(goose_wire_error::Segment { goose_wire_error::SegmentKind.Field }), 0) { return false; }
    var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field };
    if index < 0 { goose_wire_error::set_excerpt(segment, key); }
    else { segment.kind = goose_wire_error::SegmentKind.Index; segment.id = index as u64; }
    ws.path.push(segment);
    return true;
}
recursive fn write_union(s: Schema&, t: Type, d: goose_wire_tape::DocumentOwner&, i: u32, mode: Writer, depth: u32,
                         out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = d.tokens[i];
    var pos: i64 = -1;
    var child = i;
    if is_null(token.kind) { pos = find_entry(s, t, "null", false, ws); }
    else if mode.source == Source.DefaultValue {
        // 1.12: union defaults use the first matching branch, not necessarily
        // branch zero. Only candidate mismatches are recoverable. Never erase
        // resource exhaustion, cancellation, malformed schema or API errors.
        for n in t.count {
            if !goose_wire_workspace::begin_candidate(ws, 0) { return false; }
            let saved = goose_wire_workspace::mark(ws);
            let start = out.len;
            if !put_long(out, n, ws) { return false; }
            if encode_node(s, s.entries[t.start + n].target, d, i, mode, depth + 1, out, ws) { return true; }
            if (!goose_wire_error::candidate_mismatch(ws.error.category) && ws.error.category != goose_wire_error::Category.UnknownField) ||
               !goose_wire_workspace::restore(ws, saved) { return false; }
            out.resize(start, 0);
            goose_wire_error::clear(ws.error); ws.accounting.error_detail_bytes = 0; ws.state = goose_wire_model::State.Active;
        }
    } else if token.kind == goose_wire_model::VARIANT_NEWTYPE || token.kind == goose_wire_model::VARIANT_STRUCT || token.kind == goose_wire_model::VARIANT_TUPLE {
        let ann, ok = goose_wire_tape::annotation(goose_wire_tape::ValueRef { d, d.epoch, i }, ws);
        if !ok { return mismatch(ws, "Avro union variant requires a name"); }
        pos = find_entry(s, t, d.bytes[(ann.variant_offset as i64)..((ann.variant_offset + ann.variant_length) as i64)], false, ws);
        if token.kind == goose_wire_model::VARIANT_NEWTYPE { child++; }
    } else if (mode.unwrap_nullable || token.kind == goose_wire_model::SOME) && nullable(s, t) != -1 {
        pos = nullable(s, t);
        if token.kind == goose_wire_model::SOME { child++; }
    } else if goose_wire_model::associative(token.kind) && token.c == 1 && d.tokens[i + 1].kind == goose_wire_model::TEXT {
        pos = find_entry(s, t, payload(d, i + 1), false, ws); child += 2;
    }
    if pos < 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.NoMatchingVariant, 0, "expected selected Avro union branch"); }
    let branch = s.entries[t.start + pos];
    let null_branch = s.types[branch.target].kind == Kind.Null;
    if null_branch != is_null(token.kind) { return mismatch(ws, "null union branch must be bare null"); }
    // A bare null and an unwrapped nullable payload have no discriminator
    // object on the tape. JSON still writes the non-null wrapper.
    let wrapper = !null_branch && (mode.json || !mode.unwrap_nullable || nullable(s, t) < 0);
    if wrapper {
        if !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, 0, "union wrapper member limit") ||
           !goose_wire_workspace::admit_depth(ws, depth, 1, 0) { return false; }
        ws.accounting.max_depth = max(ws.accounting.max_depth, depth + 1);
    }
    if mode.json {
        if !null_branch && (!emit(out, "{", ws) || !emit_string(name(s, branch.name), out, ws) || !emit(out, ":", ws)) { return false; }
    } else if !put_long(out, pos, ws) { return false; }
    return encode_node(s, branch.target, d, child, mode, if wrapper { depth + 1 } else { depth }, out, ws) &&
        (!mode.json || null_branch || emit(out, "}", ws));
}
fn index_record(s: Schema&, t: Type, d: goose_wire_tape::DocumentOwner&, i: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = ws.indices.len;
    if !goose_wire_workspace::reserve_array(ws, t.count as u64, 4, 0) { return false; }
    for pos in t.count {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        ws.indices.push(ABSENT);
    }
    var key = i + 1;
    while key < d.tokens[i].next {
        if d.tokens[key].kind != goose_wire_model::TEXT { return mismatch(ws, "record keys must be text"); }
        let ordinal = find_entry(s, t, payload(d, key), false, ws);
        if ordinal == -1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, 0, "unknown Avro record field"); }
        if ws.indices[start + ordinal] != ABSENT { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "duplicate Avro record field"); }
        ws.indices[start + ordinal] = key + 1;
        key = d.tokens[key + 1].next;
    }
    return true;
}
recursive fn write_record(s: Schema&, t: Type, d: goose_wire_tape::DocumentOwner&, i: u32, mode: Writer, depth: u32,
                          out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = d.tokens[i];
    if !goose_wire_model::associative(token.kind) { return mismatch(ws, "Avro record requires named fields"); }
    if !goose_wire_workspace::admit_extent(ws, 0, t.count as u64, ws.limits.members, 0, "record field limit") ||
       !goose_wire_workspace::admit_extent(ws, 0, token.c, ws.limits.members, 0, "record field limit") { return false; }
    if mode.json && !emit(out, "{", ws) { return false; }
    var j = i + 1; var matched: u64 = 0;
    let frame = goose_wire_workspace::mark(ws);
    defer assert(release_frame(ws, frame));
    var indexed = false;
    for entry, n in s.entries[t.start..t.start + t.count] {
        let label = name(s, entry.name);
        var child = ABSENT;
        // Generated records and Avro tapes normally arrive in schema order.
        if indexed { child = ws.indices[frame.indices + n]; }
        else if j < token.next && d.tokens[j].kind == goose_wire_model::TEXT && equal_name(payload(d, j), label, ws) { child = j + 1; }
        else if t.count > 8 {
            if !index_record(s, t, d, i, ws) { return false; }
            indexed = true; child = ws.indices[frame.indices + n];
        }
        else { child = field(d, i, label, ws); }
        let saved = goose_wire_workspace::mark(ws);
        defer assert(release_frame(ws, saved));
        if !step_path(ws, label) { return false; }
        if child != ABSENT { matched++; j = d.tokens[child].next; }
        else if mode.source == Source.DefaultValue { child = entry.default_token; }
        if child == ABSENT { return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "Avro record field is required even with a reader default"); }
        if mode.json && (n > 0 && !emit(out, ",", ws) || !emit_string(label, out, ws) || !emit(out, ":", ws)) { return false; }
        if !encode_node(s, entry.target, d, child, mode, depth + 1, out, ws) { return false; }
    }
    if matched != token.c { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, 0, "extra or duplicate Avro record field"); }
    return !mode.json || emit(out, "}", ws);
}
recursive fn write_collection(s: Schema&, t: Type, d: goose_wire_tape::DocumentOwner&, i: u32, mode: Writer, depth: u32,
                              out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = d.tokens[i]; let map = t.kind == Kind.Map;
    if map && !goose_wire_model::associative(token.kind) || !map && !goose_wire_json::sequence_kind(token.kind) { return mismatch(ws, "wrong collection kind"); }
    if !goose_wire_workspace::admit_extent(ws, 0, token.c, if map { ws.limits.members } else { ws.limits.elements }, 0, "collection limit") { return false; }
    let saved = goose_wire_workspace::mark(ws);
    defer assert(release_frame(ws, saved));
    if mode.json {
        if !emit(out, if map { "{" } else { "[" }, ws) { return false; }
    } else if token.c != 0 && !put_long(out, token.c as i64, ws) { return false; }
    var j = i + 1;
    for idx in token.c as i64 {
        if mode.json && idx != 0 && !emit(out, ",", ws) { return false; }
        if map {
            if d.tokens[j].kind != goose_wire_model::TEXT { return mismatch(ws, "map keys must be strings"); }
            if !add_key(ws, j) || !write_string_bytes(Type { Kind.String }, payload(d, j), mode.json, out, ws) || mode.json && !emit(out, ":", ws) { return false; }
            j++;
        }
        let path = goose_wire_workspace::mark(ws);
        if map { if !step_path(ws, payload(d, j - 1)) { return false; } }
        else if !step_path(ws, "", idx) { return false; }
        if !encode_node(s, t.item, d, j, mode, depth + 1, out, ws) || !release_frame(ws, path) { return false; }
        j = d.tokens[j].next;
    }
    if map && !goose_wire_name_index::check(d, ws, saved.indices, ws.indices.len, 0) { return false; }
    if mode.json { return emit(out, if map { "}" } else { "]" }, ws); }
    return put_long(out, 0, ws);
}
recursive fn encode_node(s: Schema&, id: u32, d: goose_wire_tape::DocumentOwner&, idx: u32, mode: Writer, depth: u32,
                         out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !admit_level(depth, ws) { return false; }
    let t = s.types[id];
    if t.kind == Kind.Record || t.kind == Kind.Map || t.kind == Kind.Array {
        if !goose_wire_workspace::admit_depth(ws, depth, 1, 0) { return false; }
        ws.accounting.max_depth = max(ws.accounting.max_depth, depth + 1);
    }
    var i = idx;
    while d.tokens[i].kind == goose_wire_model::NEWTYPE {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        i++;
    }
    let token = d.tokens[i];
    if t.kind == Kind.Union { return write_union(s, t, d, i, mode, depth, out, ws); }
    if t.kind == Kind.Record { return write_record(s, t, d, i, mode, depth, out, ws); }
    if t.kind == Kind.Map || t.kind == Kind.Array { return write_collection(s, t, d, i, mode, depth, out, ws); }
    if t.kind == Kind.Null {
        if !is_null(token.kind) { return mismatch(ws, "expected null"); }
        return !mode.json || emit(out, "null", ws);
    }
    if t.kind == Kind.Boolean {
        if token.kind != goose_wire_model::BOOL { return mismatch(ws, "expected boolean"); }
        if mode.json { return emit(out, if token.a == 1 { "true" } else { "false" }, ws); }
        return put_le(out, token.a, 1, ws);
    }
    if t.kind == Kind.Int || t.kind == Kind.Long {
        let n, valid = integer_value(d, i, ws);
        if !valid || !logical_integer(t, n, ws) { return false; }
        if t.kind == Kind.Int && (n < -2147483648 || n > 2147483647) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "Avro int out of range"); }
        if mode.json { var temp: u8[..20] = []; format(temp, n); return emit(out, temp, ws); }
        return put_long(out, n, ws);
    }
    if t.kind == Kind.Float || t.kind == Kind.Double {
        let narrow = t.kind == Kind.Float;
        let bits, valid = float_value(d, i, narrow, ws);
        if !valid { return false; }
        if mode.json { return json_float(out, bits, narrow, ws); }
        return put_le(out, bits, if narrow { 4 } else { 8 }, ws);
    }
    if t.kind == Kind.Enum {
        var n: i64 = -1;
        if token.kind == goose_wire_model::VARIANT_UNIT {
            let ann, ok = goose_wire_tape::annotation(goose_wire_tape::ValueRef { d, d.epoch, i }, ws);
            if !ok { return mismatch(ws, "Avro enum requires a symbol"); }
            n = find_entry(s, t, d.bytes[(ann.variant_offset as i64)..((ann.variant_offset + ann.variant_length) as i64)], false, ws);
        } else if token.kind == goose_wire_model::TEXT { n = find_entry(s, t, payload(d, i), false, ws); }
        if n == -1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, "unknown Avro enum symbol"); }
        if mode.json { return emit_string(name(s, s.entries[t.start + n].name), out, ws); }
        return put_long(out, n, ws);
    }
    if t.kind == Kind.String {
        if token.kind == goose_wire_model::CHAR {
            var utf8: u8[..4] = [];
            if !goose_wire_unicode::append_scalar(utf8, token.a as u32) { return mismatch(ws, "invalid Avro character"); }
            return write_string_bytes(t, utf8, mode.json, out, ws);
        }
        if token.kind != goose_wire_model::TEXT { return mismatch(ws, "expected Avro string"); }
    } else if token.kind == goose_wire_model::TEXT {
        return write_octets(t, payload(d, i), mode.json, out, ws);
    } else if token.kind != goose_wire_model::BYTES { return mismatch(ws, "expected Avro bytes"); }
    return write_string_bytes(t, payload(d, i), mode.json, out, ws);
}
// Nested encoder frames release path/key workspaces, not the growing binary
// spool. Only the outermost owner (or a rejected candidate) releases that.
fn release_frame(ws: goose_wire_workspace::DecodeWorkspace&, saved: goose_wire_workspace::Mark) -> bool {
    var frame = saved;
    let spool_bytes = ws.accounting.scratch_components.byte_spool;
    frame.scratch_bytes += spool_bytes - frame.components.byte_spool;
    frame.components.byte_spool = spool_bytes;
    return goose_wire_workspace::restore(ws, frame);
}
fn spool(s: Schema&, id: u32, d: goose_wire_tape::DocumentOwner&, idx: u32, source: Source,
         out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, unwrap: bool = false, depth: u32 = 0) -> bool {
    let prior = ws.output_is_scratch; ws.output_is_scratch = true;
    defer ws.output_is_scratch = prior;
    return encode_node(s, id, d, idx, Writer { source: source, unwrap_nullable: unwrap }, depth, out, ws);
}
fn build_schema(input: const u8[:], s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var d = goose_wire_tape::DocumentOwner {};
    defer assert(goose_wire_tape::reset(d, ws));
    if !read_json(input, d, ws) || !schema_storage(s, input.len as u64, ws) || !copy_chunks(s.source, input, ws) { return false; }
    let id, ok = compile_node(s, d, 0, Span {}, 0, ws);
    if !ok { return false; }
    let fp, valid = fingerprint64(s.canonical, ws);
    if !valid { return false; }
    s.fingerprint = fp;
    // Validate every field default before publication. Cache its binary form
    // so projections never retain JSON documents or reparse the schema.
    var temp: u8[>..<] = [];
    for pos in s.entries.len {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let entry = s.entries[pos];
        if entry.default_token == ABSENT { continue; }
        let saved = goose_wire_workspace::mark(ws);
        defer assert(goose_wire_workspace::restore(ws, saved));
        temp.resize(0, 0);
        if !spool(s, entry.target, d, entry.default_token, Source.DefaultValue, temp, ws) || !schema_storage(s, temp.len as u64, ws) { return false; }
        let at = s.defaults.len;
        if !copy_chunks(s.defaults, temp, ws) { return false; }
        s.entries[pos].binary_default = Span { at, s.defaults.len };
    }
    s.compiled = true;
    return true;
}
fn compile_schema(input: const u8[:], s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Avro, ws.limits, 1) { return false; }
    clear_schema(s);
    if !build_schema(input, s, ws) {
        assert(goose_wire_workspace::release_result(ws, s.billed, 0));
        clear_schema(s); return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn ready(s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return s.compiled && s.types.len != 0 || goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "Avro requires a compiled schema");
}
fn write_value(root: goose_wire_tape::ValueRef, s: Schema&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Avro, ws.limits, 1) || !ready(s, ws) { return false; }
    let token, ok = goose_wire_tape::read(root, ws);
    if !ok { return false; }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    let mode = Writer { json: options.encoding == Encoding.JSON, unwrap_nullable: options.unwrap_nullable };
    if options.encoding == Encoding.SingleObject && (!emit(out, "\xC3\x01", ws) || !put_le(out, s.fingerprint, 8, ws)) ||
       !encode_node(s, 0, root.owner, root.index, mode, 0, out, ws) {
        rollback_output(out, start, before, ws); return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// Static callback binding for goose_wire_api::to_document_bytes and
// from_document_bytes. The schema is borrowed for one operation only.
struct Bound { schema: Schema&, options: Options = Options {} }
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, bound: Bound) -> bool {
    return write_value(root, bound.schema, out, ws, bound.options);
}
