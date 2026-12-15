namespace goose_wire_orc;
import std;
import workspace;
import model;
import columnar;
import unicode;
import protobuf_wire;
import orc_common;
import orc_compression;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
namespace p = goose_wire_protobuf;
namespace m = goose_wire_model;

// https://orc.apache.org/specification/ORCv1/#file-tail
// Tail-relative spans survive arena growth and need no references into a
// compressed input. Stream and stripe offsets, by contrast, are file offsets.
struct Span { start: i64 = 0, end: i64 = 0 }
struct Stripe { offset: i64 = 0, data: i64 = 0, footer: i64 = 0, end: i64 = 0, rows: i64 = 0, first_row: i64 = 0 }
struct Type {
    kind: u8 = 0, parent: i64 = -1, ordinal: i64 = 0, first: i64 = 0, children: i64 = 0,
    name: Span = Span {}, width: i64 = 0, precision: i32 = 0, scale: i32 = 0,
    crs: Span = Span {}, algorithm: u8 = 0, contains_union: bool = false
}
struct Attribute { id: i64, key: Span, value: Span }
struct Statistics {
    count: u64 = 0, has_count: bool = false, has_null: bool = true, bytes: u64 = 0,
    // Type discriminator is the ColumnStatistics field number. Floating-point
    // fields retain IEEE bits; string and decimal ranges refer into the tail.
    field: u32 = 0, present: u32 = 0,
    minimum: i64 = 0, maximum: i64 = 0, sum: i64 = 0,
    lower: Span = Span {}, upper: Span = Span {}, total: Span = Span {},
    minimum_nanos: i64 = 0, maximum_nanos: i64 = 0, raw: Span = Span {}
}
root struct File {
    rows: i64 = 0, codec: Codec = Codec {}, stride: i64 = 0, version: i64 = 0,
    writer: i64 = 0, writer_version: i64 = 0, software: Span = Span {}, calendar: i64 = 0,
    tail: u8[>..<] = [], stripes: Stripe[>..<] = [], types: Type[>..<] = [],
    children: i64[>..<] = [], metadata: Attribute[>..<] = [],
    statistics: Statistics[>..<] = [], stripe_statistics: Statistics[>..<] = []
}
struct Pipeline {
    // Unaddressed physical child slots: per child for structs/lists/maps,
    // distributed across alternatives by union_slots for C++ unions.
    encoding: u8 = 0, padding: u32 = 0, dictionary: i64 = 0, bloom_encoding: i64 = 0,
    streams: Span[9] = [Span {}; 9], rows: i64 = 0, union_count: i64 = 0, zone: i64 = -1
}
fn slice(bytes: const u8[:], span: Span) -> const u8[:] { return bytes[span.start..span.end]; }
fn span_of(field: p::Field, base: i64) -> Span { Span { base + field.payload, base + field.end } }
fn malformed(ws: w::DecodeWorkspace&, at: i64) -> bool { bad(ws, at, "invalid ORC protobuf metadata") }
fn room(ws: w::DecodeWorkspace&, count: i64, bytes: u64) -> bool {
    return w::admit_extent(ws, count as u64, 1, ws.limits.pieces, 0, "ORC metadata item limit exceeded") && w::reserve(ws, bytes, 0);
}
fn clear_file(file: File&) {
    file.rows = 0; file.codec = Codec {}; file.stride = 0; file.version = 0; file.writer = 0;
    file.writer_version = 0; file.software = Span {}; file.calendar = 0;
    file.tail.resize(0, 0); file.stripes.resize(0, Stripe {}); file.types.resize(0, Type {}); file.children.resize(0, 0);
    file.metadata.resize(0, Attribute { -1, Span {}, Span {} });
    file.statistics.resize(0, Statistics {}); file.stripe_statistics.resize(0, Statistics {});
}
fn parse_stats(bytes: const u8[:], span: Span, ws: w::DecodeWorkspace&) -> Statistics, bool {
    var s = Statistics { raw: span };
    let data = slice(bytes, span);
    var at = 0;
    while at < data.len {
        let f, ok = p::read_field(data, at, ws, true);
        if !ok { return s, false; }
        if f.number == 1 || f.number == 10 || f.number == 11 {
            if f.wire != 0 { return s, malformed(ws, at); }
            if f.number == 1 { s.count = f.bits; s.has_count = true; }
            if f.number == 10 { s.has_null = f.bits != 0; }
            if f.number == 11 { s.bytes = f.bits; }
        } else if (f.number >= 2 && f.number <= 9) || f.number == 12 || f.number == 13 {
            if f.wire != 2 { return s, malformed(ws, at); }
            if s.field != 0 && s.field != f.number { return s, malformed(ws,at); }
            if s.field == 0 && f.number == 9 { s.maximum_nanos = 999999; }
            s.field = f.number;
            let sub = data[f.payload..f.end];
            let last: u32 = if s.field == 9 { 6 } else if s.field == 4 { 5 }
                else if s.field == 5 || s.field == 8 { 1 } else if s.field == 7 || s.field == 13 { 2 } else { 3 };
            var pos = 0;
            while pos < sub.len {
                let v, good = p::read_field(sub, pos, ws, true);
                if !good { return s, false; }
                if v.number > last { continue; }
                s.present |= 1 as u32 << v.number;
                if s.field == 13 { continue; }
                if s.field == 6 || (s.field == 4 && v.number != 3) {
                    if v.wire != 2 { return s, malformed(ws, at); }
                    let part = span_of(v, span.start + f.payload);
                    if !goose_wire_unicode::validate_text(slice(bytes,part),ws) { return s,false; }
                    if v.number == 1 || (v.number == 4 && (s.present & 2) == 0) { s.lower = part; }
                    if v.number == 2 || (v.number == 5 && (s.present & 4) == 0) { s.upper = part; }
                    if v.number == 3 { s.total = part; }
                } else if s.field == 5 && v.wire == 2 {
                    var cursor = v.payload;
                    while cursor < v.end {
                        let count, valid = p::consume_varint(sub[..v.end], cursor, ws);
                        if !valid { return s, false; }
                        s.sum = count as! i64;
                    }
                } else {
                    if v.wire != (if s.field == 3 { 1 } else { 0 }) { return s, malformed(ws, at); }
                    let raw = s.field == 3 || s.field == 12 || s.field == 5 || (s.field == 9 && v.number >= 5);
                    let value = if raw { v.bits as! i64 } else { p::unzigzag(v.bits) };
                    if s.field == 8 || s.field == 5 { s.sum = value; }
                    else if s.field == 9 {
                        if v.number == 3 || (v.number == 1 && (s.present & 8) == 0) { s.minimum = value; }
                        if v.number == 4 || (v.number == 2 && (s.present & 16) == 0) { s.maximum = value; }
                        if v.number >= 5 && (value < -999998 || value > 1000000) { return s,malformed(ws,at); }
                        if v.number == 5 { s.minimum_nanos = value-1; }
                        if v.number == 6 { s.maximum_nanos = value-1; }
                    } else if v.number == 1 { s.minimum = value; }
                    else if v.number == 2 { s.maximum = value; }
                    else if v.number == 3 { s.sum = value; }
                }
            }
        }
    }
    // Arrow passes signed pre-epoch remainders to the C++ ORC writer.
    // Normalize after parsing since protobuf field order is unspecified.
    // https://github.com/apache/orc/blob/main/c%2B%2B/src/ColumnWriter.cc (TimestampColumnWriter::add)
    if s.minimum_nanos < 0 {
        if (s.present & 10) == 0 || s.minimum == MIN_INT { return s,malformed(ws,at); }
        s.minimum--; s.minimum_nanos += 1000000;
    }
    if s.maximum_nanos < 0 {
        if (s.present & 20) == 0 || s.maximum == MIN_INT { return s,malformed(ws,at); }
        s.maximum--; s.maximum_nanos += 1000000;
    }
    return s, true;
}
fn add_stats(tail: const u8[:], span: Span, dst: Statistics[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let s, ok = parse_stats(tail, span, ws);
    if !ok || !room(ws, dst.len, storage_size(s)) { return false; }
    dst.push(s); return true;
}
fn metadata(file: File&, start: i64, ws: w::DecodeWorkspace&) -> bool {
    var pos = start;
    var count = 0;
    while pos < file.tail.len {
        let field, ok = p::read_field(file.tail, pos, ws, true);
        if !ok { return false; }
        if field.number != 1 { continue; }
        if field.wire != 2 || count >= file.stripes.len { return malformed(ws, pos); }
        let base = file.stripe_statistics.len;
        var cursor = field.payload;
        while cursor < field.end {
            let f, good = p::read_field(file.tail[..field.end], cursor, ws, true);
            if !good { return false; }
            if f.number == 1 {
                if f.wire != 2 { return malformed(ws, cursor); }
                if !add_stats(file.tail, span_of(f,0), file.stripe_statistics, ws) { return false; }
            }
        }
        if file.stripe_statistics.len - base != file.types.len { return malformed(ws, pos); }
        count++;
    }
    return count == 0 || count == file.stripes.len || malformed(ws, pos);
}
fn attribute(file: File&, span: Span, id: i64, ws: w::DecodeWorkspace&) -> bool {
    var item = Attribute { id, Span {}, Span {} };
    var pos = span.start;
    while pos < span.end {
        let f, ok = p::read_field(file.tail[..span.end], pos, ws, true);
        if !ok { return false; }
        if f.number == 1 || f.number == 2 {
            if f.wire != 2 { return malformed(ws, pos); }
            if f.number == 1 { item.key = span_of(f,0); } else { item.value = span_of(f,0); }
        }
    }
    if !goose_wire_unicode::validate_text(slice(file.tail, item.key), ws) ||
       (id >= 0 && !goose_wire_unicode::validate_text(slice(file.tail, item.value), ws)) ||
       !room(ws, file.metadata.len, storage_size(item)) { return false; }
    file.metadata.push(item); return true;
}
fn add_child(file: File&, id: i64, value: u64, ws: w::DecodeWorkspace&) -> bool {
    if value <= id as u64 || value >= file.types.len as u64 { return malformed(ws, id); }
    let child = value as i64;
    if file.types[child].parent != -1 { return malformed(ws, child); }
    if !room(ws, file.children.len, 8) { return false; }
    file.types[child].parent = id;
    file.types[child].ordinal = file.types[id].children;
    file.types[id].children++;
    file.children.push(child); return true;
}
fn parse_type(file: File&, id: i64, span: Span, ws: w::DecodeWorkspace&) -> bool {
    file.types[id].first = file.children.len;
    var pos = span.start;
    while pos < span.end {
        let f, ok = p::read_field(file.tail[..span.end], pos, ws, true);
        if !ok { return false; }
        if f.number == 1 || (f.number >= 4 && f.number <= 6) || f.number == 9 {
            if f.wire != 0 || f.bits > 0xFFFFFFFF { return malformed(ws, pos); }
            if f.number == 1 {
                if f.bits > GEOGRAPHY { return unsupported(ws, "unknown ORC type"); }
                file.types[id].kind = f.bits as u8;
            }
            if f.number == 4 { file.types[id].width = f.bits as i64; }
            if f.number == 5 || f.number == 6 {
                if f.bits > 38 { return malformed(ws, pos); }
                if f.number == 5 { file.types[id].precision = f.bits as i32; } else { file.types[id].scale = f.bits as i32; }
            }
            if f.number == 9 {
                if f.bits > 4 { return malformed(ws, pos); }
                file.types[id].algorithm = f.bits as u8;
            }
        } else if f.number == 2 {
            if f.wire == 0 { if !add_child(file, id, f.bits, ws) { return false; } }
            else if f.wire == 2 {
                var cursor = f.payload;
                while cursor < f.end {
                    let value, valid = p::consume_varint(file.tail[..f.end], cursor, ws);
                    if !valid || !add_child(file, id, value, ws) { return false; }
                }
            } else { return malformed(ws, pos); }
        } else if f.number == 7 || f.number == 8 {
            if f.wire != 2 { return malformed(ws, pos); }
            if f.number == 7 { if !attribute(file, span_of(f,0), id, ws) { return false; } }
            else {
                if !goose_wire_unicode::validate_text(file.tail[f.payload..f.end],ws) { return false; }
                file.types[id].crs = span_of(f,0);
            }
        }
    }
    let t = file.types[id];
    if (id > 0 && t.parent < 0) || (t.kind == LIST && t.children != 1) || (t.kind == MAP && t.children != 2) ||
       (t.kind == UNION && (t.children < 1 || t.children > 256)) ||
       (!list_type(t.kind) && t.kind != STRUCT && t.kind != UNION && t.children != 0) ||
       ((t.kind == CHAR || t.kind == VARCHAR) && t.width == 0) { return malformed(ws, span.start); }
    if t.kind == DECIMAL {
        if t.precision == 0 { file.types[id].precision = 38; }
        if t.scale > file.types[id].precision { return malformed(ws, span.start); }
    }
    // Names and subtype IDs are independent repeated fields, not zipped on wire.
    pos = span.start;
    var names = 0;
    while pos < span.end {
        let f, ok = p::read_field(file.tail[..span.end], pos, ws, true);
        if !ok { return false; }
        if f.number == 3 {
            if f.wire != 2 || t.kind != STRUCT || names >= t.children { return malformed(ws, pos); }
            if !goose_wire_unicode::validate_text(file.tail[f.payload..f.end], ws) { return false; }
            file.types[file.children[t.first + names]].name = span_of(f,0); names++;
        }
    }
    return t.kind != STRUCT || names == t.children || malformed(ws, pos);
}
// Read compact protobuf records with unsigned scalar fields, checking range
// before any signed arithmetic or slicing. Unknown fields remain skippable.
fn scalars(data: const u8[:], values: i64[:], ws: w::DecodeWorkspace&) -> bool {
    var pos = 0;
    while pos < data.len {
        let f, ok = p::read_field(data, pos, ws, true);
        if !ok { return false; }
        if f.number <= values.len {
            if f.wire != 0 || f.bits > MAX_INT as u64 { return malformed(ws, pos); }
            values[f.number - 1] = f.bits as i64;
        }
    }
    return true;
}
fn parse_footer(file: File&, limit: i64, ws: w::DecodeWorkspace&) -> bool {
    var cursor = 0;
    var rows = 0;
    var last = 3;
    var types: Span[>..<] = [];
    while cursor < file.tail.len {
        let f, ok = p::read_field(file.tail, cursor, ws, true);
        if !ok { return false; }
        if f.number == 1 || f.number == 2 || f.number == 6 || f.number == 8 || f.number == 9 || f.number == 11 {
            if f.wire != 0 || f.bits > MAX_INT as u64 { return malformed(ws, cursor); }
            if f.number >= 8 && f.bits > 0xFFFFFFFF { return malformed(ws,cursor); }
            if f.number == 1 && f.bits != 3 { return malformed(ws, cursor); }
            if f.number == 2 && f.bits > limit as u64 { return malformed(ws, cursor); }
            if f.number == 6 { file.rows = f.bits as i64; }
            if f.number == 8 { file.stride = f.bits as i64; }
            if f.number == 9 { file.writer = f.bits as i64; }
            if f.number == 11 { file.calendar = f.bits as i64; }
        } else if f.number == 10 { return unsupported(ws, "encrypted ORC footer"); }
        else if f.number <= 12 {
            if f.wire != 2 { return malformed(ws, cursor); }
            let span = span_of(f,0);
            if f.number == 3 {
                var v: i64[5] = [0; 5];
                if !scalars(slice(file.tail, span), v, ws) { return false; }
                if v[0] < last || v[0] > limit || v[1] > limit - v[0] || v[2] > limit - v[0] - v[1] ||
                    v[3] == 0 || v[3] > limit - v[0] - v[1] - v[2] || v[4] > MAX_INT - rows { return malformed(ws, cursor); }
                last = v[0] + v[1] + v[2] + v[3];
                let stripe = Stripe { v[0], v[0] + v[1], last - v[3], last, v[4], rows };
                if !room(ws, file.stripes.len, storage_size(stripe)) { return false; }
                file.stripes.push(stripe); rows += v[4];
            } else if f.number == 4 {
                // The synthetic root is not a member of the output batch.
                if !w::admit_extent(ws, types.len as u64, 1, min(ws.limits.members, 0xFFFFFFFE) + 1, 0, "ORC type count exceeded") ||
                   !room(ws, types.len, storage_size(span) + storage_size(Type {})) { return false; }
                types.push(span); file.types.push(Type {});
            } else if f.number == 5 { if !attribute(file, span, -1, ws) { return false; } }
            else if f.number == 7 { if !add_stats(file.tail, span, file.statistics, ws) { return false; } }
            else if f.number == 12 {
                if !goose_wire_unicode::validate_text(slice(file.tail,span),ws) { return false; }
                file.software = span;
            }
        }
    }
    if rows != file.rows || types.len == 0 || (file.statistics.len != 0 && file.statistics.len != types.len) { return malformed(ws, cursor); }
    var open = -1;
    var depth: u64 = 0;
    for span, id in types {
        if !parse_type(file, id, span, ws) { return false; }
        let t = file.types[id];
        if t.kind == UNION {
            // Each ancestor is marked at most once, even for nested unions.
            var parent = id;
            while parent >= 0 && !file.types[parent].contains_union {
                if !w::work(ws,1,parent as u64) { return false; }
                file.types[parent].contains_union = true;
                parent = file.types[parent].parent;
            }
        }
        while open != t.parent {
            if open < 0 { return malformed(ws, span.start); }
            open = file.types[open].parent; depth--;
        }
        if id > 0 && !w::admit_depth(ws, depth, 0, span.start as u64) { return false; }
        ws.accounting.max_depth = max(ws.accounting.max_depth,depth as u32);
        if id > 0 && t.ordinal > 0 && file.children[file.types[t.parent].first+t.ordinal-1] >= id { return malformed(ws, span.start); }
        open = id; depth++;
    }
    if file.types[0].kind != STRUCT { return unsupported(ws, "ORC batch requires a struct root"); }
    return w::release_scratch(ws, types.len as u64 * storage_size(Span {}), 0);
}
fn tail(input: const u8[:], file: File&, ws: w::DecodeWorkspace&, with_statistics: bool, options: Options = Options { schema_only:true }) -> bool {
    if input.len < 4 || input[..3] != "ORC" { return bad(ws, 0, "missing ORC magic"); }
    let end = input.len - 1;
    let ps = end - input[end];
    if ps < 3 { return malformed(ws, end); }
    var at = ps;
    var footer = 0;
    var stats = 0;
    var versions = 0;
    while at < end {
        let f, ok = p::read_field(input[..end], at, ws, true);
        if !ok { return false; }
        if f.number == 8000 {
            if f.wire != 2 || input[f.payload..f.end] != "ORC" { return bad(ws, at, "wrong ORC postscript magic"); }
        } else if f.number == 4 {
            if f.wire != 0 && f.wire != 2 { return malformed(ws, at); }
            var pos = f.payload;
            while pos < f.end {
                let v, valid = p::consume_varint(input[..f.end], pos, ws);
                if !valid { return false; }
                if (versions == 0 && v != 0) || (versions == 1 && v != 11 && v != 12) || versions >= 2 { return unsupported(ws, "unsupported ORC version"); }
                file.version = v as i64; versions++;
            }
        } else if f.number <= 7 {
            if f.wire != 0 || f.bits > MAX_INT as u64 { return malformed(ws, at); }
            if f.number == 6 && f.bits > 0xFFFFFFFF { return malformed(ws,at); }
            if f.number == 1 { footer = f.bits as i64; }
            if f.number == 2 {
                if f.bits > 255 { return malformed(ws, at); }
                file.codec.kind = f.bits as u8;
            }
            if f.number == 3 { file.codec.block_size = f.bits as i64; }
            if f.number == 5 { stats = f.bits as i64; }
            if f.number == 6 { file.writer_version = f.bits as i64; }
            if f.number == 7 && f.bits != 0 { return unsupported(ws, "encrypted ORC statistics"); }
        }
    }
    if versions == 1 || footer == 0 || footer > ps - 3 || stats > ps - 3 - footer { return malformed(ws, ps); }
    let limit = ps - footer - stats;
    if !codec_ok(file.codec, ws) || !expand_stream(input[ps-footer..ps], file.codec, file.tail, ws) || !parse_footer(file, limit, ws) { return false; }
    if stats == 0 { return true; }
    if !with_statistics {
        // Only full-stripe C++ union reads use physical child counts.
        // Indexed reads have their own group statistics, and projection
        // must not materialize stripes × columns for an excluded union.
        if file.writer != 1 || !file.types[0].contains_union || options.schema_only ||
           options.row_group >= 0 || options.stripe_count == 0 || options.first_stripe >= file.stripes.len { return true; }
        var selected = options.projection.len == 0;
        for ordinal in options.projection {
            if !w::work(ws,1,0) { return false; }
            if ordinal >= 0 && ordinal < file.types[0].children && file.types[file.children[ordinal]].contains_union {
                selected = true; break;
            }
        }
        if !selected { return true; }
    }
    let start = file.tail.len;
    return expand_stream(input[limit..ps-footer], file.codec, file.tail, ws) && metadata(file, start, ws);
}
fn begin_read(input: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    return w::begin(ws, m::Format.ORC, ws.limits, 0) && w::admit_input(ws, input.len as u64, 0);
}
fn inspect(input: const u8[:], file: File&, ws: w::DecodeWorkspace&) -> bool {
    if !begin_read(input, ws) { return false; }
    let saved = w::mark(ws);
    defer { w::restore(ws, saved); }
    if file.tail.len == 0 && file.types.len == 0 && file.stripes.len == 0 {
        clear_file(file);
        if !tail(input,file,ws,true) || !w::reserve_result(ws,ws.accounting.scratch_bytes-saved.scratch_bytes,0) {
            clear_file(file); return false;
        }
    } else {
        var staged = File {};
        if !tail(input,staged,ws,true) { return false; }
        let size = ws.accounting.scratch_bytes-saved.scratch_bytes;
        if !w::work(ws,size,0) || !w::reserve_result(ws,size,0) { return false; }
        clear_file(file);
        file.rows = staged.rows; file.codec = staged.codec; file.stride = staged.stride; file.version = staged.version;
        file.writer = staged.writer; file.writer_version = staged.writer_version;
        file.software = staged.software; file.calendar = staged.calendar;
        file.tail.append(staged.tail); file.stripes.append(staged.stripes); file.types.append(staged.types);
        file.children.append(staged.children); file.metadata.append(staged.metadata);
        file.statistics.append(staged.statistics); file.stripe_statistics.append(staged.stripe_statistics);
    }
    ws.state = m::State.Complete;
    return true;
}
