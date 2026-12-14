namespace goose_wire_derive_input;
import std;
import goose_wire.model;
import goose_wire.tape;

// JSON is parsed once by goose_wire_json. All metadata views retain the document.
let ABSENT: u32 = 0xFFFFFFFF;
fn kind(doc: goose_wire_tape::DocumentOwner&, index: u32) -> u8 {
    if index == ABSENT { return 0; }
    return doc.tokens[index].kind;
}
fn text(doc: goose_wire_tape::DocumentOwner&, index: u32) -> const u8[:] {
    if kind(doc, index) != goose_wire_model::TEXT { return ""; }
    let token = doc.tokens[index];
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn member(doc: goose_wire_tape::DocumentOwner&, object: u32, name: const u8[:]) -> u32 {
    if kind(doc, object) != goose_wire_model::MAP { return ABSENT; }
    var at = object + 1;
    while at < doc.tokens[object].next {
        let value = at + 1;
        if text(doc, at) == name { return value; }
        at = doc.tokens[value].next;
    }
    return ABSENT;
}
fn string(doc: goose_wire_tape::DocumentOwner&, object: u32, name: const u8[:]) -> const u8[:] {
    return text(doc, member(doc, object, name));
}
fn truth(doc: goose_wire_tape::DocumentOwner&, object: u32, name: const u8[:]) -> bool {
    let at = member(doc, object, name);
    return kind(doc, at) == goose_wire_model::BOOL && doc.tokens[at].a != 0;
}
fn number(doc: goose_wire_tape::DocumentOwner&, index: u32) -> i64, bool {
    if kind(doc, index) != goose_wire_model::DECIMAL { return 0, false; }
    let token = doc.tokens[index];
    let value = doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
    if value.len == 0 { return 0, false; }
    var result: i64 = 0;
    for c in value {
        if c < '0' || c > '9' { return 0, false; }
        let digit = (c - '0') as u64;
        if result as u64 > ((0x7FFFFFFFFFFFFFFF as u64) - digit) / 10 { return 0, false; }
        result = result * 10 + digit as i64;
    }
    return result, true;
}
fn integer(doc: goose_wire_tape::DocumentOwner&, object: u32, name: const u8[:]) -> i64, bool {
    return number(doc, member(doc, object, name));
}
fn compare(left: const u8[:], right: const u8[:]) -> i32 {
    for i in min(left.len, right.len) {
        if left[i] < right[i] { return -1; }
        if left[i] > right[i] { return 1; }
    }
    return if left.len < right.len { -1 } else if left.len > right.len { 1 } else { 0 };
}
fn module_name(value: const u8[:]) -> bool {
    if value.len == 0 { return false; }
    var start: i64 = 0;
    for c, i in value {
        if c != '.' { continue; }
        if !identifier(value[start..i], false) { return false; }
        start = i + 1;
    }
    return identifier(value[start..], false);
}
fn identifier(value: const u8[:], qualified: bool) -> bool {
    if value.len == 0 { return false; }
    var first = true;
    var at: i64 = 0;
    while at < value.len {
        let c = value[at];
        if qualified && c == ':' && !first && at + 1 < value.len && value[at + 1] == ':' {
            first = true;
            at += 2;
            continue;
        }
        if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' ||
             (!first && c >= '0' && c <= '9')) { return false; }
        first = false;
        at++;
    }
    return !first;
}
// Injective byte encoding, not a short hash: concrete identities cannot collide.
fn symbol(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef";
    out.append("t_");
    for c in value { out.push(digits[c >> 4]); out.push(digits[c & 15]); }
}
fn literal(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef";
    out.push('"');
    for c in value {
        if c == '"' { out.append("\\\""); }
        else if c == '\\' { out.append("\\\\"); }
        else if c == '\n' { out.append("\\n"); }
        else if c == '\r' { out.append("\\r"); }
        else if c == '\t' { out.append("\\t"); }
        else if c < 32 || c == 127 {
            out.append("\\x"); out.push(digits[c >> 4]); out.push(digits[c & 15]);
        } else { out.push(c); }
    }
    out.push('"');
}
fn digest(bytes: const u8[:]) -> u64 {
    var value: u64 = 14695981039346656037;
    for c in bytes { value = (value ^ c) * 1099511628211; }
    return value;
}
fn hex(out: u8[>..]&, value: u64) {
    let digits = "0123456789abcdef";
    for i in 16 { out.push(digits[(value >> ((15 - i) * 4)) & 15]); }
}
fn nominal<Argument>(out: u8[>..]&, doc: goose_wire_tape::DocumentOwner&, record: u32) {
    out.append(string(doc, record, "origin"));
    let args = member(doc, record, "arguments");
    if kind(doc, args) != goose_wire_model::SEQUENCE || doc.tokens[args].c == 0 { return; }
    out.push('<');
    var at = args + 1;
    var first = true;
    while at < doc.tokens[args].next {
        let id, ok = number(doc, at);
        assert(ok);
        if !first { out.append(", "); }
        Argument(id as u32);
        first = false;
        at = doc.tokens[at].next;
    }
    out.push('>');
}
