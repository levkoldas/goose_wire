// https://yaml.org/spec/1.2.2/#chapter-10-recommended-schemas
// Keep finite numbers exact until a typed decoder chooses its target width.
// Decimal integers have no exponent. Floats always have one; insignificant
// leading/trailing zeros are removed for YAML key equality, without funneling
// through binary64. Explicit !!binary follows https://yaml.org/type/binary.html.
namespace goose_wire_yaml;
import std;
import base64;
import yaml_lex;
import workspace;
import model;
import error;
import tape;
import number;

enum Type { Infer, String, Null, Bool, Integer, Float, Binary, Map, Seq, Custom }
fn explicit_type(tag: const u8[:]) -> Type {
    if tag.len == 0 { return Type.Infer; }
    if tag == "!" || tag == "tag:yaml.org,2002:str" { return Type.String; }
    if tag == "tag:yaml.org,2002:map" { return Type.Map; }
    if tag == "tag:yaml.org,2002:seq" { return Type.Seq; }
    if tag == "tag:yaml.org,2002:null" { return Type.Null; }
    if tag == "tag:yaml.org,2002:bool" { return Type.Bool; }
    if tag == "tag:yaml.org,2002:int" { return Type.Integer; }
    if tag == "tag:yaml.org,2002:float" { return Type.Float; }
    if tag == "tag:yaml.org,2002:binary" { return Type.Binary; }
    return Type.Custom;
}
fn infer_type(text: const u8[:], json: bool, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> Type {
    if text == "null" || !json && (text.len == 0 || text == "~" || text == "NULL" || text == "Null") { return Type.Null; }
    if text == "true" || text == "false" || !json && (text == "TRUE" || text == "FALSE" || text == "True" || text == "False") { return Type.Bool; }
    if text.len == 0 { return Type.String; }
    if !json && text.len > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'o') {
        let base: u8 = if text[1] == 'x' { 16 } else { 8 };
        for c in text[2..] {
            if !goose_wire_workspace::work(ws, 1, off) || hex_digit(c) >= base { return Type.String; }
        }
        return Type.Integer;
    }
    var i = 0;
    if text[0] == '-' || !json && text[0] == '+' { i++; }
    if !json && (text[i..] == ".inf" || text[i..] == ".Inf" || text[i..] == ".INF" || text == ".nan" || text == ".NaN" || text == ".NAN") { return Type.Float; }
    let start = i;
    while i < text.len && ascii::is_digit(text[i]) { if !goose_wire_workspace::work(ws, 1, off) { return Type.String; } i++; }
    if json && (start == i || text[start] == '0' && i - start > 1) { return Type.String; }
    if start < i && i == text.len { return Type.Integer; }
    if i < text.len && text[i] == '.' {
        i++;
        let fraction = i;
        while i < text.len && ascii::is_digit(text[i]) { if !goose_wire_workspace::work(ws, 1, off) { return Type.String; } i++; }
        if i == fraction && fraction == start + 1 { return Type.String; }
    } else if start == i { return Type.String; }
    if i < text.len && (text[i] == 'e' || text[i] == 'E') {
        i++;
        if i < text.len && (text[i] == '+' || text[i] == '-') { i++; }
        if i == text.len { return Type.String; }
        while i < text.len && ascii::is_digit(text[i]) { if !goose_wire_workspace::work(ws, 1, off) { return Type.String; } i++; }
    }
    return if i == text.len { Type.Float } else { Type.String };
}
fn bad_type(ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, off, "YAML value does not satisfy its tag or schema");
}
fn binary_value(text: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    var quartet: u8[..4] = [];
    var padded = false;
    for c in text {
        if !goose_wire_workspace::work(ws, 1, off) { return false; }
        if boundary(c) && c != 0 { continue; }
        if padded { return bad_type(ws, off); }
        if c == '=' { quartet.push(64); }
        else {
            let n = base64::value(c, false);
            if n == base64::INVALID { return bad_type(ws, off); }
            quartet.push(n);
        }
        if quartet.len == 4 {
            let a = quartet[0]; let b = quartet[1]; let d = quartet[2]; let e = quartet[3];
            if a == 64 || b == 64 || d == 64 && (e != 64 || b & 15 != 0) || e == 64 && d & 3 != 0 { return bad_type(ws, off); }
            let buf: u8[3] = [(a << 2) | (b >> 4), (b << 4) | (d >> 2), (d << 6) | e];
            let count = if d == 64 { 1 } else if e == 64 { 2 } else { 3 };
            if !goose_wire_tape::append_bytes(doc, ws, buf[..count], off) { return false; }
            padded = count < 3; quartet.resize(0, 0);
        }
    }
    return quartet.len == 0 || bad_type(ws, off);
}
fn radix_value(text: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    let radix: i64 = if text[1] == 'x' { 16 } else { 8 };
    let base = ws.bytes.len;
    for c in text[2..] {
        if !goose_wire_workspace::work(ws, 1, off) { return false; }
        var carry: i64 = hex_digit(c);
        var j = base;
        while j < ws.bytes.len {
            if !goose_wire_workspace::work(ws, 1, off) { return false; }
            carry += ws.bytes[j] * radix;
            ws.bytes[j] = (carry % 10) as u8; carry /= 10; j++;
        }
        while carry != 0 {
            if !goose_wire_number::admit_bytes((ws.bytes.len - base) as u64, 1, ws, off) || !goose_wire_workspace::reserve(ws, 1, off) { return false; }
            ws.bytes.push((carry % 10) as u8); carry /= 10;
        }
    }
    if ws.bytes.len == base { return goose_wire_tape::append_bytes(doc, ws, "0", off); }
    var j = base;
    var k = ws.bytes.len - 1;
    while j <= k {
        if !goose_wire_workspace::work(ws, 1, off) { return false; }
        let a = ws.bytes[j]; ws.bytes[j] = ws.bytes[k] + '0'; ws.bytes[k] = a + '0'; j++; k--;
    }
    return goose_wire_tape::append_bytes(doc, ws, ws.bytes[base..], off);
}
// Add a bounded mantissa-scale adjustment to an unbounded decimal exponent.
// More than 18 significant exponent digits cannot change sign here because
// MAX_NUMERIC_BYTES bounds the size of a mantissa.
fn exponent_value(text: const u8[:], delta: i64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    var i = 0;
    let neg = text.len > 0 && text[0] == '-';
    if neg || text.len > 0 && text[0] == '+' { i++; }
    while i < text.len && text[i] == '0' { if !goose_wire_workspace::work(ws, 1, off) { return false; } i++; }
    if text.len - i <= 18 {
        var v = 0;
        for c in text[i..] { v = 10 * v + (c - '0'); }
        var buf: u8[..24] = []; format(buf, (if neg { -v } else { v }) + delta);
        return goose_wire_tape::append_bytes(doc, ws, buf, off);
    }
    if neg && !goose_wire_tape::append_bytes(doc, ws, "-", off) { return false; }
    let length = text.len - i + 1;
    if !goose_wire_workspace::reserve(ws, length as u64, off) { return false; }
    let base = ws.bytes.len;
    if !goose_wire_workspace::admit_native_bytes(ws, base as u64, length as u64, off) { return false; }
    while ws.bytes.len < base + length {
        let count = min(256, base + length - ws.bytes.len);
        ws.bytes.resize(ws.bytes.len + count, '0');
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, off) { return false; }
    }
    var carry = if neg { -delta } else { delta };
    var j = text.len;
    while j > i {
        if !goose_wire_workspace::work(ws, 1, off) { return false; }
        j--;
        let value = carry + (text[j] - '0');
        let digit = ((value % 10) + 10) % 10;
        ws.bytes[base + 1 + j - i] = '0' + digit as u8;
        carry = (value - digit) / 10;
    }
    ws.bytes[base] = '0' + carry as u8;
    var start = base;
    while ws.bytes[start] == '0' { start++; }
    return goose_wire_tape::append_bytes(doc, ws, ws.bytes[start..], off);
}
fn decimal_value(text: const u8[:], floating: bool, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, off) { return false; }
    if text.len > 2 && text[0] == '0' && (text[1] == 'o' || text[1] == 'x') { return radix_value(text, doc, ws, off); }
    var start = 0;
    let neg = text[0] == '-';
    if neg || text[0] == '+' { start++; }
    while start < text.len && text[start] == '0' { if !goose_wire_workspace::work(ws, 1, off) { return false; } start++; }
    if !floating {
        if start == text.len { return goose_wire_tape::append_bytes(doc, ws, "0", off); }
        if neg && !goose_wire_tape::append_bytes(doc, ws, "-", off) { return false; }
        return goose_wire_tape::append_bytes(doc, ws, text[start..], off);
    }
    if neg && !goose_wire_tape::append_bytes(doc, ws, "-", off) { return false; }
    var i = start;
    var first = -1;
    var last = -1;
    var dot = -1;
    while i < text.len && text[i] != 'e' && text[i] != 'E' {
        if !goose_wire_workspace::work(ws, 1, off) { return false; }
        if text[i] == '.' { dot = i; }
        else if text[i] != '0' { if first < 0 { first = i; } last = i; }
        i++;
    }
    if first < 0 { return goose_wire_tape::append_bytes(doc, ws, "0e0", off); }
    let point = if dot < 0 { i } else { dot };
    let delta = if last < point { point - last - 1 } else { point - last };
    if first < point && !goose_wire_tape::append_bytes(doc, ws, text[first..min(point, last+1)], off) { return false; }
    if last > point && !goose_wire_tape::append_bytes(doc, ws, text[max(first, point+1)..last+1], off) { return false; }
    if !goose_wire_tape::append_bytes(doc, ws, "e", off) { return false; }
    if i < text.len { i++; }
    return exponent_value(text[i..], delta, doc, ws, off);
}
fn resolve(text: const u8[:], tag: Type, style: Style, schema: Schema, t: goose_wire_model::Token&,
           doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, off: u64) -> bool {
    var kind = tag;
    if kind == Type.Custom || kind == Type.Infer && (style != Style.Plain || schema == Schema.Failsafe) { kind = Type.String; }
    if kind != Type.String && kind != Type.Binary {
        let guess = infer_type(text, kind == Type.Infer && schema == Schema.JSON, ws, off);
        if ws.error.category != goose_wire_error::Category.None { return false; }
        if kind == Type.Infer {
            if schema == Schema.JSON && guess == Type.String { return bad_type(ws, off); }
            kind = guess;
        } else if kind != guess && !(kind == Type.Float && guess == Type.Integer && !(text.len > 2 && text[0] == '0' && (text[1] == 'o' || text[1] == 'x'))) { return bad_type(ws, off); }
    }
    if kind == Type.Null { t.kind = goose_wire_model::NULL; return true; }
    if kind == Type.Bool { t.kind = goose_wire_model::BOOL; t.a = if text.len == 4 { 1 } else { 0 }; return true; }
    if kind == Type.Float && text.len >= 4 && text[text.len - 4] == '.' && !ascii::is_digit(text[text.len - 1]) {
        if !goose_wire_number::admit_bytes(0, text.len as u64, ws, off) { return false; }
        t.kind = goose_wire_model::F64;
        let end = text[text.len - 1];
        t.a = if end == 'n' || end == 'N' { 0x7FF8000000000000 } else if text[0] == '-' { 0xFFF0000000000000 } else { 0x7FF0000000000000 };
        return true;
    }
    t.a = doc.bytes.len as u64;
    if kind == Type.Binary {
        t.kind = goose_wire_model::BYTES;
        if !binary_value(text, doc, ws, off) { return false; }
    } else if kind == Type.String {
        t.kind = goose_wire_model::TEXT;
        if !goose_wire_tape::append_bytes(doc, ws, text, off, true) { return false; }
    } else {
        t.kind = goose_wire_model::DECIMAL;
        let mark = goose_wire_workspace::mark(ws);
        let ok = decimal_value(text, kind == Type.Float, doc, ws, off);
        if !goose_wire_workspace::restore(ws, mark) || !ok { return false; }
    }
    t.b = doc.bytes.len as u64 - t.a;
    return true;
}
