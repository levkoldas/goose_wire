namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;
import unicode;
import protobuf_wire;

// https://protobuf.dev/reference/protobuf/proto2-spec/
// https://protobuf.dev/reference/protobuf/proto3-spec/
// https://protobuf.dev/editions/features/
// Schema owns its sources (including uninterpreted options, comments and RPCs).
// All names and defaults are offsets, never views into a resizable arena.
enum Kind { Double, Float, Int32, Int64, Uint32, Uint64, Sint32, Sint64, Fixed32, Fixed64,
            Sfixed32, Sfixed64, Bool, String, Bytes, Message, Group, Enum, Named }
enum Presence { Implicit, Explicit, Required, Repeated, Map }
struct Span { start: i64 = 0, end: i64 = 0 }
struct Features {
    presence: Presence = Presence.Explicit, packed: bool = false, closed: bool = true,
    delimited: bool = false, utf8: bool = false
}
struct FieldDescriptor {
    owner: i64 = -1, name: Span = Span {}, number: u32 = 0,
    kind: Kind = Kind.Named, type_name: Span = Span {}, target: i64 = -1,
    presence: Presence = Presence.Implicit, key: Kind = Kind.Named,
    oneof: Span = Span {}, packed: bool = false, packing_set: bool = false,
    delimited: bool = false, utf8: bool = false, default_literal: Span = Span {},
    extendee: Span = Span {}, file: i64 = 0, scope: Span = Span {}, number_text: Span = Span {}, choice: i64 = -1,
    presence_set: bool = false, encoding_set: bool = false, utf8_set: bool = false
}
struct TypeDescriptor {
    name: Span, file: i64, enumeration: bool = false, closed: bool = false,
    aliases: bool = false, first: i64 = 0, count: i64 = 0, initial: u32 = 0, choices: i64 = 0,
    closed_set: bool = false
}
struct Reservation { owner: i64, name: Span, low: i64, high: i64, extensions: bool }
struct ProtoFile { path: const u8[:], source: const u8[:] }
struct FileDescriptor {
    path: Span, source: Span, package: Span = Span {}, version: i64 = 2,
    features: Features = Features {}, visiting: bool = false, linked: bool = false
}
struct Import { file: i64, path: Span, public_import: bool, dependency: i64 = -1 }
root struct Schema {
    bytes: u8[>..<] = [], files: FileDescriptor[>..<] = [], imports: Import[>..<] = [],
    types: TypeDescriptor[>..<] = [], fields: FieldDescriptor[>..<] = [],
    ranges: Reservation[>..<] = [], index: i64[>..<] = [], by_name: i64[>..<] = [],
    ready: bool = false, identity: u64 = 0
}
struct Lexer { file: i64, at: i64, end: i64, token: Span = Span {}, escaped: bool = false }
fn text(s: Schema&, span: Span) -> const u8[:] { s.bytes[span.start..span.end] }
fn empty(span: Span) -> bool { span.start == span.end }
// Sort lightweight references, not entries. Stable tie-breaking on source
// position implements last-key-wins without a hash-flood attack surface.
struct Key { bits: u64, start: i64, end: i64, index: i64 }
fn compare_key(a: Key, b: Key, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    if a.bits < b.bits { return -1; } if a.bits > b.bits { return 1; }
    let n = min(a.end - a.start, b.end - b.start);
    if !goose_wire_workspace::key_work(ws, 1 + n as u64, 0) { return 0; }
    for i in n {
        if bytes[a.start + i] < bytes[b.start + i] { return -1; }
        if bytes[a.start + i] > bytes[b.start + i] { return 1; }
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, 0) { return 0; }
    }
    return (a.end - a.start) - (b.end - b.start);
}
fn greater(a: Key, b: Key, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let order = compare_key(a, b, bytes, ws);
    return order > 0 || order == 0 && a.index > b.index;
}
fn sort_keys(keys: Key[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var end = keys.len;
    var start = end / 2;
    while end > 1 {
        if start > 0 { start--; }
        else { end--; let swap = keys[0]; keys[0] = keys[end]; keys[end] = swap; }
        var root = start;
        while root < end / 2 {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            var child = root * 2 + 1;
            if child + 1 < end && greater(keys[child + 1], keys[child], bytes, ws) { child++; }
            if !greater(keys[child], keys[root], bytes, ws) { break; }
            let swap = keys[root]; keys[root] = keys[child]; keys[child] = swap; root = child;
        }
    }
    return ws.error.category == goose_wire_error::Category.None;
}
fn is(s: Schema&, l: Lexer&, expected: const u8[:]) -> bool { text(s, l.token) == expected }
fn alpha(c: u8) -> bool { c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_' }
fn digit(c: u8) -> bool { c >= '0' && c <= '9' }
fn quoted(s: Schema&, token: Span) -> bool {
    return !empty(token) && (s.bytes[token.start] == '"' || s.bytes[token.start] == '\'');
}
// Return the decoded value and consumed width after the backslash. Octal
// and hex escapes denote bytes, whereas \u and \U denote code points.
fn decode_escape(input: const u8[:]) -> u32, i64 {
    if input.len == 0 { return 0, 0; }
    let c = input[0];
    let octal = c >= '0' && c <= '7';
    if !octal && c != 'u' && c != 'U' && c != 'x' && c != 'X' {
        for simple, i in "abfnrtv\\?'\"" {
            if c == simple { return "\x07\x08\x0c\n\r\t\x0b\\?'\""[i], 1; }
        }
        return 0, 0;
    }
    let width = if c == 'U' { 8 } else if c == 'u' { 4 } else if octal { 3 } else { 2 };
    let start = if octal { 0 } else { 1 };
    let base: u32 = if octal { 8 } else { 16 };
    var value: u32 = 0;
    var i = start;
    while i < start + width && i < input.len {
        let d = ascii::hex_value(input[i]);
        if d < 0 || d >= base { break; }
        value = value * base + d as u32;
        i++;
    }
    if i == start || width >= 4 && (i != start + width || value > 0x10FFFF) { return 0, 0; }
    return if octal { value & 255 } else { value }, i;
}
fn advance(s: Schema&, l: Lexer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::work(ws, 1, l.at as u64) { return false; }
    while l.at < l.end {
        let c = s.bytes[l.at];
        if c == 32 || c >= 9 && c <= 13 { l.at++; }
        else if c == '/' && l.end - l.at >= 2 && s.bytes[l.at + 1] == '/' {
            while l.at < l.end && s.bytes[l.at] != 10 {
                l.at++;
                if l.at % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, l.at as u64) { return false; }
            }
        } else if c == '/' && l.end - l.at >= 2 && s.bytes[l.at + 1] == '*' {
            l.at += 2;
            while l.end - l.at >= 2 && !(s.bytes[l.at] == '*' && s.bytes[l.at + 1] == '/') {
                l.at++;
                if l.at % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, l.at as u64) { return false; }
            }
            if l.end - l.at < 2 { return syntax(ws, l.at, "unfinished .proto comment"); }
            l.at += 2;
        } else { break; }
        if l.at % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, l.at as u64) { return false; }
    }
    l.token = Span { l.at, l.at };
    if l.at == l.end { return true; }
    let first = s.bytes[l.at];
    l.at++;
    if first == '"' || first == '\'' {
        l.escaped = false;
        loop {
            if l.at >= l.end || s.bytes[l.at] == 10 || s.bytes[l.at] == 0 { return syntax(ws, l.at, "invalid .proto literal"); }
            let start = l.at;
            let c = s.bytes[l.at]; l.at++;
            if c == first { break; }
            if c == '\\' {
                let value, width = decode_escape(s.bytes[l.at..l.end]);
                if width == 0 { return syntax(ws, l.at, "invalid .proto escape"); }
                l.escaped = true;
                l.at += width;
            }
            if l.at % 128 < l.at - start && !goose_wire_workspace::cancellation_probe(ws, 128, l.at as u64) { return false; }
        }
    } else if alpha(first) || digit(first) {
        while l.at < l.end && (alpha(s.bytes[l.at]) || digit(s.bytes[l.at])) {
            l.at++;
            if l.at % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, l.at as u64) { return false; }
        }
    }
    l.token.end = l.at;
    if (l.at - l.token.start) as u64 > ws.limits.string_bytes { return limit(ws, l.at, ".proto token too long"); }
    return true;
}
fn expect(s: Schema&, l: Lexer&, token: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !is(s, l, token) { return syntax(ws, l.token.start, "unexpected .proto token"); }
    return advance(s, l, ws);
}
fn identifier(s: Schema&, l: Lexer&, ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    let start = l.token;
    if empty(start) || !alpha(s.bytes[start.start]) { return Span {}, syntax(ws, start.start, "expected .proto identifier"); }
    return start, advance(s, l, ws);
}
fn store(s: Schema&, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    let base = s.bytes.len;
    if !goose_wire_workspace::admit_native_bytes(ws, base as u64, data.len as u64, 0) ||
       !goose_wire_workspace::reserve_result(ws, data.len as u64, 0) ||
       !goose_wire_workspace::work(ws, data.len as u64, 0) { return Span {}, false; }
    var at: i64 = 0;
    while at < data.len {
        let stop = at + min(256, data.len - at);
        s.bytes.append(data[at..stop]);
        if !goose_wire_workspace::cancellation_probe(ws, (stop - at) as u64, at as u64) { return Span {}, false; }
        at = stop;
    }
    return Span { base, s.bytes.len }, true;
}
// Imports and reservations match the literal's value, not its spelling.
// Keep ordinary names as source views; append only when decoding or joining.
fn symbol_literal(s: Schema&, l: Lexer&, ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    if !quoted(s, l.token) { return Span {}, syntax(ws, l.at, "expected quoted protobuf name"); }
    let start = s.bytes.len;
    var buf: u8[..256] = [];
    while quoted(s, l.token) {
        let part = Span { l.token.start + 1, l.token.end - 1 };
        let escaped = l.escaped;
        if !advance(s, l, ws) { return Span {}, false; }
        var at = part.start;
        if !escaped && start == s.bytes.len && !quoted(s, l.token) { return part, true; }
        while at < part.end {
            if s.bytes[at] != '\\' { buf.push(s.bytes[at]); at++; }
            else {
                at++;
                let value, width = decode_escape(s.bytes[at..part.end]);
                let unicode = s.bytes[at] == 'u' || s.bytes[at] == 'U';
                at += width;
                if !unicode { buf.push(value as u8); }
                else {
                    var cp = value;
                    if cp >= 0xD800 && cp <= 0xDBFF && part.end - at >= 6 && s.bytes[at..at + 2] == "\\u" {
                        let low, n = decode_escape(s.bytes[at + 1..part.end]);
                        if low >= 0xDC00 && low <= 0xDFFF {
                            cp = 0x10000 + (cp - 0xD800) * 1024 + (low - 0xDC00);
                            at += 1 + n;
                        }
                    }
                    if !goose_wire_unicode::append_scalar(buf, cp) { return Span {}, syntax(ws, at, "invalid Unicode in protobuf name"); }
                }
            }
            if buf.len > 252 || at == part.end {
                if !goose_wire_workspace::admit_extent(ws, (s.bytes.len - start) as u64, buf.len as u64, ws.limits.string_bytes,
                    part.start as u64, "protobuf name too long") { return Span {}, false; }
                let stored, ok = store(s, buf, ws);
                if !ok { return Span {}, false; }
                buf.resize(0, 0);
            }
        }
    }
    return Span { start, s.bytes.len }, true;
}
// Copy by index, not slice: append can relocate the name pool.
fn qualify(s: Schema&, prefix: Span, suffix: Span, lower: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    if empty(prefix) && !lower { return suffix, true; }
    let n = prefix.end - prefix.start + (suffix.end - suffix.start) + (if empty(prefix) { 0 } else { 1 });
    let base = s.bytes.len;
    if n as u64 > ws.limits.string_bytes { return Span {}, limit(ws, base, "protobuf name too long"); }
    if !goose_wire_workspace::admit_native_bytes(ws, base as u64, n as u64, 0) ||
       !goose_wire_workspace::reserve_result(ws, n as u64, 0) || !goose_wire_workspace::work(ws, n as u64, 0) { return Span {}, false; }
    for i in n {
        var c: u8 = '.';
        if i < prefix.end - prefix.start { c = s.bytes[prefix.start + i]; }
        else if i >= n - (suffix.end - suffix.start) { c = s.bytes[suffix.end - (n - i)]; }
        if lower && c >= 'A' && c <= 'Z' { c += 32; }
        s.bytes.push(c);
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, i as u64) { return Span {}, false; }
    }
    return Span { base, s.bytes.len }, true;
}
fn full_name(s: Schema&, l: Lexer&, ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    let absolute = is(s, l, ".");
    if absolute && !advance(s, l, ws) { return Span {}, false; }
    let first, valid = identifier(s, l, ws);
    if !valid { return Span {}, false; }
    var result = first;
    if absolute {
        let start = s.bytes.len;
        if !goose_wire_workspace::reserve_result(ws, (first.end - first.start + 1) as u64, 0) { return Span {}, false; }
        s.bytes.push('.');
        for i in first.end - first.start {
            if !goose_wire_workspace::work(ws, 1, 0) { return Span {}, false; }
            let c = s.bytes[first.start + i]; s.bytes.push(c);
        }
        result = Span { start, s.bytes.len };
    }
    while is(s, l, ".") {
        if !advance(s, l, ws) { return Span {}, false; }
        let part, ok = identifier(s, l, ws);
        if !ok { return Span {}, false; }
        let next, joined = qualify(s, result, part, false, ws);
        if !joined { return Span {}, false; }
        result = next;
    }
    return result, true;
}
fn integer_magnitude(token: const u8[:], maximum: u64, offset: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if token.len as u64 > ws.limits.numeric_bytes { return 0, limit(ws, offset, "protobuf numeric token too long"); }
    var base: u64 = 10;
    var at: i64 = 0;
    if token.len > 1 && token[0] == '0' {
        if token[1] == 'x' || token[1] == 'X' { base = 16; at = 2; } else { base = 8; }
    }
    if at == token.len { return 0, syntax(ws, offset, "expected protobuf integer"); }
    var value: u64 = 0;
    for c in token[at..] {
        if !goose_wire_workspace::work(ws, 1, offset as u64) { return 0, false; }
        var d: u64 = 16;
        if digit(c) { d = c - '0'; }
        else if c >= 'a' && c <= 'f' { d = c - 'a' + 10; }
        else if c >= 'A' && c <= 'F' { d = c - 'A' + 10; }
        if d >= base || d > maximum || value > (maximum - d) / base { return 0, syntax(ws, offset, "invalid protobuf integer"); }
        value = value * base + d;
    }
    return value, true;
}
fn integer_literal(s: Schema&, l: Lexer&, allow_negative: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let negative = allow_negative && is(s, l, "-");
    if negative && !advance(s, l, ws) { return 0, false; }
    let value, ok = integer_magnitude(text(s, l.token), if negative { 2147483648 } else { 2147483647 }, l.token.start, ws);
    if !ok { return 0, false; }
    return if negative { -(value as i64) } else { value as i64 }, advance(s, l, ws);
}
fn kind_of(name: const u8[:]) -> Kind {
    if name == "double" { return Kind.Double; } if name == "float" { return Kind.Float; }
    if name == "int32" { return Kind.Int32; } if name == "int64" { return Kind.Int64; }
    if name == "uint32" { return Kind.Uint32; } if name == "uint64" { return Kind.Uint64; }
    if name == "sint32" { return Kind.Sint32; } if name == "sint64" { return Kind.Sint64; }
    if name == "fixed32" { return Kind.Fixed32; } if name == "fixed64" { return Kind.Fixed64; }
    if name == "sfixed32" { return Kind.Sfixed32; } if name == "sfixed64" { return Kind.Sfixed64; }
    if name == "bool" { return Kind.Bool; } if name == "string" { return Kind.String; }
    if name == "bytes" { return Kind.Bytes; } return Kind.Named;
}
fn wire_type(k: Kind) -> u8 {
    if k == Kind.Double || k == Kind.Fixed64 || k == Kind.Sfixed64 { return FIXED64; }
    if k == Kind.Float || k == Kind.Fixed32 || k == Kind.Sfixed32 { return FIXED32; }
    if k == Kind.String || k == Kind.Bytes || k == Kind.Message { return LENGTH; }
    if k == Kind.Group { return GROUP; }
    return VARINT;
}
fn packable(k: Kind) -> bool { wire_type(k) != LENGTH && k != Kind.Group }
recursive fn skip_block(s: Schema&, l: Lexer&, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, l.at) { return false; }
    let close = if is(s, l, "{") { "}" } else if is(s, l, "[") { "]" } else { ")" };
    if !advance(s, l, ws) { return false; }
    while !is(s, l, close) {
        if empty(l.token) || is(s, l, "}") || is(s, l, "]") || is(s, l, ")") { return syntax(ws, l.at, "unbalanced protobuf option"); }
        if is(s, l, "{") || is(s, l, "[") || is(s, l, "(") {
            if !skip_block(s, l, depth + 1, ws) { return false; }
        } else if !advance(s, l, ws) { return false; }
    }
    return advance(s, l, ws);
}
// A FeatureSet aggregate and dotted options populate the same descriptor.
// Numeric enum values are legal inside the text-format aggregate only.
// https://github.com/protocolbuffers/protobuf/blob/main/src/google/protobuf/descriptor.proto
struct FeatureState { assigned: bool = false, enum_set: bool = false }
fn apply_feature(s: Schema&, l: Lexer&, key: const u8[:], aggregate: bool, features: Features&, field: FieldDescriptor&,
                 owner: i64, seen: FeatureState&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let value = text(s, l.token);
    var number: u64 = 0;
    if aggregate && value.len != 0 && digit(value[0]) {
        let n, valid = integer_magnitude(value, 2147483647, l.token.start, ws);
        if !valid { return false; }
        number = n;
    }
    if key == "field_presence" {
        let required = value == "LEGACY_REQUIRED" || number == 3;
        if field.presence_set || empty(field.name) && (owner >= 0 || required) {
            return syntax(ws, l.at, "invalid field presence override");
        }
        field.presence_set = true;
        if value == "EXPLICIT" || number == 1 { features.presence = Presence.Explicit; }
        else if value == "IMPLICIT" || number == 2 { features.presence = Presence.Implicit; }
        else if required { features.presence = Presence.Required; }
        else { return syntax(ws, l.at, "unknown protobuf field presence"); }
    } else if key == "repeated_field_encoding" {
        if field.packing_set || owner >= 0 && empty(field.name) { return syntax(ws, l.at, "invalid repeated field encoding override"); }
        if value == "PACKED" || number == 1 { features.packed = true; }
        else if value == "EXPANDED" || number == 2 { features.packed = false; }
        else { return syntax(ws, l.at, "unknown repeated encoding"); }
        field.packing_set = true;
    } else if key == "enum_type" {
        if seen.enum_set || !empty(field.name) || owner >= 0 && !s.types[owner].enumeration { return syntax(ws, l.at, "invalid enum type override"); }
        seen.enum_set = true;
        if value == "CLOSED" || number == 2 { features.closed = true; }
        else if value == "OPEN" || number == 1 { features.closed = false; }
        else { return syntax(ws, l.at, "unknown enum mode"); }
        if owner >= 0 {
            s.types[owner].closed = features.closed;
            s.types[owner].closed_set = true;
        }
    } else if key == "message_encoding" {
        if field.encoding_set || owner >= 0 && empty(field.name) { return syntax(ws, l.at, "invalid message encoding override"); }
        field.encoding_set = true;
        if value == "DELIMITED" || number == 2 { features.delimited = true; }
        else if value == "LENGTH_PREFIXED" || number == 1 { features.delimited = false; }
        else { return syntax(ws, l.at, "unknown message encoding"); }
    } else if key == "utf8_validation" {
        if field.utf8_set || owner >= 0 && empty(field.name) { return syntax(ws, l.at, "invalid string validation override"); }
        field.utf8_set = true;
        if value == "VERIFY" || number == 2 { features.utf8 = true; }
        else if value == "NONE" || number == 3 { features.utf8 = false; }
        else { return syntax(ws, l.at, "unknown string validation mode"); }
    } else if is(s, l, "{") { return skip_block(s, l, 2, ws); }
    else if empty(l.token) || !alpha(value[0]) && !digit(value[0]) { return syntax(ws, l.at, "missing protobuf feature value"); }
    return advance(s, l, ws);
}
fn option(s: Schema&, l: Lexer&, features: Features&, field: FieldDescriptor&, owner: i64, seen: FeatureState&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var name = Span {};
    if is(s, l, "(") {
        if !skip_block(s, l, 1, ws) { return false; }
        if is(s, l, ".") {
            let unused, ok = full_name(s, l, ws);
            if !ok { return false; }
        }
    } else {
        let label, ok = full_name(s, l, ws);
        if !ok { return false; }
        name = label;
    }
    if !expect(s, l, "=", ws) { return false; }
    let key = text(s, name);
    let value = text(s, l.token);
    if key == "features" || key.len >= 9 && key[..9] == "features." {
        if s.files[l.file].version < 2023 { return syntax(ws, l.at, "features require a protobuf edition"); }
        if key == "features" && seen.assigned { return syntax(ws, l.at, "duplicate protobuf feature set"); }
        seen.assigned = true;
        if key != "features" { return apply_feature(s, l, key[9..], false, features, field, owner, seen, ws); }
        if !depth_ok(ws, 1, l.at) || !expect(s, l, "{", ws) { return false; }
        while !is(s, l, "}") {
            var part = Span {};
            if is(s, l, "[") {
                if !skip_block(s, l, 2, ws) { return false; }
            } else {
                let label, ok = identifier(s, l, ws);
                if !ok { return false; }
                part = label;
            }
            if !is(s, l, "{") && !expect(s, l, ":", ws) { return false; }
            if !apply_feature(s, l, text(s, part), true, features, field, owner, seen, ws) { return false; }
            if (is(s, l, ",") || is(s, l, ";")) && !advance(s, l, ws) { return false; }
        }
        return advance(s, l, ws);
    }
    if key == "packed" || key == "allow_alias" {
        if value != "true" && value != "false" { return syntax(ws, l.at, "expected boolean protobuf option"); }
        if key == "packed" {
            if empty(field.name) || field.packing_set || s.files[l.file].version >= 2023 { return syntax(ws, l.at, "invalid packed option"); }
            field.packing_set = true; features.packed = value == "true";
        } else {
            if owner < 0 || !s.types[owner].enumeration { return syntax(ws, l.at, "allow_alias requires an enum"); }
            s.types[owner].aliases = value == "true";
        }
    } else if key == "message_set_wire_format" && value == "true" {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, l.at as u64, "MessageSet is not ordinary protobuf encoding");
    }
    let start = l.token.start;
    var end = start;
    let literal_end = l.token.end;
    while !empty(l.token) && !is(s, l, ";") && !is(s, l, ",") && !is(s, l, "]") {
        if is(s, l, "{") || is(s, l, "[") {
            if !skip_block(s, l, 1, ws) { return false; }
            end = l.token.start;
        } else {
            if is(s, l, "}") { return syntax(ws, l.at, "unterminated protobuf option"); }
            end = l.token.end;
            if !advance(s, l, ws) { return false; }
        }
    }
    if end == start { return syntax(ws, start, "missing protobuf option value"); }
    if (key == "packed" || key == "allow_alias") && end != literal_end {
        return syntax(ws, start, "unexpected protobuf option suffix");
    }
    if key == "default" {
        if empty(field.name) || !empty(field.default_literal) { return syntax(ws, start, "misplaced or duplicate protobuf default"); }
        field.default_literal = Span { start, end };
    }
    return true;
}
fn field_options(s: Schema&, l: Lexer&, features: Features&, f: FieldDescriptor&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !is(s, l, "[") { return true; }
    var seen = FeatureState {};
    loop {
        if !advance(s, l, ws) || !option(s, l, features, f, f.owner, seen, ws) { return false; }
        if !is(s, l, ",") { break; }
    }
    return expect(s, l, "]", ws);
}
fn reservations(s: Schema&, l: Lexer&, owner: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let extensions = is(s, l, "extensions");
    let enumeration = s.types[owner].enumeration;
    if !advance(s, l, ws) { return false; }
    let names = !extensions && (quoted(s, l.token) || !empty(l.token) && alpha(s.bytes[l.token.start]));
    loop {
        var r = Reservation { owner, Span {}, 0, 0, extensions };
        if names {
            if s.files[l.file].version >= 2023 {
                let name, ok = identifier(s, l, ws);
                if !ok { return false; }
                r.name = name;
            } else {
                let name, ok = symbol_literal(s, l, ws);
                if !ok { return false; }
                r.name = name;
            }
        } else {
            let low, ok = integer_literal(s, l, enumeration, ws);
            if !ok { return false; }
            r.low = low; r.high = low;
            if is(s, l, "to") {
                if !advance(s, l, ws) { return false; }
                if is(s, l, "max") {
                    r.high = if enumeration { 2147483647 } else { MAX_FIELD };
                    if !advance(s, l, ws) { return false; }
                } else {
                    let high, valid = integer_literal(s, l, enumeration, ws);
                    if !valid { return false; }
                    r.high = high;
                }
            }
            if r.low > r.high || !enumeration && (r.low < 1 || r.high > MAX_FIELD) { return syntax(ws, l.at, "invalid reserved range"); }
        }
        if !goose_wire_workspace::reserve_result(ws, storage_size(r), l.at as u64) { return false; }
        s.ranges.push(r);
        if !is(s, l, ",") { break; }
        if !advance(s, l, ws) { return false; }
    }
    if is(s, l, "[") && !skip_block(s, l, 1, ws) { return false; }
    return expect(s, l, ";", ws);
}
