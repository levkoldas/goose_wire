namespace goose_wire_avro;
import std;
import model;
import tape;
import workspace;
import error;
import json_format;
import integer;
import cbor_keys;

// Apache Avro 1.12, Schema declaration, Parsing Canonical Form and fingerprints:
// https://avro.apache.org/docs/1.12.0/specification/
// A compiled schema is an immutable graph, not an expanded tree. A named type
// is entered *before* its fields: self references consume one edge, not a copy.
// Names point into the canonical form. Only aliases need separate name storage.
let ABSENT: u32 = 0xFFFFFFFF;
enum Kind { Null, Boolean, Int, Long, Float, Double, Bytes, String, Fixed, Enum, Record, Array, Map, Union, Reference }
enum Logical { Plain, Decimal, BigDecimal, UUID, Date, TimeMillis, TimeMicros, TimestampMillis, TimestampMicros, TimestampNanos, LocalTimestampMillis, LocalTimestampMicros, LocalTimestampNanos, Duration }
struct Span { start: i64 = 0, end: i64 = 0 }
struct Entry {
    name: Span = Span {}, aliases: Span = Span {}, target: u32 = ABSENT,
    default_token: u32 = ABSENT, binary_default: Span = Span {}
}
struct Lookup { ordinal: u32, alias: u32 = ABSENT }
struct Type {
    kind: Kind, name: Span = Span {}, namespace_name: Span = Span {}, aliases: Span = Span {},
    start: i64 = 0, count: i64 = 0, item: u32 = ABSENT, size: i64 = 0,
    lookup: Span = Span {},
    fallback: i64 = -1, logical: Logical = Logical.Plain, scale: i64 = 0, precision: i64 = 0
}
root struct Schema {
    source: u8[>..<] = [], canonical: u8[>..<] = [], types: Type[>..<] = [],
    entries: Entry[>..<] = [], aliases: Span[>..<] = [], alias_text: u8[>..<] = [],
    lookup: Lookup[>..<] = [],
    defaults: u8[>..<] = [], fingerprint: u64 = 0, compiled: bool = false,
    billed: u64 = 0, identity: u64 = goose_wire_model::issue_identity()
}
fn clear_schema(s: Schema&) {
    s.compiled = false; s.fingerprint = 0; s.billed = 0;
    s.identity = goose_wire_model::issue_identity();
    s.source.resize(0, 0); s.canonical.resize(0, 0); s.types.resize(0, Type { Kind.Null });
    s.entries.resize(0, Entry {}); s.aliases.resize(0, Span {}); s.alias_text.resize(0, 0); s.defaults.resize(0, 0);
    s.lookup.resize(0, Lookup { 0 });
}
fn schema_storage(s: Schema&, n: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::reserve_result(ws, n, 0) { return false; }
    s.billed += n;
    return true;
}
fn copy_chunks(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, text.len as u64, 0) ||
       !goose_wire_workspace::work(ws, text.len as u64, 0) { return false; }
    var at: i64 = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        out.append(text[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, 0) { return false; }
        at = end;
    }
    return true;
}
fn pcf(s: Schema&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return schema_storage(s, text.len as u64, ws) && copy_chunks(s.canonical, text, ws);
}
let RABIN_POLYNOMIAL: u64 = 0xC15D213AA4D7A795;
fn rabin_table() -> u64[256] {
    var table: u64[256] = [0; 256];
    for i in 256 {
        var value = i as u64;
        for bit in 8 {
            if value & 1 != 0 { value = (value >> 1) ^ RABIN_POLYNOMIAL; } else { value >>= 1; }
        }
        table[i] = value;
    }
    return table;
}
let RABIN_TABLE: u64[256] = rabin_table();
fn fingerprint64(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !goose_wire_workspace::work(ws, text.len as u64, 0) { return 0, false; }
    var crc = RABIN_POLYNOMIAL;
    for byte, i in text {
        crc = (crc >> 8) ^ RABIN_TABLE[(crc ^ byte) & 255];
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, i as u64) { return 0, false; }
    }
    return crc, true;
}
fn name(s: Schema&, span: Span) -> const u8[:] { s.canonical[span.start..span.end] }
fn short_name(s: Schema&, t: Type) -> const u8[:] {
    if t.namespace_name.start == t.namespace_name.end { return name(s, t.name); }
    return s.canonical[t.namespace_name.end + 1..t.name.end];
}
fn payload(d: goose_wire_tape::DocumentOwner&, i: u32) -> const u8[:] {
    let t = d.tokens[i];
    return d.bytes[(t.a as i64)..((t.a + t.b) as i64)];
}
fn text_at(d: goose_wire_tape::DocumentOwner&, i: u32) -> const u8[:] {
    if i == ABSENT || d.tokens[i].kind != goose_wire_model::TEXT { return d.bytes[..0]; }
    return payload(d, i);
}
fn equal_name(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::key_work(ws, 1, 0) || a.len != b.len { return false; }
    var i: i64 = 0;
    while i < a.len {
        let end = i + min(a.len - i, 256);
        if !goose_wire_workspace::key_work(ws, (end - i) as u64, 0) || a[i..end] != b[i..end] { return false; }
        i = end;
    }
    return true;
}
fn field(d: goose_wire_tape::DocumentOwner&, i: u32, key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {
    if i == ABSENT || !goose_wire_model::associative(d.tokens[i].kind) { return ABSENT; }
    var j = i + 1;
    while j < d.tokens[i].next {
        if d.tokens[j].kind == goose_wire_model::TEXT && equal_name(payload(d, j), key, ws) { return j + 1; }
        if !goose_wire_workspace::work(ws, 1, 0) { return ABSENT; }
        j = d.tokens[d.tokens[j].next].next;
    }
    return ABSENT;
}
fn natural(d: goose_wire_tape::DocumentOwner&, i: u32, missing: i64 = -1) -> i64 {
    if i == ABSENT { return missing; }
    if d.tokens[i].kind != goose_wire_model::DECIMAL || d.tokens[i].b > 10 { return -1; }
    let v, ok = goose_wire_integer::parse_decimal(payload(d, i));
    if !ok || v.lo > 2147483647 { return -1; }
    return v.lo as i64;
}
fn invalid_schema(ws: goose_wire_workspace::DecodeWorkspace&, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, detail);
}
fn kind_for(label: const u8[:], object: bool) -> Kind {
    if label == "null" { return Kind.Null; }
    if label == "boolean" { return Kind.Boolean; }
    if label == "int" { return Kind.Int; }
    if label == "long" { return Kind.Long; }
    if label == "float" { return Kind.Float; }
    if label == "double" { return Kind.Double; }
    if label == "bytes" { return Kind.Bytes; }
    if label == "string" { return Kind.String; }
    if object {
        if label == "record" || label == "error" { return Kind.Record; }
        if label == "enum" { return Kind.Enum; }
        if label == "fixed" { return Kind.Fixed; }
        if label == "array" { return Kind.Array; }
        if label == "map" { return Kind.Map; }
    }
    return Kind.Reference;
}
fn named(k: Kind) -> bool { k == Kind.Record || k == Kind.Enum || k == Kind.Fixed }
fn valid_name(text: const u8[:], dotted: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    var last: i64 = -1;
    for c, pos in text {
        if !goose_wire_workspace::key_work(ws, 1, pos as u64) { return -1, false; }
        if c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' { continue; }
        if pos == last + 1 { return -1, false; }
        if c == '.' && dotted { last = pos; }
        else if c < '0' || c > '9' { return -1, false; }
    }
    return last, text.len > last + 1;
}
fn logical_type(t: Type&, d: goose_wire_tape::DocumentOwner&, i: u32, ws: goose_wire_workspace::DecodeWorkspace&) {
    // Unknown or invalid annotations must leave the underlying schema usable.
    let key = text_at(d, field(d, i, "logicalType", ws));
    if key == "decimal" && (t.kind == Kind.Bytes || t.kind == Kind.Fixed) {
        let precision = natural(d, field(d, i, "precision", ws));
        let scale = natural(d, field(d, i, "scale", ws), 0);
        if precision < 1 || scale < 0 || scale > precision { return; }
        if t.kind == Kind.Fixed && (t.size == 0 || precision > (t.size * 8 - 1) * 0.3010299956639812) { return; }
        t.precision = precision; t.scale = scale; t.logical = Logical.Decimal;
    } else if key == "uuid" && (t.kind == Kind.String || t.kind == Kind.Fixed && t.size == 16) { t.logical = Logical.UUID; }
    else if key == "duration" && t.kind == Kind.Fixed && t.size == 12 { t.logical = Logical.Duration; }
    else if key == "big-decimal" && t.kind == Kind.Bytes { t.logical = Logical.BigDecimal; }
    else if t.kind == Kind.Int {
        if key == "date" { t.logical = Logical.Date; }
        else if key == "time-millis" { t.logical = Logical.TimeMillis; }
    } else if t.kind == Kind.Long {
        if key == "time-micros" { t.logical = Logical.TimeMicros; }
        else if key == "timestamp-millis" { t.logical = Logical.TimestampMillis; }
        else if key == "timestamp-micros" { t.logical = Logical.TimestampMicros; }
        else if key == "timestamp-nanos" { t.logical = Logical.TimestampNanos; }
        else if key == "local-timestamp-millis" { t.logical = Logical.LocalTimestampMillis; }
        else if key == "local-timestamp-micros" { t.logical = Logical.LocalTimestampMicros; }
        else if key == "local-timestamp-nanos" { t.logical = Logical.LocalTimestampNanos; }
    }
}
fn aliases(s: Schema&, d: goose_wire_tape::DocumentOwner&, i: u32, ns: Span, ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    let a = field(d, i, "aliases", ws);
    if a == ABSENT { return Span {}, ws.error.category == goose_wire_error::Category.None; }
    if d.tokens[a].kind != goose_wire_model::SEQUENCE { return Span {}, invalid_schema(ws, "aliases must be an array"); }
    let start = s.aliases.len;
    var j = a + 1;
    while j < d.tokens[a].next {
        if d.tokens[j].kind != goose_wire_model::TEXT { return Span {}, invalid_schema(ws, "alias must be a string"); }
        let text = payload(d, j);
        var qualify = ns.end != ns.start;
        if qualify {
            for c in text {
                if !goose_wire_workspace::work(ws, 1, 0) { return Span {}, false; }
                if c == '.' { qualify = false; break; }
            }
        }
        let at = s.alias_text.len;
        if qualify {
            if !schema_storage(s, (ns.end - ns.start) as u64 + 1, ws) || !copy_chunks(s.alias_text, name(s, ns), ws) { return Span {}, false; }
            s.alias_text.push('.');
        }
        if !schema_storage(s, storage_size(Span {}) + text.len as u64, ws) || !copy_chunks(s.alias_text, text, ws) { return Span {}, false; }
        s.aliases.push(Span { at, s.alias_text.len });
        j++;
    }
    return Span { start, s.aliases.len }, true;
}
fn has_alias(s: Schema&, group: Span, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    for alias in s.aliases[group.start..group.end] {
        if equal_name(s.alias_text[alias.start..alias.end], text, ws) { return true; }
        if ws.error.category != goose_wire_error::Category.None { return false; }
    }
    return false;
}
fn admit_level(depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // An application may raise the logical limit; never remove the independent
    // native stack ceiling for recursive named schemas (including zero-byte cycles).
    return goose_wire_workspace::admit_extent(ws, depth, 0, min(ws.limits.depth, 128), 0, "Avro nesting limit exceeded") && goose_wire_workspace::work(ws, 1, 0);
}
// Compact reusable indexes for wide records and symbol tables. Indexing
// aliases separately keeps wire order stable and never accepts aliases as
// writer field names. Tiny schemas keep a linear, allocation-free lookup.
fn lookup_name(s: Schema&, t: Type, item: Lookup) -> const u8[:] {
    if item.alias == ABSENT { return name(s, s.entries[t.start + item.ordinal].name); }
    let a = s.aliases[item.alias];
    return s.alias_text[a.start..a.end];
}
fn build_index(s: Schema&, t: Type&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if t.count <= 8 {
        var prior = t;
        for i in t.count {
            prior.count = i;
            if find_entry(s, prior, name(s, s.entries[t.start + i].name), false, ws) != -1 {
                return invalid_schema(ws, "duplicate field, symbol or union branch");
            }
            if ws.error.category != goose_wire_error::Category.None { return false; }
        }
        return true;
    }
    t.lookup.start = s.lookup.len;
    for pos in t.count {
        let group = s.entries[t.start + pos].aliases;
        let n = 1 + group.end - group.start;
        if !schema_storage(s, n as u64 * storage_size(Lookup { 0 }), ws) || !goose_wire_workspace::work(ws, 1, 0) { return false; }
        s.lookup.push(Lookup { pos as u32 });
        for idx in group.start..group.end {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            s.lookup.push(Lookup { pos as u32, idx as u32 });
        }
    }
    t.lookup.end = s.lookup.len;
    sort(s.lookup[t.lookup.start..t.lookup.end]) { a, b =>
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(lookup_name(s, t, a), lookup_name(s, t, b), ws);
        if !ok { return false from build_index; }
        cmp < 0 || cmp == 0 && a.alias > b.alias
    };
    for i in t.lookup.start + 1..t.lookup.end {
        let prev = s.lookup[i - 1]; let current = s.lookup[i];
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if prev.alias == ABSENT && current.alias == ABSENT && equal_name(lookup_name(s, t, prev), lookup_name(s, t, current), ws) {
            return invalid_schema(ws, "duplicate field, symbol or union branch");
        }
    }
    return ws.error.category == goose_wire_error::Category.None;
}
fn find_entry(s: Schema&, t: Type, label: const u8[:], accept_alias: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var found: i64 = -1;
    if t.lookup.start != t.lookup.end {
        var low = t.lookup.start; var high = t.lookup.end;
        while low < high {
            let middle = low + (high - low) / 2;
            let cmp, ok = goose_wire_cbor_keys::bytes_compare(lookup_name(s, t, s.lookup[middle]), label, ws);
            if !ok { return -1; }
            if cmp < 0 { low = middle + 1; } else { high = middle; }
        }
        while low < t.lookup.end {
            let item = s.lookup[low]; low++;
            if !accept_alias && item.alias != ABSENT || !equal_name(lookup_name(s, t, item), label, ws) { break; }
            if found != -1 && found != item.ordinal {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "ambiguous reader field alias"); return -1;
            }
            found = item.ordinal;
            if !accept_alias { break; }
        }
        return found;
    }
    for pos in t.count {
        let item = s.entries[t.start + pos];
        if equal_name(name(s, item.name), label, ws) || accept_alias && has_alias(s, item.aliases, label, ws) {
            if !accept_alias { return pos; }
            if found != -1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "ambiguous reader field alias"); return -1; }
            found = pos;
        }
        if ws.error.category != goose_wire_error::Category.None { return -1; }
    }
    return found;
}
fn entries(s: Schema&, t: Type&, n: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_extent(ws, s.entries.len as u64, n, 0x7FFFFFFF, 0, "Avro schema edge limit") ||
       !schema_storage(s, n * storage_size(Entry {}), ws) || !goose_wire_workspace::work(ws, n, 0) { return false; }
    t.start = s.entries.len; t.count = n as i64;
    var left = t.count;
    while left != 0 {
        let batch = min(left, 256);
        s.entries.resize(s.entries.len + batch, Entry {});
        if !goose_wire_workspace::cancellation_probe(ws, batch as u64, 0) { return false; }
        left -= batch;
    }
    return true;
}
recursive fn compile_node(s: Schema&, d: goose_wire_tape::DocumentOwner&, i: u32, enclosing: Span, depth: u32,
                ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    if !admit_level(depth, ws) { return 0, false; }
    if i == ABSENT { return 0, invalid_schema(ws, "missing Avro type"); }
    let object = d.tokens[i].kind == goose_wire_model::MAP;
    let union_type = d.tokens[i].kind == goose_wire_model::SEQUENCE;
    let label = text_at(d, if object { field(d, i, "type", ws) } else { i });
    let kind = if union_type { Kind.Union } else { kind_for(label, object) };
    if kind == Kind.Reference {
        let dot, valid = valid_name(label, true, ws);
        if !valid { return 0, invalid_schema(ws, "invalid Avro type name"); }
        for t, idx in s.types {
            if !goose_wire_workspace::work(ws, 1, 0) { return 0, false; }
            if !named(t.kind) { continue; }
            if dot >= 0 && equal_name(name(s, t.name), label, ws) || dot < 0 && equal_name(short_name(s, t), label, ws) && equal_name(name(s, t.namespace_name), name(s, enclosing), ws) {
                if !pcf(s, "\"", ws) || !repeat_name(s, t.name, ws) || !pcf(s, "\"", ws) { return 0, false; }
                return idx as u32, true;
            }
        }
        return 0, invalid_schema(ws, "undefined Avro type reference");
    }
    let id = s.types.len as u32;
    var t = Type { kind };
    if !schema_storage(s, storage_size(t), ws) { return 0, false; }
    s.types.push(t);
    if kind == Kind.Union {
        if d.tokens[i].c == 0 { return 0, invalid_schema(ws, "empty Avro union"); }
        // Unions cannot be union branches, so their label can retain the
        // local parsing canonical form for resolution inside evolved records.
        t.name.start = s.canonical.len;
        if !entries(s, t, d.tokens[i].c, ws) || !pcf(s, "[", ws) { return 0, false; }
        var j = i + 1;
        for pos in t.count {
            if d.tokens[j].kind == goose_wire_model::SEQUENCE { return 0, invalid_schema(ws, "union cannot directly contain union"); }
            if pos != 0 && !pcf(s, ",", ws) { return 0, false; }
            let child, ok = compile_node(s, d, j, enclosing, depth + 1, ws);
            if !ok { return 0, false; }
            let branch = s.types[child];
            s.entries[t.start + pos] = Entry { name: branch.name, target: child };
            j = d.tokens[j].next;
        }
        if !build_index(s, t, ws) || !pcf(s, "]", ws) { return 0, false; }
        t.name.end = s.canonical.len;
    } else if kind == Kind.Array || kind == Kind.Map {
        if !pcf(s, "{\"type\":\"", ws) { return 0, false; }
        t.name.start = s.canonical.len;
        if !pcf(s, label, ws) { return 0, false; }
        t.name.end = s.canonical.len;
        if !pcf(s, if kind == Kind.Array { "\",\"items\":" } else { "\",\"values\":" }, ws) { return 0, false; }
        let child, ok = compile_node(s, d, field(d, i, if kind == Kind.Array { "items" } else { "values" }, ws), enclosing, depth + 1, ws);
        if !ok || !pcf(s, "}", ws) { return 0, false; }
        t.item = child;
    } else if named(kind) {
        if !compile_named(s, d, i, enclosing, depth, id, t, ws) { return 0, false; }
    } else {
        if !pcf(s, "\"", ws) { return 0, false; }
        t.name.start = s.canonical.len;
        if !pcf(s, label, ws) { return 0, false; }
        t.name.end = s.canonical.len;
        if !pcf(s, "\"", ws) { return 0, false; }
    }
    if object { logical_type(t, d, i, ws); }
    s.types[id] = t;
    return id, ws.error.category == goose_wire_error::Category.None;
}
// Never retain a slice of the canonical arena across its own growth.
fn repeat_name(s: Schema&, span: Span, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count = (span.end - span.start) as u64;
    if !goose_wire_workspace::admit_native_bytes(ws, s.canonical.len as u64, count, 0) || !schema_storage(s, count, ws) { return false; }
    for j in span.start..span.end {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let c = s.canonical[j]; s.canonical.push(c);
    }
    return true;
}
recursive fn compile_named(s: Schema&, d: goose_wire_tape::DocumentOwner&, i: u32, enclosing: Span, depth: u32, id: u32,
                 t: Type&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let label = text_at(d, field(d, i, "name", ws));
    let dot, valid = valid_name(label, true, ws);
    if !valid { return invalid_schema(ws, "invalid Avro named type"); }
    if !pcf(s, "{\"name\":\"", ws) { return false; }
    t.name.start = s.canonical.len;
    if dot >= 0 { t.namespace_name = Span { t.name.start, t.name.start + dot }; }
    else {
        let ns = field(d, i, "namespace", ws);
        if ns != ABSENT {
            if d.tokens[ns].kind != goose_wire_model::TEXT { return invalid_schema(ws, "invalid namespace"); }
            let prefix = payload(d, ns);
            if prefix.len > 0 {
                let end, ok = valid_name(prefix, true, ws);
                if !ok { return invalid_schema(ws, "invalid namespace"); }
                if !pcf(s, prefix, ws) { return false; }
            }
        } else if !repeat_name(s, enclosing, ws) { return false; }
        t.namespace_name = Span { t.name.start, s.canonical.len };
        if s.canonical.len != t.name.start && !pcf(s, ".", ws) { return false; }
    }
    if !pcf(s, label, ws) { return false; }
    t.name.end = s.canonical.len;
    if kind_for(name(s, t.name), false) != Kind.Reference { return invalid_schema(ws, "cannot redefine primitive"); }
    for old in s.types[..(id as i64)] {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if named(old.kind) && equal_name(name(s, old.name), name(s, t.name), ws) { return invalid_schema(ws, "duplicate Avro fullname"); }
    }
    let names, ok = aliases(s, d, i, t.namespace_name, ws);
    if !ok { return false; }
    t.aliases = names;
    s.types[id] = t;
    if t.kind == Kind.Fixed {
        t.size = natural(d, field(d, i, "size", ws));
        if t.size < 0 { return invalid_schema(ws, "invalid fixed size"); }
        var size: u8[..20] = []; format(size, t.size);
        return pcf(s, "\",\"type\":\"fixed\",\"size\":", ws) && pcf(s, size, ws) && pcf(s, "}", ws);
    }
    let record = t.kind == Kind.Record;
    let items = field(d, i, if record { "fields" } else { "symbols" }, ws);
    if items == ABSENT || d.tokens[items].kind != goose_wire_model::SEQUENCE { return invalid_schema(ws, "expected fields or symbols array"); }
    if record && !goose_wire_workspace::admit_extent(ws, 0, d.tokens[items].c, ws.limits.members, 0, "record field limit") { return false; }
    if !entries(s, t, d.tokens[items].c, ws) || !pcf(s, if record { "\",\"type\":\"record\",\"fields\":[" } else { "\",\"type\":\"enum\",\"symbols\":[" }, ws) { return false; }
    var j = items + 1;
    for pos in t.count {
        let symbol = text_at(d, if record { field(d, j, "name", ws) } else { j });
        let last, good = valid_name(symbol, false, ws);
        if !good { return invalid_schema(ws, "invalid field name or enum symbol"); }
        if pos > 0 && !pcf(s, ",", ws) { return false; }
        if !pcf(s, if record { "{\"name\":\"" } else { "\"" }, ws) { return false; }
        var entry = Entry {}; entry.name.start = s.canonical.len;
        if !pcf(s, symbol, ws) { return false; }
        entry.name.end = s.canonical.len;
        if record {
            let order = field(d, j, "order", ws);
            if order != ABSENT {
                let rule = text_at(d, order);
                if rule != "ascending" && rule != "descending" && rule != "ignore" { return invalid_schema(ws, "invalid field order"); }
            }
            let alt, valid_alias = aliases(s, d, j, Span {}, ws);
            if !valid_alias || !pcf(s, "\",\"type\":", ws) { return false; }
            entry.aliases = alt; entry.default_token = field(d, j, "default", ws);
            let child, built = compile_node(s, d, field(d, j, "type", ws), t.namespace_name, depth + 1, ws);
            if !built || !pcf(s, "}", ws) { return false; }
            entry.target = child;
        } else if !pcf(s, "\"", ws) { return false; }
        s.entries[t.start + pos] = entry;
        j = d.tokens[j].next;
    }
    if !build_index(s, t, ws) { return false; }
    if !record {
        let fallback = field(d, i, "default", ws);
        if fallback != ABSENT {
            t.fallback = find_entry(s, t, text_at(d, fallback), false, ws);
            if t.fallback == -1 { return invalid_schema(ws, "unknown default enum symbol"); }
        }
    }
    return pcf(s, "]}", ws);
}
fn read_json(input: const u8[:], d: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::begin(d, ws, goose_wire_model::Domain.Wire, 1, goose_wire_tape::Storage.Scratch) { return false; }
    var parser = goose_wire_json::Parser { started: true, saved: goose_wire_workspace::mark(ws),
        generation: ws.generation, epoch: d.epoch, workspace_id: ws.identity, owner_id: d.identity,
        options_id: ws.options_id, limits: ws.limits, name_profile: ws.name_profile, name_binding: ws.name_binding };
    let result = goose_wire_json::feed(parser, input, true, d, ws);
    if result.status != goose_wire_json::Status.ValueComplete { return false; }
    ws.state = goose_wire_model::State.Active;
    return true;
}
