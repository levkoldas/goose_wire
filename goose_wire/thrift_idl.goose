namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
import std;
import model;
import workspace;
import error;
import integer;
import unicode;
import thrift_protocol;
import thrift_defaults;

// https://thrift.apache.org/docs/idl
// https://github.com/apache/thrift/blob/master/compiler/cpp/src/thrift/thriftl.ll
// https://github.com/apache/thrift/blob/master/doc/specs/thrift-rpc.md
// A schema owns source ranges; default expressions and constants remain
// available verbatim, independent of the wire presence bit (field membership).
// Feed includes explicitly as modules named by basename without .thrift. IDL
// never performs file or network I/O. Bind type names after all declarations
// have been scanned so forward references and recursive records work.
let RAW: i64 = -1;
struct Span { start: i64 = 0, end: i64 = 0 }
enum Presence { Default, Required, Optional }
enum Shape { Plain, Blob, Record, Union, Exception, Enum, Reference, Alias, Service, Result, VoidResult }
struct TypeDef {
    kind: u8 = STOP, shape: Shape = Shape.Plain, name: Span = Span {}, scope: Span = Span {},
    key: i64 = RAW, value: i64 = RAW, start: i64 = 0, count: i64 = 0, target: Span = Span {}
}
struct Member {
    id: i32 = 0, name: Span = Span {}, type_id: i64 = RAW,
    presence: Presence = Presence.Default, initial: Span = Span {}
}
struct Method { name: Span = Span {}, args: i64 = RAW, result: i64 = RAW, oneway: bool = false }
root struct Schema {
    source: u8[>..<] = [], types: TypeDef[>..<] = [], fields: Member[>..<] = [],
    methods: Method[>..<] = [], constants: Member[>..<] = [],
    modules: Span[>..<] = [], includes: Span[>..<] = [],
    application_exception: i64 = RAW, published: bool = false,
    workspace_id: u64 = 0, generation: u64 = 0, billed: u64 = 0
}
struct Lexer {
    schema: Schema&, ws: w::DecodeWorkspace&, at: i64, limit: i64,
    scope: Span = Span {}, token: Span = Span {}, code: u8 = 0, previous_end: i64 = 0
}
fn spelling(s: Schema&, range: Span) -> const u8[:] { return s.source[range.start..range.end]; }
fn word(l: Lexer&) -> const u8[:] { return spelling(l.schema, l.token); }
fn idl_error(l: Lexer&, detail: const u8[:]) -> bool { return w::fail(l.ws, e::Category.Syntax, l.token.start as u64, detail); }
fn charge(s: Schema&, ws: w::DecodeWorkspace&, amount: u64) -> bool {
    if !w::reserve_result(ws, amount, s.source.len as u64) { return false; }
    s.billed += amount;
    return true;
}
fn letter(c: u8) -> bool { return c == '_' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }
fn digit(c: u8) -> bool { return c >= '0' && c <= '9'; }
fn step(l: Lexer&) -> bool {
    l.at++;
    return w::work(l.ws, 1, l.at as u64) && (l.at % 256 != 0 || w::cancellation_probe(l.ws, 256, l.at as u64));
}
fn digits(l: Lexer&) -> bool {
    let start = l.at;
    while l.at < l.limit && digit(l.schema.source[l.at]) { if !step(l) { return false; } }
    return l.at > start || idl_error(l, "missing IDL digits");
}
fn numeric_token(l: Lexer&, first: u8) -> bool {
    let signed = first == '-' || first == '+';
    if signed && l.at == l.limit { return idl_error(l, "missing IDL number"); }
    let start = l.token.start + (if signed { 1 } else { 0 });
    if l.limit - start >= 2 && l.schema.source[start..start + 2] == "0x" {
        l.at = start + 2;
        while l.at < l.limit && ascii::hex_value(l.schema.source[l.at]) >= 0 { if !step(l) { return false; } }
        if l.at == start + 2 { return idl_error(l, "empty hexadecimal integer"); }
    } else {
        if first == '.' { if !digits(l) { return false; } }
        else {
            if signed && !digit(l.schema.source[l.at]) && l.schema.source[l.at] != '.' { return idl_error(l, "missing IDL number"); }
            while l.at < l.limit && digit(l.schema.source[l.at]) { if !step(l) { return false; } }
            if l.at < l.limit && l.schema.source[l.at] == '.' && (!step(l) || !digits(l)) { return false; }
        }
        if l.at < l.limit && (l.schema.source[l.at] == 'e' || l.schema.source[l.at] == 'E') {
            if !step(l) { return false; }
            if l.at < l.limit && (l.schema.source[l.at] == '+' || l.schema.source[l.at] == '-') && !step(l) { return false; }
            if !digits(l) { return false; }
        }
    }
    return w::admit_extent(l.ws, 0, (l.at - l.token.start) as u64, l.ws.limits.numeric_bytes, l.token.start as u64, "IDL numeric limit");
}
fn lex(l: Lexer&) -> bool {
    l.previous_end = l.token.end;
    loop {
        l.token = Span { l.at, l.at };
        l.code = 0;
        if l.at == l.limit { return true; }
        let c = l.schema.source[l.at];
        if !step(l) { return false; }
        if c == ' ' || c == '\t' || c == '\r' || c == '\n' { continue; }
        if c == '#' || (c == '/' && l.at < l.limit && l.schema.source[l.at] == '/') {
            while l.at < l.limit && l.schema.source[l.at] != '\n' { if !step(l) { return false; } }
            continue;
        }
        if c == '/' && l.at < l.limit && l.schema.source[l.at] == '*' {
            if !step(l) { return false; }
            while l.limit - l.at >= 2 && (l.schema.source[l.at] != '*' || l.schema.source[l.at + 1] != '/') { if !step(l) { return false; } }
            if l.limit - l.at < 2 { return idl_error(l, "unterminated IDL comment"); }
            l.at += 2;
            continue;
        }
        if letter(c) {
            l.code = 1;
            while l.at < l.limit {
                let b = l.schema.source[l.at];
                if b == '.' {
                    if l.at + 1 == l.limit || (!digit(l.schema.source[l.at + 1]) && !letter(l.schema.source[l.at + 1])) { return idl_error(l, "invalid dotted identifier"); }
                } else if !letter(b) && !digit(b) { break; }
                if !step(l) { return false; }
            }
        } else if digit(c) || c == '-' || c == '+' || c == '.' {
            l.code = 2;
            if !numeric_token(l, c) { return false; }
        } else if c == '"' || c == '\'' {
            l.code = 3;
            while l.at < l.limit && l.schema.source[l.at] != c {
                let b = l.schema.source[l.at];
                if b == '\n' || b == '\r' { return idl_error(l, "line break in IDL literal"); }
                if b == '\\' {
                    if !step(l) { return false; }
                    if l.at == l.limit { return idl_error(l, "unterminated IDL escape"); }
                    let escape = l.schema.source[l.at];
                    if escape != 'n' && escape != 't' && escape != 'r' && escape != '\\' && escape != '"' && escape != '\'' { return idl_error(l, "invalid IDL escape"); }
                }
                if !step(l) { return false; }
            }
            if l.at == l.limit { return idl_error(l, "unterminated IDL string"); }
            l.at++;
        } else {
            if c < 32 || c > 126 { return idl_error(l, "invalid IDL byte"); }
            l.code = c;
        }
        l.token.end = l.at;
        return w::admit_extent(l.ws, 0, (l.at - l.token.start) as u64, l.ws.limits.string_bytes, l.token.start as u64, "IDL token limit");
    }
}
fn require(l: Lexer&, code: u8) -> bool {
    if l.code != code { return idl_error(l, "unexpected IDL token"); }
    return lex(l);
}
fn comma(l: Lexer&) -> bool { return (l.code != ',' && l.code != ';') || lex(l); }
fn idl_int(l: Lexer&) -> i64, bool {
    if l.code != 2 { return 0, idl_error(l, "expected IDL integer"); }
    var text = word(l);
    let negative = text[0] == '-';
    let offset = if negative || text[0] == '+' { 1 } else { 0 };
    if text.len > offset + 2 && text[offset..offset + 2] == "0x" {
        var bits: u64 = 0;
        for c in text[offset + 2..] {
            if !w::work(l.ws, 1, l.at as u64) { return 0, false; }
            let d = ascii::hex_value(c);
            if d < 0 || bits > 0x0FFFFFFFFFFFFFFF { return 0, idl_error(l, "invalid IDL hexadecimal integer"); }
            bits = (bits << 4) | d as u64;
        }
        let signed, ok = goose_wire_integer::signed_magnitude(goose_wire_integer::UInt128 { bits, 0 }, negative);
        let value, valid = goose_wire_integer::to_i64(signed);
        if !ok || !valid { return 0, idl_error(l, "invalid IDL hexadecimal integer"); }
        return value, lex(l);
    }
    if text[0] == '+' { text = text[1..]; }
    let parsed, ok = goose_wire_integer::parse_signed_decimal(text);
    let value, valid = goose_wire_integer::to_i64(parsed);
    if !ok || !valid { return 0, idl_error(l, "invalid IDL integer"); }
    return value, lex(l);
}
recursive fn constant(l: Lexer&, depth: u32) -> bool {
    if l.code == 1 || l.code == 2 || l.code == 3 { return lex(l); }
    let map = l.code == '{';
    if !map && l.code != '[' { return idl_error(l, "expected IDL constant"); }
    if !enter(l.ws, depth, l.at as u64) || !lex(l) { return false; }
    let end: u8 = if map { '}' } else { ']' };
    while l.code != end {
        if !constant(l, depth + 1) || (map && (!require(l, ':') || !constant(l, depth + 1))) || !comma(l) { return false; }
    }
    return lex(l);
}
fn annotations(l: Lexer&) -> bool {
    if l.code != '(' { return true; }
    if !lex(l) { return false; }
    while l.code != ')' {
        if !require(l, 1) || (l.code == '=' && (!lex(l) || !constant(l, 0))) || !comma(l) { return false; }
    }
    return lex(l);
}
fn push_type(l: Lexer&, item: TypeDef) -> i64, bool {
    if !charge(l.schema, l.ws, storage_size(item)) { return RAW, false; }
    let id = l.schema.types.len;
    l.schema.types.push(item);
    return id, true;
}
fn primitive(text: const u8[:]) -> u8 {
    if text == "byte" || text == "i8" { return BYTE; }
    if text == "i16" { return I16; }
    if text == "i32" { return I32; }
    if text == "i64" { return I64; }
    if text == "bool" { return BOOL; }
    if text == "double" { return DOUBLE; }
    if text == "string" || text == "binary" { return STRING; }
    if text == "uuid" { return UUID; }
    if text == "map" { return MAP; }
    if text == "set" { return SET; }
    if text == "list" { return LIST; }
    return STOP;
}
recursive fn field_type(l: Lexer&, depth: u32 = 0) -> i64, bool {
    let name = l.token;
    let kind = primitive(word(l));
    var item = TypeDef { kind: kind, scope: l.scope };
    if word(l) == "binary" { item.shape = Shape.Blob; }
    if !require(l, 1) { return RAW, false; }
    if kind == STOP { item.shape = Shape.Reference; item.target = name; }
    if kind == MAP || kind == SET || kind == LIST {
        if !enter(l.ws, depth, l.at as u64) { return RAW, false; }
        if word(l) == "cpp_type" && (!lex(l) || !require(l, 3)) { return RAW, false; }
        if !require(l, '<') { return RAW, false; }
        if kind == MAP {
            let key, ok = field_type(l, depth + 1);
            if !ok || !require(l, ',') { return RAW, false; }
            item.key = key;
        }
        let value, ok = field_type(l, depth + 1);
        if !ok || !require(l, '>') { return RAW, false; }
        item.value = value;
        if word(l) == "cpp_type" && (!lex(l) || !require(l, 3)) { return RAW, false; }
    }
    if !annotations(l) { return RAW, false; }
    return push_type(l, item);
}
fn add_member(l: Lexer&, owner: i64, f: Member) -> bool {
    let t = l.schema.types[owner];
    if !w::admit_extent(l.ws, t.count as u64, 1, l.ws.limits.members, l.at as u64, "IDL member limit") { return false; }
    for i in t.start..(t.start + t.count) {
        let other = l.schema.fields[i];
        if !w::key_work(l.ws, (f.name.end - f.name.start) as u64, l.at as u64) { return false; }
        if other.id == f.id || spelling(l.schema, other.name) == spelling(l.schema, f.name) {
            return w::fail(l.ws, e::Category.DuplicateField, f.name.start as u64, "duplicate IDL member name or id");
        }
    }
    if !charge(l.schema, l.ws, storage_size(f)) { return false; }
    l.schema.fields.push(f);
    l.schema.types[owner].count++;
    return true;
}
fn fields(l: Lexer&, owner: i64, end: u8) -> bool {
    var implicit: i64 = -1;
    let shape = l.schema.types[owner].shape;
    while l.code != end {
        var id = implicit;
        if l.code == 2 {
            let number, valid = idl_int(l);
            if !valid || !require(l, ':') { return false; }
            id = number;
        }
        if !fits(I16, id) { return w::fail(l.ws, e::Category.Range, l.at as u64, "field id must fit i16"); }
        if id <= implicit { implicit = id - 1; }
        var f = Member { id: id as i32 };
        if word(l) == "required" || word(l) == "optional" {
            f.presence = if word(l) == "required" { Presence.Required } else { Presence.Optional };
            if !lex(l) { return false; }
        }
        if shape == Shape.Union || shape == Shape.Result || shape == Shape.VoidResult { f.presence = Presence.Optional; }
        let type_id, ok = field_type(l);
        if !ok { return false; }
        if l.code == '&' && !lex(l) { return false; }
        f.type_id = type_id; f.name = l.token;
        if !require(l, 1) { return false; }
        if l.code == '=' {
            if !lex(l) { return false; }
            f.initial.start = l.token.start;
            if !constant(l, 0) { return false; }
            f.initial.end = l.previous_end;
        }
        if word(l) == "xsd_optional" && !lex(l) { return false; }
        if word(l) == "xsd_nillable" && !lex(l) { return false; }
        // XSD attributes describe an XML projection only. Keep their source
        // in the schema but do not add their field ids to a Thrift record.
        if word(l) == "xsd_attrs" {
            if !lex(l) || !require(l, '{') { return false; }
            var nesting: u32 = 1;
            while nesting != 0 {
                if l.code == 0 { return idl_error(l, "unterminated xsd_attrs"); }
                if l.code == '{' {
                    if !enter(l.ws, nesting, l.at as u64) { return false; }
                    nesting++;
                } else if l.code == '}' { nesting--; }
                if !lex(l) { return false; }
            }
        }
        if !annotations(l) || !comma(l) || !add_member(l, owner, f) { return false; }
    }
    return lex(l);
}
fn enumeration(l: Lexer&, owner: i64) -> bool {
    var value: i64 = 0;
    while l.code != '}' {
        let name = l.token;
        if !require(l, 1) { return false; }
        if l.code == '=' {
            if !lex(l) { return false; }
            let v, ok = idl_int(l);
            if !ok { return false; }
            value = v;
        }
        if !fits(I32, value) { return w::fail(l.ws, e::Category.Range, l.at as u64, "enum value must fit i32"); }
        if !annotations(l) || !comma(l) || !add_member(l, owner, Member { value as i32, name }) { return false; }
        value++;
    }
    return lex(l);
}
fn service(l: Lexer&, owner: i64) -> bool {
    while l.code != '}' {
        var method = Method { oneway: word(l) == "oneway" };
        if method.oneway && !lex(l) { return false; }
        var result_type = RAW;
        if word(l) == "void" { if !lex(l) { return false; } }
        else {
            if method.oneway { return idl_error(l, "oneway method must return void"); }
            let id, ok = field_type(l);
            if !ok { return false; }
            result_type = id;
        }
        method.name = l.token;
        if !require(l, 1) || !require(l, '(') { return false; }
        let args, valid = push_type(l, TypeDef { kind: STRUCT, shape: Shape.Record, start: l.schema.fields.len });
        if !valid || !fields(l, args, ')') { return false; }
        method.args = args;
        let result, good = push_type(l, TypeDef { kind: STRUCT, shape: if result_type == RAW { Shape.VoidResult } else { Shape.Result }, start: l.schema.fields.len });
        if !good { return false; }
        method.result = result;
        if result_type != RAW && !add_member(l, result, Member { 0, Span { 0, 7 }, result_type, Presence.Optional }) { return false; }
        if word(l) == "throws" {
            if method.oneway { return idl_error(l, "oneway method cannot throw"); }
            if !lex(l) || !require(l, '(') || !fields(l, result, ')') { return false; }
        }
        if !annotations(l) || !comma(l) { return false; }
        let t = l.schema.types[owner];
        for i in t.start..l.schema.methods.len {
            if !w::key_work(l.ws, (method.name.end - method.name.start) as u64, l.at as u64) { return false; }
            if spelling(l.schema, l.schema.methods[i].name) == spelling(l.schema, method.name) { return idl_error(l, "duplicate service method"); }
        }
        if !charge(l.schema, l.ws, storage_size(method)) { return false; }
        l.schema.methods.push(method);
        l.schema.types[owner].count++;
    }
    return lex(l);
}
fn definitions(l: Lexer&) -> bool {
    if !lex(l) { return false; }
    while l.code != 0 {
        let keyword = l.token;
        if !require(l, 1) { return false; }
        let kw = spelling(l.schema, keyword);
        if kw == "namespace" {
            if (l.code != '*' && l.code != 1) || !lex(l) || !require(l, 1) || !annotations(l) { return idl_error(l, "invalid namespace"); }
        } else if kw == "cpp_include" || kw == "include" {
            if kw == "include" && l.code == 3 {
                var path = Span { l.token.start + 1, l.token.end - 1 };
                for i in path.start..path.end {
                    if !w::work(l.ws, 1, i as u64) { return false; }
                    if l.schema.source[i] == '/' { path.start = i + 1; }
                }
                if path.end - path.start >= 7 && l.schema.source[path.end - 7..path.end] == ".thrift" { path.end -= 7; }
                if path.end == path.start { return idl_error(l, "empty Thrift include name"); }
                if !charge(l.schema, l.ws, storage_size(path)) { return false; }
                l.schema.includes.push(path);
            }
            if !require(l, 3) { return false; }
        } else if kw == "typedef" || kw == "const" {
            let id, ok = field_type(l);
            if !ok { return false; }
            let name = l.token;
            if !require(l, 1) { return false; }
            if kw == "typedef" {
                let alias, valid = push_type(l, TypeDef { kind: STOP, shape: Shape.Alias, name: name, scope: l.scope, value: id });
                if !valid || !annotations(l) { return false; }
            } else {
                if !require(l, '=') { return false; }
                let start = l.token.start;
                if !constant(l, 0) { return false; }
                let f = Member { name: name, type_id: id, initial: Span { start, l.previous_end } };
                for previous in l.schema.constants {
                    if !w::key_work(l.ws, (name.end - name.start) as u64, l.at as u64) { return false; }
                    if spelling(l.schema, l.schema.types[previous.type_id].scope) == spelling(l.schema, l.scope) &&
                       spelling(l.schema, previous.name) == spelling(l.schema, name) {
                        return w::fail(l.ws, e::Category.DuplicateField, name.start as u64, "duplicate IDL constant");
                    }
                }
                if !charge(l.schema, l.ws, storage_size(f)) { return false; }
                l.schema.constants.push(f);
            }
        } else {
            var t = TypeDef { kind: STRUCT, shape: Shape.Record, name: l.token, scope: l.scope, start: l.schema.fields.len };
            if kw == "exception" { t.shape = Shape.Exception; }
            else if kw == "union" { t.shape = Shape.Union; }
            else if kw == "enum" { t.shape = Shape.Enum; t.kind = I32; }
            else if kw == "service" { t.shape = Shape.Service; t.kind = STOP; t.start = l.schema.methods.len; }
            else if kw != "struct" { return idl_error(l, "unknown IDL definition"); }
            if !require(l, 1) { return false; }
            if t.shape == Shape.Service && word(l) == "extends" {
                if !lex(l) { return false; }
                t.target = l.token;
                if !require(l, 1) { return false; }
            }
            if word(l) == "xsd_all" && !lex(l) { return false; }
            if !require(l, '{') { return false; }
            let owner, ok = push_type(l, t);
            if !ok { return false; }
            if t.shape == Shape.Enum { if !enumeration(l, owner) { return false; } }
            else if t.shape == Shape.Service { if !service(l, owner) { return false; } }
            else if !fields(l, owner, '}') { return false; }
            if !annotations(l) { return false; }
        }
        if !comma(l) { return false; }
    }
    return true;
}
fn find_type(s: Schema&, name: const u8[:], scope: Span, ws: w::DecodeWorkspace&) -> i64, bool {
    var split: i64 = 0;
    while split < name.len && name[split] != '.' { if !w::work(ws, 1, 0) { return RAW, false; } split++; }
    for t, i in s.types {
        if !w::key_work(ws, 1, 0) { return RAW, false; }
        if t.name.start == t.name.end { continue; }
        if !w::key_work(ws, name.len as u64 + (scope.end - scope.start) as u64, 0) { return RAW, false; }
        if split == name.len {
            if spelling(s, t.scope) == spelling(s, scope) && spelling(s, t.name) == name { return i, true; }
        } else if spelling(s, t.scope) == name[..split] && spelling(s, t.name) == name[split + 1..] { return i, true; }
    }
    return RAW, w::fail(ws, e::Category.UnknownField, 0, "unresolved Thrift type");
}
fn resolve(s: Schema&, id: i64) -> i64 {
    if id == RAW { return RAW; }
    let t = s.types[id];
    return if t.shape == Shape.Alias || t.shape == Shape.Reference { t.value } else { id };
}
fn bind_schema(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    for include in s.includes {
        var supplied = false;
        for scope in s.modules {
            if !w::key_work(ws, (include.end - include.start) as u64, include.start as u64) { return false; }
            if spelling(s, scope) == spelling(s, include) { supplied = true; break; }
        }
        if !supplied { return w::fail(ws, e::Category.UnknownField, include.start as u64, "missing Thrift include module"); }
    }
    for i in s.types.len {
        let t = s.types[i];
        if t.name.start != t.name.end {
            let first, valid = find_type(s, spelling(s, t.name), t.scope, ws);
            if !valid || first != i { return w::fail(ws, e::Category.DuplicateField, t.name.start as u64, "duplicate IDL type"); }
        }
        if t.target.start != t.target.end {
            let target, valid = find_type(s, spelling(s, t.target), t.scope, ws);
            if !valid { return false; }
            if (t.shape == Shape.Service) != (s.types[target].shape == Shape.Service) { return mismatch(ws, t.target.start as u64, "invalid service reference"); }
            s.types[i].value = target;
        }
    }
    for i in s.types.len {
        if !w::work(ws, 1, 0) { return false; }
        let t = s.types[i];
        if t.shape != Shape.Alias && t.shape != Shape.Reference && t.shape != Shape.Service { continue; }
        var id = t.value;
        var count: i64 = 0;
        while id != RAW && (s.types[id].shape == Shape.Reference || s.types[id].shape == Shape.Alias || s.types[id].shape == Shape.Service) {
            if !w::work(ws, 1, t.name.start as u64) { return false; }
            count++;
            if count > s.types.len { return mismatch(ws, t.name.start as u64, "cyclic IDL alias or service inheritance"); }
            id = s.types[id].value;
        }
        if t.shape != Shape.Service { s.types[i].value = id; s.types[i].kind = s.types[id].kind; }
    }
    for t in s.types {
        if !w::work(ws, 1, 0) { return false; }
        if t.shape == Shape.Result || t.shape == Shape.VoidResult {
            for i in t.start..(t.start + t.count) {
                if !w::work(ws, 1, 0) { return false; }
                let f = s.fields[i];
                if (t.shape == Shape.VoidResult || i != t.start) && (f.id == 0 || s.types[resolve(s, f.type_id)].shape != Shape.Exception) {
                    return mismatch(ws, f.name.start as u64, "throws requires a nonzero exception field");
                }
            }
        }
    }
    return true;
}
fn schema_bytes(s: Schema&, text: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_native_bytes(ws, s.source.len as u64, text.len as u64, 0) || !charge(s, ws, text.len as u64) ||
       !goose_wire_unicode::validate_text(text, ws) { return false; }
    var at: i64 = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        s.source.append(text[at..end]);
        if !w::cancellation_probe(ws, (end - at) as u64, at as u64) { return false; }
        at = end;
    }
    return true;
}
fn module_body(s: Schema&, scope: const u8[:], text: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let from = s.source.len;
    if !schema_bytes(s, scope, ws) { return false; }
    let start = s.source.len;
    if scope.len != 0 {
        if !charge(s, ws, storage_size(Span {})) { return false; }
        s.modules.push(Span { from, start });
    }
    if !schema_bytes(s, text, ws) { return false; }
    var l = Lexer { s, ws, start, s.source.len, Span { from, start } };
    return definitions(l);
}
fn discard(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    let amount = s.billed;
    s.published = false; s.billed = 0; s.application_exception = RAW;
    s.source.resize(0, 0); s.types.resize(0, TypeDef {}); s.fields.resize(0, Member {});
    s.methods.resize(0, Method {}); s.constants.resize(0, Member {});
    s.modules.resize(0, Span {}); s.includes.resize(0, Span {});
    return s.workspace_id != ws.identity || s.generation != ws.generation || w::release_result(ws, amount, 0);
}
fn begin_schema(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Thrift, ws.limits, 0) || !discard(s, ws) { return false; }
    s.workspace_id = ws.identity; s.generation = ws.generation;
    if !schema_bytes(s, "success", ws) || !module_body(s, "", "exception TApplicationException {1:string message,2:i32 type}", ws) {
        discard(s, ws); return false;
    }
    s.application_exception = 0;
    return true;
}
fn building(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    return (s.workspace_id == ws.identity && s.generation == ws.generation && ws.state == m::State.Active && !s.published) ||
        w::fail(ws, e::Category.APIState, 0, "not building this Thrift schema");
}
fn add_module(s: Schema&, prefix: const u8[:], input: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !building(s, ws) { return false; }
    if !w::admit_input(ws, input.len as u64, 0) || !module_body(s, prefix, input, ws) { discard(s, ws); return false; }
    return true;
}
fn finish_schema(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    if !building(s, ws) { return false; }
    if !bind_schema(s, ws) || !validate_initializers(s, ws) { discard(s, ws); return false; }
    s.published = true; ws.state = m::State.Complete;
    return true;
}
fn compile_idl(input: const u8[:], s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    return begin_schema(s, ws) && add_module(s, "", input, ws) && finish_schema(s, ws);
}
