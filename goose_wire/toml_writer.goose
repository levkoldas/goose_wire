namespace goose_wire_toml_writer;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import integer;
import unicode;
import name_index;
import toml_scalar;
import toml_scan;

fn emit(out: u8[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, bytes.len as u64, offset) ||
       !goose_wire_workspace::admit_output(ws, bytes.len as u64, offset) ||
       !goose_wire_workspace::reserve_result(ws, bytes.len as u64, offset) { return false; }
    var i = 0;
    while i < bytes.len {
        let end = i + min(256, bytes.len - i);
        out.append(bytes[i..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - i) as u64, offset + i as u64) { return false; }
        i = end;
    }
    return true;
}
fn text(out: u8[>..<]&, bytes: const u8[:], key: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    if !goose_wire_workspace::admit_extent(ws, 0, bytes.len as u64, ws.limits.string_bytes, offset, "TOML text length exceeded") ||
       !goose_wire_workspace::work(ws, bytes.len as u64, offset) { return false; }
    if key && bytes.len != 0 {
        if !goose_wire_workspace::key_work(ws, bytes.len as u64, offset) { return false; }
        var bare = true;
        for byte, i in bytes {
            if !goose_wire_toml_scan::bare(byte) { bare = false; break; }
            if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, offset) { return false; }
        }
        if bare { return emit(out, bytes, ws); }
    }
    if !emit(out, "\"", ws) { return false; }
    var start = 0;
    for byte, i in bytes {
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, offset) { return false; }
        if byte >= 32 && byte != 127 && byte != '"' && byte != '\\' { continue; }
        if i > start && !emit(out, bytes[start..i], ws) { return false; }
        var buf: u8[..4] = [];
        buf.push('\\');
        if byte == '"' || byte == '\\' { buf.push(byte); }
        else if byte == 8 { buf.push('b'); }
        else if byte == 9 { buf.push('t'); }
        else if byte == 10 { buf.push('n'); }
        else if byte == 12 { buf.push('f'); }
        else if byte == 13 { buf.push('r'); }
        else if byte == 27 { buf.push('e'); }
        else {
            buf.push('x');
            buf.push("0123456789ABCDEF"[byte >> 4]);
            buf.push("0123456789ABCDEF"[byte & 15]);
        }
        if !emit(out, buf, ws) { return false; }
        start = i + 1;
    }
    return (start == bytes.len || emit(out, bytes[start..], ws)) && emit(out, "\"", ws);
}
fn name(doc: goose_wire_tape::DocumentOwner&, index: u32, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = doc.tokens[index];
    return text(out, doc.bytes[(token.a as i64)..((token.a + token.b) as i64)], true, ws);
}
fn variant(value: goose_wire_tape::ValueRef, out: u8[>..<]&, key: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let id, ok = goose_wire_tape::annotation(value, ws);
    if !ok { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "missing TOML variant name"); }
    return text(out, value.owner.bytes[(id.variant_offset as i64)..((id.variant_offset + id.variant_length) as i64)], key, ws);
}
fn number(token: goose_wire_model::Token, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var buf: u8[..64] = [];
    if token.kind <= goose_wire_model::U128 {
        if token.kind <= goose_wire_model::I128 {
            let value = goose_wire_integer::Int128 { token.a, token.b };
            let narrow, fits = goose_wire_integer::to_i64(value);
            if !fits { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "integer exceeds signed TOML range"); }
            goose_wire_integer::append_decimal(buf, value);
        } else {
            if token.b != 0 || token.a > 0x7FFFFFFFFFFFFFFF {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "integer exceeds signed TOML range");
            }
            format_uint(buf, token.a);
        }
    } else {
        let value = if token.kind == goose_wire_model::F16 { goose_wire_number::widen_half(token.a as u16) as f64 }
            else if token.kind == goose_wire_model::F32 { binary::f32_of_bits(token.a as u32) as f64 }
            else { binary::f64_of_bits(token.a) };
        if !goose_wire_number::append_f64(buf, value) {
            if binary::bits_of_f64(value) >> 63 != 0 { buf.push('-'); }
            buf.append(if value != value { "nan" } else { "inf" });
        }
    }
    return goose_wire_number::admit_bytes(0, buf.len as u64, ws, ws.accounting.output_bytes) && emit(out, buf, ws);
}
fn scalar(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = value.owner.tokens[value.index];
    let kind = token.kind;
    if kind == goose_wire_model::BOOL { return emit(out, if token.a == 0 { "false" } else { "true" }, ws); }
    if (kind >= goose_wire_model::I8 && kind <= goose_wire_model::F64) || kind == goose_wire_model::F16 {
        return number(token, out, ws);
    }
    if kind == goose_wire_model::CHAR {
        var buf: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(buf, token.a as u32) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid TOML character");
        }
        return text(out, buf, false, ws);
    }
    if kind == goose_wire_model::VARIANT_UNIT { return variant(value, out, false, ws); }
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::EXTENSION || kind == goose_wire_model::DECIMAL {
        let bytes, ok = goose_wire_tape::bytes(value, ws);
        if !ok { return false; }
        if kind == goose_wire_model::TEXT { return text(out, bytes, false, ws); }
        if kind == goose_wire_model::EXTENSION {
            let date, valid = goose_wire_toml_scalar::date_time(value, ws);
            return valid && emit(out, bytes, ws);
        }
        let numeric, valid = goose_wire_toml_scalar::numeric(bytes, ws, ws.accounting.output_bytes);
        return valid && emit(out, bytes, ws);
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "value has no TOML representation");
}
fn check_table(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token = doc.tokens[index];
    if !goose_wire_workspace::admit_extent(ws, 0, token.c, ws.limits.members, 0, "TOML table member limit exceeded") { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let check = token.c > 1 && !(doc.format == goose_wire_model::Format.TOML && doc.validation_flags & goose_wire_tape::VALID_DUPLICATE_KEYS != 0);
    if check && !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4 * token.c, 0) { return false; }
    var child = index + 1;
    while child < token.next {
        let key = doc.tokens[child];
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        if key.kind != goose_wire_model::TEXT { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "TOML keys must be text"); }
        if !goose_wire_workspace::admit_extent(ws, 0, key.b, ws.limits.string_bytes, 0, "TOML key length exceeded") { return false; }
        if check { ws.indices.push(child); }
        child = doc.tokens[key.next].next;
    }
    if check && !goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, 0) { return false; }
    return goose_wire_workspace::restore(ws, saved);
}
fn sequence(kind: u8) -> bool {
    return kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE;
}
fn table(kind: u8) -> bool { kind == goose_wire_model::MAP || kind == goose_wire_model::STRUCT }
fn push(ws: goose_wire_workspace::DecodeWorkspace&, index: u32, kind: u8, key: u32 = 0) -> bool {
    return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
        token: index, kind: kind, position: index + 1, mark: key }, 0);
}
fn pop(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    ws.frames.pop();
    return goose_wire_workspace::release_scratch(ws, 30, 0);
}
fn literal(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::valid(root) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid TOML value reference"); }
    let base = ws.frames.len;
    var id = root.index;
    var enter = true;
    loop {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if enter {
            let token = root.owner.tokens[id];
            let kind = token.kind;
            let value = goose_wire_tape::ValueRef { root.owner, root.epoch, id };
            if kind == goose_wire_model::VARIANT_NEWTYPE || kind == goose_wire_model::VARIANT_STRUCT || kind == goose_wire_model::VARIANT_TUPLE {
                if !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, 0, "TOML variant member limit exceeded") ||
                   !push(ws, id, goose_wire_model::VARIANT_NEWTYPE) || !emit(out, "{", ws) || !variant(value, out, true, ws) || !emit(out, " = ", ws) { return false; }
                ws.frames[ws.frames.len - 1].position = token.next;
                if kind == goose_wire_model::VARIANT_NEWTYPE { id++; continue; }
            }
            if goose_wire_model::associative(kind) {
                if !check_table(root.owner, id, ws) || !push(ws, id, kind) || !emit(out, "{", ws) { return false; }
            } else if sequence(kind) {
                if !goose_wire_workspace::admit_extent(ws, 0, token.c, ws.limits.elements, 0, "TOML array element limit exceeded") ||
                   !push(ws, id, kind) || !emit(out, "[", ws) { return false; }
            } else if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
                if !push(ws, id, kind) { return false; }
                ws.frames[ws.frames.len - 1].position = token.next;
                id++; continue;
            } else if !scalar(value, out, ws) { return false; }
            enter = false;
        }
        if ws.frames.len == base { return true; }
        let top = ws.frames.len - 1;
        let frame = ws.frames[top];
        if frame.position == root.owner.tokens[frame.token].next {
            if sequence(frame.kind) { if !emit(out, "]", ws) { return false; } }
            else if goose_wire_model::associative(frame.kind) || frame.kind == goose_wire_model::VARIANT_NEWTYPE {
                if !emit(out, "}", ws) { return false; }
            }
            if !pop(ws) { return false; }
            continue;
        }
        let child = frame.position as u32;
        if frame.count > 0 && !emit(out, ", ", ws) { return false; }
        if goose_wire_model::associative(frame.kind) {
            if !name(root.owner, child, out, ws) || !emit(out, " = ", ws) { return false; }
            id = root.owner.tokens[child].next;
        } else { id = child; }
        ws.frames[top].position = root.owner.tokens[id].next;
        ws.frames[top].count++;
        enter = true;
    }
}
fn subsection(doc: goose_wire_tape::DocumentOwner&, id: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool, bool {
    let token = doc.tokens[id];
    if table(token.kind) { return true, true; }
    if token.kind != goose_wire_model::SEQUENCE || token.c == 0 { return false, true; }
    if !goose_wire_workspace::admit_extent(ws, 0, token.c, ws.limits.elements, 0, "TOML array element limit exceeded") { return false, false; }
    var child = id + 1;
    while child < token.next {
        if !goose_wire_workspace::work(ws, 1, 0) { return false, false; }
        if !table(doc.tokens[child].kind) { return false, true; }
        child = doc.tokens[child].next;
    }
    return true, true;
}
fn header(doc: goose_wire_tape::DocumentOwner&, array: bool, path_start: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !emit(out, if array { "[[" } else { "[" }, ws) { return false; }
    var first = true;
    // Root wrappers count toward depth, but are not part of any path.
    for frame in ws.frames[path_start..] {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if frame.mark == 0 { continue; }
        if !first && !emit(out, ".", ws) { return false; }
        if !name(doc, frame.mark as u32, out, ws) { return false; }
        first = false;
    }
    return emit(out, if array { "]]\n" } else { "]\n" }, ws);
}
// A table emits its ordinary pairs first, then each child section before its
// next sibling. Only the path of open tables is retained; the second pass
// follows immediate-child `next` links rather than revisiting subtrees.
fn document(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, inline_tables: bool) -> bool {
    if !goose_wire_tape::valid(root) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid TOML document reference"); }
    var id = root.index;
    while root.owner.tokens[id].kind == goose_wire_model::SOME || root.owner.tokens[id].kind == goose_wire_model::NEWTYPE {
        if !push(ws, id, root.owner.tokens[id].kind) { return false; }
        id++;
    }
    if !table(root.owner.tokens[id].kind) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "TOML document root must be a table");
    }
    let base = ws.frames.len;
    if !check_table(root.owner, id, ws) || !push(ws, id, goose_wire_model::MAP) { return false; }
    while ws.frames.len > base {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let top = ws.frames.len - 1;
        let frame = ws.frames[top];
        let array = frame.kind == goose_wire_model::SEQUENCE;
        if frame.position == root.owner.tokens[frame.token].next {
            if !array && !inline_tables && frame.state == 0 && frame.count < root.owner.tokens[frame.token].c {
                ws.frames[top].state = 1;
                ws.frames[top].position = frame.token + 1;
            } else if !pop(ws) { return false; }
            continue;
        }
        let child = frame.position as u32;
        if array {
            ws.frames[top].position = root.owner.tokens[child].next;
            if !check_table(root.owner, child, ws) || !push(ws, child, goose_wire_model::MAP) || !header(root.owner, true, base + 1, out, ws) { return false; }
            continue;
        }
        let member = root.owner.tokens[child].next;
        let payload = root.owner.tokens[member];
        ws.frames[top].position = payload.next;
        if !inline_tables {
            let nested, ok = subsection(root.owner, member, ws);
            if !ok { return false; }
            if nested != (frame.state == 1) { continue; }
        }
        if frame.state == 1 {
            if !push(ws, member, payload.kind, child) { return false; }
            if payload.kind != goose_wire_model::SEQUENCE &&
               (!check_table(root.owner, member, ws) || (payload.c == 0 && !header(root.owner, false, base + 1, out, ws))) { return false; }
        } else {
            // A child header implicitly declares its super-tables. Delay
            // ordinary headers until the first pair so a deep path only
            // writes its prefixes once. Array items always need a header.
            if frame.mark != 0 && frame.count == 0 && !header(root.owner, false, base + 1, out, ws) { return false; }
            ws.frames[top].count++;
            if !name(root.owner, child, out, ws) || !emit(out, " = ", ws) ||
               !literal(goose_wire_tape::ValueRef { root.owner, root.epoch, member }, out, ws) || !emit(out, "\n", ws) { return false; }
        }
    }
    return true;
}
