namespace goose_wire_ron;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import stream;
import number;
import integer;
import unicode;
import adapters;
import ron_parse;
import ron_scalar;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace s = goose_wire_stream;

// https://docs.rs/crate/ron/0.12.3/source/src/ser/mod.rs
// Same iterative traversal for atomic array output and resumable sink capture.
// Only the latter incurs scratch proportional to the encoded document.
fn emit(out: u8[>..<]&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    if !w::admit_native_bytes(ws, out.len as u64, bytes.len as u64, at) ||
       !w::admit_output(ws, bytes.len as u64, at) || !w::reserve_result(ws, bytes.len as u64, at) { return false; }
    var i = 0;
    while i < bytes.len {
        let n = min(256, bytes.len - i);
        out.append(bytes[i..i + n]); i += n;
        if !w::cancellation_probe(ws, n as u64, at + i as u64) { return false; }
    }
    return true;
}
fn emit(out: s::CapturedWriter&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    return s::append(out, ws, bytes);
}
fn put<A>(out: A&, c: u8, ws: w::DecodeWorkspace&) -> bool {
    let bytes: u8[1] = [c];
    return emit(out, bytes, ws);
}
fn repeat_byte<A>(out: A&, c: u8, count: u64, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_extent(ws, ws.accounting.output_bytes, count, ws.limits.output_bytes, ws.accounting.output_bytes,
                        "RON output exceeds limit") { return false; }
    var left = count;
    let buf: u8[64] = [c; 64];
    while left > 0 {
        let n = min(left, 64);
        if !emit(out, buf[..(n as i64)], ws) { return false; }
        left -= n;
    }
    return true;
}
fn newline<A>(out: A&, depth: u64, indent: u32, ws: w::DecodeWorkspace&) -> bool {
    return put(out, '\n', ws) && repeat_byte(out, ' ', depth * indent as u64, ws);
}
fn write_identifier<A>(out: A&, text: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let raw, valid = identifier(text, false, true, ws, ws.accounting.output_bytes);
    return valid && (!raw || emit(out, "r#", ws)) && emit(out, text, ws);
}
fn escaped<A>(out: A&, bytes: const u8[:], delimiter: u8, binary: bool, ws: w::DecodeWorkspace&) -> bool {
    if !put(out, delimiter, ws) || !w::work(ws, bytes.len as u64, ws.accounting.output_bytes) { return false; }
    var start = 0;
    for c, i in bytes {
        if i % 128 == 127 && !w::cancellation_probe(ws, 128, ws.accounting.output_bytes) { return false; }
        if c >= 32 && c != delimiter && c != '\\' && c != 127 && (!binary || c < 128) { continue; }
        if i != start && !emit(out, bytes[start..i], ws) { return false; }
        var esc: u8[..4] = [];
        esc.push('\\');
        if c == '\\' || c == delimiter { esc.push(c); }
        else if c == 0 { esc.push('0'); }
        else if c == '\n' { esc.push('n'); }
        else if c == '\r' { esc.push('r'); }
        else if c == '\t' { esc.push('t'); }
        else {
            esc.push('x');
            esc.push(goose_wire_adapters::hex_symbol(c >> 4));
            esc.push(goose_wire_adapters::hex_symbol(c & 15));
        }
        if !emit(out, esc, ws) { return false; }
        start = i + 1;
    }
    return (bytes.len == start || emit(out, bytes[start..], ws)) && put(out, delimiter, ws);
}
fn quoted<A>(out: A&, data: const u8[:], binary: bool, raw: bool, ws: w::DecodeWorkspace&) -> bool {
    if !length_ok(data.len as u64, ws, ws.accounting.output_bytes) || binary && !put(out, 'b', ws) { return false; }
    if !raw { return escaped(out, data, '"', binary, ws); }
    // Find the *shortest* safe delimiter in one scan, including adversarial
    // strings containing many overlapping quote/hash prefixes. Invalid UTF-8
    // byte strings must be escaped even when raw output was requested.
    if !w::work(ws, data.len as u64, ws.accounting.output_bytes) { return false; }
    var hashes: u64 = 0;
    var run: u64 = 0;
    var i = 0;
    var last = 0;
    while i < data.len {
        let cp, next, valid = goose_wire_unicode::scan_scalar(data, i);
        if !valid {
            if binary { return escaped(out, data, '"', true, ws); }
            return w::fail(ws, e::Category.InvalidText, ws.accounting.output_bytes, "invalid string for RON output");
        }
        if cp == '"' { run = 1; } else if run > 0 && cp == '#' { run++; } else { run = 0; }
        hashes = max(hashes, run); i = next;
        if i - last >= 128 {
            if !w::cancellation_probe(ws, (i - last) as u64, ws.accounting.output_bytes) { return false; }
            last = i;
        }
    }
    return put(out, 'r', ws) && repeat_byte(out, '#', hashes, ws) && put(out, '"', ws) &&
           emit(out, data, ws) && put(out, '"', ws) && repeat_byte(out, '#', hashes, ws);
}
fn print_number<A>(out: A&, token: m::Token, flags: u8, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    if !w::work(ws, 1, at) { return false; }
    var buf: u8[..64] = [];
    let kind = token.kind;
    if kind == m::U8 && flags & BYTE_LITERAL != 0 {
        let data: u8[1] = [token.a as u8];
        if !put(out, 'b', ws) || !escaped(out, data, 39, true, ws) { return false; }
        return goose_wire_number::admit_bytes(0, ws.accounting.output_bytes - at, ws, at);
    }
    if kind >= m::I8 && kind <= m::I128 {
        if flags & EXPLICIT_SIGN != 0 { buf.push(if token.a == 0 && token.b == 0 { '-' } else { '+' }); }
        goose_wire_integer::append_decimal(buf, goose_wire_integer::Int128 { token.a, token.b });
    } else if kind >= m::U8 && kind <= m::U128 {
        if flags & EXPLICIT_SIGN != 0 { buf.push('+'); }
        goose_wire_integer::append_decimal(buf, goose_wire_integer::UInt128 { token.a, token.b });
    } else {
        let narrow = kind == m::F32;
        let sign: u64 = if narrow { 0x80000000 } else { 0x8000000000000000 };
        let inf: u64 = if narrow { 0x7F800000 } else { 0x7FF0000000000000 };
        let mag = token.a & (sign - 1);
        if mag >= inf {
            if token.a & sign != 0 { buf.push('-'); }
            if mag == inf { buf.append("inf"); } else { buf.append("NaN"); }
        } else if narrow && flags & INFERRED_F32 != 0 && !options.number_suffixes {
            if !goose_wire_number::append_f64(buf, binary::f32_of_bits(token.a as u32) as f64) { return false; }
        } else if !goose_wire_number::append_binary(buf, mag, token.a & sign != 0, narrow) { return false; }
    }
    if options.number_suffixes || flags & SUFFIX != 0 { buf.append(suffix(kind)); }
    return goose_wire_number::admit_bytes(0, buf.len as u64, ws, at) && emit(out, buf, ws);
}
fn data_of(doc: t::DocumentOwner&, token: m::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn write_scalar<A>(out: A&, doc: t::DocumentOwner&, token: m::Token, flags: u8, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let kind = token.kind;
    if kind == m::BOOL { return emit(out, if token.a == 0 { "false" } else { "true" }, ws); }
    if kind == m::NONE || kind == m::NULL { return emit(out, "None", ws); }
    if kind == m::UNIT || kind == m::UNIT_STRUCT { return emit(out, "()", ws); }
    if kind >= m::I8 && kind <= m::F64 { return print_number(out, token, flags, options, ws); }
    if kind == m::CHAR {
        var data: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(data, token.a as u32) { return w::fail(ws, e::Category.InvalidText, ws.accounting.output_bytes, "invalid RON char"); }
        return escaped(out, data, 39, false, ws);
    }
    if kind == m::TEXT || kind == m::BYTES {
        return quoted(out, data_of(doc, token), kind == m::BYTES, options.raw_strings || flags & RAW_STRING != 0, ws);
    }
    if kind == m::F16 {
        let wide = goose_wire_number::widen_half(token.a as u16);
        return print_number(out, m::Token { kind: m::F32, a: binary::bits_of_f32(wide) }, 0, options, ws);
    }
    if kind == m::DECIMAL {
        let data = data_of(doc, token);
        let value, valid = numeric(data, 0, ws, ws.accounting.output_bytes);
        return valid && emit(out, data, ws);
    }
    return w::fail(ws, e::Category.UnsupportedCapability, ws.accounting.output_bytes, "no native RON representation for this token");
}
fn annotation_name(value: t::ValueRef, variant: bool, ws: w::DecodeWorkspace&) -> const u8[:] {
    let annotation, ok = t::annotation(value, ws);
    if !ok { return ""; }
    let start = if variant { annotation.variant_offset } else { annotation.type_offset };
    let size = if variant { annotation.variant_length } else { annotation.type_length };
    return value.owner.bytes[(start as i64)..((start + size) as i64)];
}
fn compact_range<A>(out: A&, value: t::ValueRef, name: const u8[:], flags: u8, options: Options, ws: w::DecodeWorkspace&) -> bool, bool {
    let item = value.owner.tokens[value.index];
    if flags & RANGE_LITERAL == 0 && !options.compact_ranges { return false, true; }
    if item.kind == m::UNIT_STRUCT && name == "RangeFull" { return true, emit(out, "..", ws); }
    if item.kind != m::STRUCT || item.c < 1 || item.c > 2 { return false, true; }
    let first = value.index + 1;
    let start = data_of(value.owner, value.owner.tokens[first]) == "start";
    let end = !start || item.c == 2;
    let last = value.owner.tokens[first + 1].next;
    let inclusive = name == "RangeInclusive" || name == "RangeToInclusive";
    if name != range_name(start, end, inclusive) || !start && item.c != 1 { return false, true; }
    if !w::admit_depth(ws, ws.frames.len as u64, 1, ws.accounting.output_bytes) { return false, false; }
    let right = if start { last } else { first };
    if end {
        let key = data_of(value.owner, value.owner.tokens[right]);
        if key != "end" && !(inclusive && key == "last") { return false, true; }
    }
    for j in item.c {
        let index = if j == 0 { first + 1 } else { last + 1 };
        let kind = value.owner.tokens[index].kind;
        if kind < m::I8 || kind > m::F64 { return false, true; }
    }
    let ron = value.owner.format == m::Format.RON && value.owner.domain == m::Domain.Wire;
    if start {
        let child = value.owner.tokens[first + 1];
        if !print_number(out, child, if ron { child.flags } else { 0 }, options, ws) { return false, false; }
    }
    if !emit(out, if inclusive { "..=" } else { ".." }, ws) { return false, false; }
    if end {
        let child = value.owner.tokens[right + 1];
        if !print_number(out, child, if ron { child.flags } else { 0 }, options, ws) { return false, false; }
    }
    return true, true;
}
fn attributes<A>(out: A&, profile: u64, ws: w::DecodeWorkspace&) -> bool {
    if profile == 0 { return true; }
    if !emit(out, "#![enable(", ws) { return false; }
    var bit: u64 = 1;
    var comma = false;
    while bit <= EXPLICIT_STRUCT_NAMES {
        if profile & bit != 0 {
            if comma && !put(out, ',', ws) || !emit(out, extension_name(bit), ws) { return false; }
            comma = true;
        }
        bit <<= 1;
    }
    return emit(out, ")]\n", ws);
}
fn write_tree<A>(root: t::ValueRef, out: A&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    let top, valid = t::read(root, ws);
    if !valid { return false; }
    let ron = root.owner.format == m::Format.RON && root.owner.domain == m::Domain.Wire;
    let profile = options.extensions | (if ron { root.owner.profile } else { 0 });
    if !attributes(out, profile, ws) { return false; }
    let pretty = options.style == Style.Pretty;
    var index = root.index;
    var depth: u64 = 0;
    while index < top.next || ws.frames.len != 0 {
        if !w::work(ws, 1, ws.accounting.output_bytes) { return false; }
        var key = false;
        var flattened = false;
        if ws.frames.len > 0 {
            let f = ws.frames[ws.frames.len - 1];
            if index == f.token {
                if f.state == 0 {
                    depth--;
                    if pretty && !unary(f.kind) && f.count != 0 && (!put(out, ',', ws) || !newline(out, depth, options.indent, ws)) { return false; }
                    if !put(out, closing(f.kind), ws) { return false; }
                }
                ws.frames.pop();
                if !w::release_scratch(ws, 30, ws.accounting.output_bytes) { return false; }
                continue;
            }
            if m::associative(f.kind) && f.count % 2 == 1 {
                if !emit(out, if pretty { ": " } else { ":" }, ws) { return false; }
            } else {
                key = fields_kind(f.kind);
                if f.count > 0 && !put(out, ',', ws) { return false; }
                if pretty && !unary(f.kind) && !newline(out, depth, options.indent, ws) { return false; }
            }
            // State 2 passes an unconsumed variant unwrap through an
            // implicit Some. Other hidden frames consume the unwrap.
            flattened = f.state == 2 || f.state == 0 && (f.kind == m::VARIANT_NEWTYPE || f.kind == m::SOME) &&
                profile & UNWRAP_VARIANT_NEWTYPES != 0 && (!ron || root.owner.tokens[index].kind == m::SOME ||
                root.owner.tokens[index].flags & FLATTENED != 0 || options.extensions & UNWRAP_VARIANT_NEWTYPES != 0);
            ws.frames[ws.frames.len - 1].count++;
        }
        let item = root.owner.tokens[index];
        let kind = item.kind;
        let flags = if ron { item.flags } else { 0 as u8 };
        if !m::scalar_payload_valid(item) { return w::fail(ws, e::Category.Range, ws.accounting.output_bytes, "invalid RON scalar payload"); }
        if key {
            if kind != m::TEXT { return mismatch(ws, ws.accounting.output_bytes); }
            if !write_identifier(out, data_of(root.owner, item), ws) { return false; }
            index++; continue;
        }
        if m::associative(kind) {
            if !w::admit_extent(ws, 0, item.c, ws.limits.members, ws.accounting.output_bytes, "RON member budget exceeded") { return false; }
            if fields_kind(kind) && !check_fields(root.owner, index, ws, ws.accounting.output_bytes) { return false; }
        } else if m::compound(kind) && !unary(kind) && !w::admit_extent(ws, 0, item.c, ws.limits.elements, ws.accounting.output_bytes, "RON element budget exceeded") { return false; }
        let value = t::ValueRef { root.owner, root.epoch, index };
        var hide = flattened && paren(kind) ||
            kind == m::NEWTYPE && (profile & UNWRAP_NEWTYPES != 0 || flags & TRANSPARENT != 0);
        if kind == m::SOME && (options.extensions & IMPLICIT_SOME != 0 || flags & TRANSPARENT != 0) {
            // Explicit Some is still legal. Keep it around options to preserve
            // Some(None) and avoid a quadratic descent down chains of Some.
            let inner = root.owner.tokens[index + 1].kind;
            hide = flags & TRANSPARENT != 0 || inner != m::NONE && inner != m::SOME && inner != m::NEWTYPE && inner != m::NULL;
        }
        if flags & SOME_GROUP != 0 && kind != m::SOME {
            if !emit(out, "Some", ws) { return false; }
        } else if named_kind(kind) || kind >= m::VARIANT_UNIT && kind <= m::VARIANT_STRUCT {
            let variant = kind >= m::VARIANT_UNIT;
            let annotation = annotation_name(value, variant, ws);
            let name = if variant { annotation } else { constructor_name(annotation, ws, ws.accounting.output_bytes) };
            if ws.error.category != e::Category.None { return false; }
            if named_kind(kind) {
                let done, ok = compact_range(out, value, name, flags, options, ws);
                if !ok { return false; }
                if done { index = item.next; continue; }
            }
            if !hide && (variant || profile & EXPLICIT_STRUCT_NAMES != 0 || options.struct_names && name.len != 0) {
                if name.len == 0 { return w::fail(ws, e::Category.TypeMismatch, ws.accounting.output_bytes, "RON constructor requires an identity annotation"); }
                if !write_identifier(out, name, ws) { return false; }
                if !m::compound(kind) { index++; continue; }
            }
        }
        if m::compound(kind) {
            if kind == m::TAG { return w::fail(ws, e::Category.UnsupportedCapability, ws.accounting.output_bytes, "RON cannot encode arbitrary tags"); }
            let state: u8 = if !hide { 0 } else if kind == m::SOME && flattened { 2 } else { 1 };
            if !w::push_frame(ws, w::Frame { kind: kind, state: state, token: item.next }, ws.accounting.output_bytes) { return false; }
            if !hide {
                let open = if kind == m::SOME { "Some(" } else if kind == m::SEQUENCE { "[" } else if kind == m::MAP { "{" } else { "(" };
                if !emit(out, open, ws) { return false; }
                depth++;
            }
        } else if !hide && !write_scalar(out, root.owner, item, flags, options, ws) { return false; }
        index++;
    }
    return true;
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_operation(ws, options) { return false; }
    let start = out.len;
    let result_start = ws.accounting.result_bytes;
    let saved = w::mark(ws);
    let ok = write_tree(root, out, ws, options);
    if !w::restore(ws, saved) || !ok {
        out.resize(start, 0);
        w::release_result(ws, ws.accounting.result_bytes - result_start, 0);
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
// Drain with goose_wire_stream::drain, including partial accepts/WouldBlock.
fn prepare_output(root: t::ValueRef, out: s::CapturedWriter&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_operation(ws, options) || !s::bind(out.progress, ws) { return false; }
    let saved = w::mark(ws);
    if !write_tree(root, out, ws, options) {
        out.progress.state = ws.state;
        out.pending.resize(0, 0);
        w::restore(ws, saved);
        return false;
    }
    out.progress.length = out.pending.len;
    out.progress.state = m::State.Suspended; ws.state = m::State.Suspended;
    return true;
}
