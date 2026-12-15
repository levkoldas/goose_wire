namespace goose_wire_avro;
import std;
import binary;
import model;
import workspace;
import error;
import tape;
import unicode;
import name_index;
import cbor_keys;
import avro_schema;
import avro_binary;
import avro_encode;

// Schema resolution is driven by the selected writer branch, not a guessed
// tape type. Project as the bytes are read. Never construct discarded fields
// or a writer-side document. Reader defaults are already validated binary.
// https://avro.apache.org/docs/1.12.0/specification/#schema-resolution
struct Projection {
    unwrap_nullable: bool = false, skip: bool = false, same: bool = false,
    default_end: i64 = -1,
    // A transformed datum (compressed block or JSON) has a physical range,
    // not byte offsets in the temporary, uncompressed representation.
    base: u64 = 0, physical_end: u64 = 0
}
fn location(p: Projection, at: i64) -> u64 {
    if p.physical_end != 0 || p.default_end >= 0 { return p.base; }
    return p.base + at as u64;
}
fn finish_at(p: Projection, at: i64) -> u64 {
    if p.physical_end != 0 || p.default_end >= 0 { return p.physical_end; }
    return p.base + at as u64;
}
// Equal unions retain their branch index even when an earlier branch
// would accept a lossy promotion. PCF strips logical annotations, so it
// alone cannot authorize skipping reader validation (notably decimals).
fn same_projection(writer: Schema&, reader: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if writer.identity == reader.identity { return true; }
    if writer.fingerprint != reader.fingerprint || writer.types.len != reader.types.len ||
       !equal_name(writer.canonical, reader.canonical, ws) { return false; }
    for w, i in writer.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let r = reader.types[i];
        if w.logical != r.logical || w.precision != r.precision || w.scale != r.scale { return false; }
    }
    return true;
}
fn compatible(writer: Schema&, wtype: Type, reader: Schema&, rtype: Type, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var w = wtype; var r = rtype;
    loop {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if w.kind == Kind.Union || r.kind == Kind.Union { return true; }
        if w.logical == Logical.Decimal && r.logical == Logical.Decimal && (w.precision != r.precision || w.scale != r.scale) { return false; }
        if w.kind != r.kind {
            return w.kind == Kind.Int && (r.kind == Kind.Long || r.kind == Kind.Float || r.kind == Kind.Double) ||
                   w.kind == Kind.Long && (r.kind == Kind.Float || r.kind == Kind.Double) ||
                   w.kind == Kind.Float && r.kind == Kind.Double || w.kind == Kind.Bytes && r.kind == Kind.String ||
                   w.kind == Kind.String && r.kind == Kind.Bytes;
        }
        if named(w.kind) {
            return (w.kind != Kind.Fixed || w.size == r.size) &&
                (equal_name(short_name(writer, w), short_name(reader, r), ws) || has_alias(reader, r.aliases, name(writer, w.name), ws));
        }
        if w.kind != Kind.Array && w.kind != Kind.Map { return true; }
        w = writer.types[w.item]; r = reader.types[r.item];
    }
}
fn record_start(doc: goose_wire_tape::DocumentOwner&, kind: u8, offset: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { kind }, offset, offset);
}
fn close(doc: goose_wire_tape::DocumentOwner&, i: u32, count: u64, end: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    doc.tokens[i].c = count; doc.tokens[i].next = doc.tokens.len as u32;
    return goose_wire_tape::close_span(doc, ws, i, end);
}
fn scalar(doc: goose_wire_tape::DocumentOwner&, token: goose_wire_model::Token, start: u64, end: u64,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var value = token;
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, start) { return false; }
    value.next = (doc.tokens.len + 1) as u32;
    return goose_wire_tape::append_span(doc, ws, value, start, end);
}
fn bytes_token(doc: goose_wire_tape::DocumentOwner&, text: const u8[:], string: bool, start: u64, end: u64,
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes, start, "Avro string limit") { return false; }
    let pos = doc.bytes.len;
    let kind = if string { goose_wire_model::TEXT } else { goose_wire_model::BYTES };
    return goose_wire_tape::append_bytes(doc, ws, text, start, string) &&
           scalar(doc, goose_wire_model::Token { kind: kind, a: pos as u64, b: text.len as u64 }, start, end, ws);
}
fn read_leaf(input: const u8[:], at: i64&, writer: Schema&, w: Type, reader: Schema&, r: Type, p: Projection,
             doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = location(p, at);
    var value = goose_wire_model::Token { goose_wire_model::NULL };
    if w.kind == Kind.Boolean {
        if !need(input, at, 1, ws) { return false; }
        if input[at] > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, start, "invalid Avro boolean"); }
        value.kind = goose_wire_model::BOOL; value.a = input[at]; at++;
    } else if w.kind == Kind.Int || w.kind == Kind.Long {
        let v, ok = get_long(input, at, ws, if w.kind == Kind.Int { 32 } else { 64 });
        if !ok || !logical_integer(w, v, ws) || !logical_integer(r, v, ws) { return false; }
        if r.kind == Kind.Float { value.kind = goose_wire_model::F32; value.a = binary::bits_of_f32(v); }
        else if r.kind == Kind.Double { value.kind = goose_wire_model::F64; value.a = binary::bits_of_f64(v); }
        else {
            value.kind = if r.kind == Kind.Int { goose_wire_model::I32 } else { goose_wire_model::I64 };
            value.a = v as! u64; if v < 0 { value.b = 0xFFFFFFFFFFFFFFFF; }
        }
    } else if w.kind == Kind.Float || w.kind == Kind.Double {
        let bits, ok = get_le(input, at, if w.kind == Kind.Float { 4 } else { 8 }, ws);
        if !ok { return false; }
        value.kind = if r.kind == Kind.Float { goose_wire_model::F32 } else { goose_wire_model::F64 };
        value.a = if w.kind == r.kind { bits } else { binary::bits_of_f64(binary::f32_of_bits(bits as u32)) };
    } else if w.kind == Kind.Enum {
        let n, ok = get_long(input, at, ws, 32);
        if !ok { return false; }
        if n < 0 || n >= w.count { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, start, "Avro enum index out of bounds"); }
        if p.skip { return true; }
        var symbol = n;
        if !p.same {
            symbol = find_entry(reader, r, name(writer, writer.entries[w.start + n].name), false, ws);
            if symbol < 0 { symbol = r.fallback; }
            if symbol < 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, start, "reader enum lacks writer symbol and fallback"); }
        }
        return bytes_token(doc, name(reader, reader.entries[r.start + symbol].name), true, start, finish_at(p, at), ws);
    } else if w.kind == Kind.Fixed || w.kind == Kind.Bytes || w.kind == Kind.String {
        let span, ok = get_span(input, at, ws, if w.kind == Kind.Fixed { w.size } else { -1 });
        if !ok { return false; }
        let text = input[span.start..span.end];
        if w.kind == Kind.String && !goose_wire_unicode::validate_text(text, ws, start) { return false; }
        if !logical_bytes(w, text, ws) || !p.same && !logical_bytes(r, text, ws) { return false; }
        return p.skip || bytes_token(doc, text, r.kind == Kind.String, start, finish_at(p, at), ws);
    }
    return p.skip || scalar(doc, value, start, finish_at(p, at), ws);
}
fn borrowed_key(data: const u8[:], token: goose_wire_model::Token) -> const u8[:] {
    return data[(token.a as i64)..((token.a + token.b) as i64)];
}
recursive fn read_collection(input: const u8[:], at: i64&, writer: Schema&, w: Type, reader: Schema&, r: Type,
                             p: Projection, depth: u32, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    defer assert(goose_wire_workspace::restore(ws, saved));
    let map = w.kind == Kind.Map;
    let start = doc.tokens.len;
    let data = if p.default_end >= 0 { reader.defaults[..p.default_end] } else { input };
    if !p.skip && !record_start(doc, if map { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE }, location(p, at), ws) { return false; }
    var count: u64 = 0;
    loop {
        let batch, ok = next_block(data, at, count, if map { ws.limits.members } else { ws.limits.elements }, ws);
        if !ok { return false; }
        if batch.count == 0 { break; }
        let end = if batch.end >= 0 { batch.end } else { data.len };
        var child = p;
        if p.default_end >= 0 { child.default_end = end; }
        let input_end = if p.default_end >= 0 { input.len } else { end };
        for j in batch.count {
            var key = Span {};
            if map {
                let pos = location(p, at);
                let span, valid = get_span(data[..end], at, ws);
                if !valid { return false; }
                key = span;
                let text = data[span.start..span.end];
                if !goose_wire_unicode::validate_text(text, ws, pos) { return false; }
                if p.skip {
                    // Borrow skipped keys across blocks; they are duplicate
                    // check scratch, never part of the reader's result tape.
                    let token = goose_wire_model::Token { kind: goose_wire_model::TEXT, a: span.start as u64, b: text.len as u64 };
                    if !goose_wire_workspace::push_token(ws, token, pos) { return false; }
                } else if !add_key(ws, doc.tokens.len as u32) || !bytes_token(doc, text, true, pos, finish_at(p, at), ws) { return false; }
            }
            let path = goose_wire_workspace::mark(ws);
            if map { if !step_path(ws, data[key.start..key.end]) { return false; } }
            else if !step_path(ws, "", count as i64) { return false; }
            if !decode_node(input[..input_end], at, writer, w.item, reader, r.item, child, depth + 1, doc, ws) || !goose_wire_workspace::restore(ws, path) { return false; }
            count++;
        }
        if !block_end(batch, at, ws) { return false; }
    }
    if p.skip {
        if !map || count < 2 { return true; }
        sort(ws.tokens[saved.tokens..]) { a, b =>
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false from read_collection; }
            let order, ok = goose_wire_cbor_keys::bytes_compare(borrowed_key(data, a), borrowed_key(data, b), ws);
            if !ok { return false from read_collection; }
            order < 0
        };
        for i in saved.tokens + 1..ws.tokens.len {
            let a = ws.tokens[i - 1]; let b = ws.tokens[i];
            if equal_name(borrowed_key(data, a), borrowed_key(data, b), ws) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, location(p, b.a as i64), "duplicate skipped Avro map key");
            }
            if ws.error.category != goose_wire_error::Category.None { return false; }
        }
        return true;
    }
    if map && !goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, location(p, at)) { return false; }
    return close(doc, start as u32, count, finish_at(p, at), ws);
}
recursive fn read_record(input: const u8[:], at: i64&, writer: Schema&, w: Type, reader: Schema&, r: Type,
                         p: Projection, depth: u32, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = location(p, at);
    if !goose_wire_workspace::admit_extent(ws, 0, max(w.count, r.count) as u64, ws.limits.members, offset, "Avro record member limit") { return false; }
    let saved = goose_wire_workspace::mark(ws);
    defer assert(goose_wire_workspace::restore(ws, saved));
    let root = doc.tokens.len as u32;
    if !p.skip && !record_start(doc, goose_wire_model::MAP, offset, ws) { return false; }
    if !p.same {
        if !goose_wire_workspace::reserve_array(ws, r.count as u64, 4, offset) { return false; }
        for idx in r.count {
            if !goose_wire_workspace::work(ws, 1, offset) { return false; }
            ws.indices.push(0);
        }
    }
    for j in w.count {
        let path = goose_wire_workspace::mark(ws);
        defer assert(goose_wire_workspace::restore(ws, path));
        let source = if p.default_end >= 0 { reader.entries[w.start + j] } else { writer.entries[w.start + j] };
        let pos = if p.same { j } else { find_entry(reader, r, name(writer, source.name), true, ws) };
        if ws.error.category != goose_wire_error::Category.None { return false; }
        if p.skip || pos == -1 {
            var discard = p; discard.same = true; discard.skip = true;
            if !step_path(ws, name(writer, source.name)) || !decode_node(input, at, writer, source.target, reader, source.target, discard, depth + 1, doc, ws) { return false; }
            continue;
        }
        if !p.same {
            if ws.indices[saved.indices + pos] != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, location(p, at), "writer fields collide after alias resolution"); }
            ws.indices[saved.indices + pos] = 1;
        }
        let target = reader.entries[r.start + pos];
        let label = name(reader, target.name);
        if !step_path(ws, label) || !bytes_token(doc, label, true, location(p, at), location(p, at), ws) ||
           !decode_node(input, at, writer, source.target, reader, target.target, p, depth + 1, doc, ws) { return false; }
    }
    if !p.same {
        for pos in r.count {
            if !goose_wire_workspace::work(ws, 1, offset) { return false; }
            if ws.indices[saved.indices + pos] != 0 { continue; }
            let path = goose_wire_workspace::mark(ws);
            defer assert(goose_wire_workspace::restore(ws, path));
            let target = reader.entries[r.start + pos];
            let label = name(reader, target.name);
            if !step_path(ws, label) { return false; }
            if target.default_token == ABSENT { return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, offset, "reader field lacks a default"); }
            let span = target.binary_default;
            let projection = Projection { same: true, unwrap_nullable: p.unwrap_nullable, base: offset, physical_end: offset, default_end: span.end };
            let resume = at; at = span.start;
            if !bytes_token(doc, label, true, offset, offset, ws) || !decode_node(input, at, writer, target.target, reader, target.target, projection, depth + 1, doc, ws) { return false; }
            if at != span.end { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, offset, "incomplete compiled Avro default"); }
            at = resume;
        }
    }
    return p.skip || close(doc, root, r.count as u64, finish_at(p, at), ws);
}
recursive fn decode_node(input: const u8[:], at: i64&, writer: Schema&, wid: u32, reader: Schema&, rid: u32,
                         p: Projection, depth: u32, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !admit_level(depth, ws) { return false; }
    let offset = location(p, at);
    let data = if p.default_end >= 0 { reader.defaults[..p.default_end] } else { input };
    var w = if p.default_end >= 0 { reader.types[wid] } else { writer.types[wid] };
    var r = if p.skip { w } else { reader.types[rid] };
    var choice: i64 = -1;
    if w.kind == Kind.Union {
        let n, ok = get_long(data, at, ws);
        if !ok { return false; }
        if n < 0 || n >= w.count { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, offset, "invalid Avro union index"); }
        choice = n;
        if p.default_end >= 0 { w = reader.types[reader.entries[w.start + n].target]; }
        else { w = writer.types[writer.entries[w.start + n].target]; }
        if p.skip { r = w; }
    }
    let root = doc.tokens.len as u32;
    var wrapper = false;
    if r.kind == Kind.Union {
        if !p.same {
            let selected = choice;
            choice = -1;
            for pos in r.count {
                if compatible(writer, w, reader, reader.types[reader.entries[r.start + pos].target], ws) { choice = pos; break; }
                if ws.error.category != goose_wire_error::Category.None { return false; }
            }
            // An unchanged nested union has the same discriminator even if
            // a surrounding field was renamed or added. Only compare local
            // PCFs when an earlier match would change it. Do not set p.same:
            // named references and logical annotations still need resolution.
            if choice >= 0 && choice < selected && r.count == writer.types[wid].count &&
               equal_name(name(writer, writer.types[wid].name), name(reader, r.name), ws) &&
               compatible(writer, w, reader, reader.types[reader.entries[r.start + selected].target], ws) {
                choice = selected;
            }
            if ws.error.category != goose_wire_error::Category.None { return false; }
        }
        if choice < 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.NoMatchingVariant, offset, "reader union has no matching branch"); }
        let entry = reader.entries[r.start + choice];
        wrapper = !p.skip && w.kind != Kind.Null && !(p.unwrap_nullable && nullable(reader, r) >= 0);
        if wrapper && (!goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, offset, "union wrapper member limit") ||
           !record_start(doc, goose_wire_model::MAP, offset, ws) || !bytes_token(doc, name(reader, entry.name), true, offset, location(p, at), ws)) { return false; }
        r = reader.types[entry.target];
    } else if !p.same && !compatible(writer, w, reader, r, ws) { return mismatch(ws, "incompatible Avro writer and reader schemas"); }
    // A skipped empty container has neither a child nor a final tape frame
    // to check its nesting depth.
    if w.kind == Kind.Record || w.kind == Kind.Array || w.kind == Kind.Map {
        if !goose_wire_workspace::admit_depth(ws, depth, 1, offset) { return false; }
        ws.accounting.max_depth = max(ws.accounting.max_depth, depth + 1);
    }
    if w.kind == Kind.Record {
        if !read_record(input, at, writer, w, reader, r, p, depth, doc, ws) { return false; }
    } else if w.kind == Kind.Array || w.kind == Kind.Map {
        if !read_collection(input, at, writer, w, reader, r, p, depth, doc, ws) { return false; }
    } else if !read_leaf(data, at, writer, w, reader, r, p, doc, ws) { return false; }
    return !wrapper || close(doc, root, 1, finish_at(p, at), ws);
}
fn single_object_fingerprint(input: const u8[:], at: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !need(input, at, 2, ws) { return 0, false; }
    if input[at..at + 2] != "\xC3\x01" { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, "invalid single-object magic"); }
    at += 2;
    return get_le(input, at, 8, ws);
}
fn decode_json(input: const u8[:], writer: Schema&, reader: Schema&, projection: Projection,
               doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    defer assert(goose_wire_workspace::restore(ws, saved));
    var source = goose_wire_tape::DocumentOwner {};
    defer assert(goose_wire_tape::reset(source, ws));
    var scratch: u8[>..<] = [];
    if !read_json(input, source, ws) || !spool(writer, 0, source, 0, Source.JsonData, scratch, ws) { return false; }
    var at: i64 = 0;
    var p = projection; p.physical_end = input.len as u64;
    if !decode_node(scratch, at, writer, 0, reader, 0, p, 0, doc, ws) { return false; }
    return at == scratch.len || goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "incomplete Avro JSON translation");
}
fn publish(doc: goose_wire_tape::DocumentOwner&, length: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    doc.source_length = length;
    if !goose_wire_tape::finalize(doc, ws) { return false; }
    doc.validation_flags |= goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_DUPLICATE_KEYS;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn datum(input: const u8[:], writer: Schema&, reader: Schema&, same: bool, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, options: Options, exact: bool) -> u64, bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Avro, ws.limits, 1) ||
       !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 1) { return 0, false; }
    defer { if !doc.published { assert(goose_wire_tape::reset(doc, ws)); } }
    if !ready(writer, ws) || !ready(reader, ws) { return 0, false; }
    let p = Projection { unwrap_nullable: options.unwrap_nullable, same: same || same_projection(writer, reader, ws) };
    if ws.error.category != goose_wire_error::Category.None { return 0, false; }
    var at: i64 = 0;
    if options.encoding == Encoding.JSON {
        if !decode_json(input, writer, reader, p, doc, ws) { return 0, false; }
        at = input.len;
    } else {
        if exact && !goose_wire_workspace::admit_input(ws, input.len as u64, 0) { return 0, false; }
        let available = min(input.len as u64, ws.limits.input_bytes) as i64;
        let portion = input[..available];
        if options.encoding == Encoding.SingleObject {
            if !exact && !goose_wire_workspace::admit_extent(ws, 0, 10, ws.limits.input_bytes, 0, "single-object header input limit") { return 0, false; }
            let fp, ok = single_object_fingerprint(portion, at, ws);
            if !ok { return 0, false; }
            if fp != writer.fingerprint { return 0, mismatch(ws, "single-object schema fingerprint mismatch"); }
        }
        if !decode_node(portion, at, writer, 0, reader, 0, p, 0, doc, ws) {
            if available < input.len && ws.error.category == goose_wire_error::Category.UnexpectedEnd && ws.error.offset == available as u64 {
                ws.error.category = goose_wire_error::Category.LimitExceeded;
            }
            return 0, false;
        }
        if exact && at != input.len { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, "trailing Avro datum bytes"); }
        if !exact && !goose_wire_workspace::admit_input(ws, at as u64, 0) { return 0, false; }
    }
    if !publish(doc, at as u64, ws) { return 0, false; }
    return at as u64, true;
}
fn parse_document(input: const u8[:], schema: Schema&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let consumed, ok = datum(input, schema, schema, true, doc, ws, options, true);
    return ok;
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, bound: Bound) -> bool {
    return parse_document(input, bound.schema, doc, ws, bound.options);
}
fn parse_document(input: const u8[:], writer: Schema&, reader: Schema&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let consumed, ok = datum(input, writer, reader, false, doc, ws, options, true);
    return ok;
}
// A null (or empty record) can have zero length; use an external item count
// when iterating unframed data. OCF carries its own count in each block.
fn parse_next(input: const u8[:], writer: Schema&, reader: Schema&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, single_object: bool = false) -> u64, bool {
    return datum(input, writer, reader, false, doc, ws, Options { encoding: if single_object { Encoding.SingleObject } else { Encoding.Binary } }, false);
}
