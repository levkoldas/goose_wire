namespace goose_wire_avro;
import std;
import os;
import binary;
import model;
import workspace;
import error;
import tape;
import unicode;
import avro_schema;
import avro_binary;
import avro_encode;
import avro_decode;
import deflate;
import snappy;
import zstd;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace tape = goose_wire_tape;

// https://avro.apache.org/docs/1.12.0/specification/#object-container-files
// OCF blocks are independent. Never use a previous sync marker as compressed
// history. Validate framing, count, marker and complete codec consumption.
// https://www.rfc-editor.org/rfc/rfc1951 (raw DEFLATE, *not* RFC 1950)
// https://github.com/google/snappy/blob/main/format_description.txt
// https://www.rfc-editor.org/rfc/rfc8878 (Zstandard)
enum Codec { Null, Deflate, Snappy, Zstandard }
struct ContainerOptions {
    codec: Codec = Codec.Null, block_bytes: u64 = 65536, block_items: u64 = 65536,
    unwrap_nullable: bool = false
}
struct Property { key: Span, value: Span }
root struct Header {
    codec: Codec = Codec.Null, sync: u8[16] = [0; 16],
    metadata: Property[>..<] = [], bytes: u8[>..<] = [], billed: u64 = 0,
    schema_id: u64 = 0, length: u64 = 0, identity: u64 = m::issue_identity()
}
fn clear_header(h: Header&) {
    h.codec = Codec.Null; h.billed = 0; h.schema_id = 0; h.length = 0;
    h.metadata.resize(0, Property { Span {}, Span {} }); h.bytes.resize(0, 0);
    h.identity = m::issue_identity();
}
fn codec_name(codec: Codec) -> const u8[:] {
    match codec { Null => "null", Deflate => "deflate", Snappy => "snappy", Zstandard => "zstandard" }
}
fn property(h: Header&, key: const u8[:], ws: w::DecodeWorkspace&) -> const u8[:], bool {
    for item in h.metadata {
        if equal_name(h.bytes[item.key.start..item.key.end], key, ws) { return h.bytes[item.value.start..item.value.end], true; }
        if ws.error.category != e::Category.None { break; }
    }
    return h.bytes[..0], false;
}
fn add_metadata(h: Header&, key: const u8[:], value: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if key == "avro.schema" || key == "avro.codec" { return w::fail(ws, e::Category.APIState, 0, "schema and codec are separate header attributes"); }
    if !w::admit_extent(ws, h.metadata.len as u64, 1, ws.limits.members, 0, "metadata member limit") ||
       !w::admit_extent(ws, 0, max(key.len, value.len) as u64, ws.limits.string_bytes, 0, "metadata string limit") ||
       !goose_wire_unicode::validate_text(key, ws) { return false; }
    let previous, present = property(h, key, ws);
    if present { return w::fail(ws, e::Category.DuplicateField, 0, "duplicate Avro file metadata key"); }
    let payload_size = key.len as u64 + value.len as u64;
    if !w::admit_native_bytes(ws, h.bytes.len as u64, payload_size, 0) { return false; }
    let n = storage_size(Property { Span {}, Span {} }) + payload_size;
    if !w::reserve_result(ws, n, 0) { return false; }
    let begin = h.bytes.len;
    if !copy_chunks(h.bytes, key, ws) || !copy_chunks(h.bytes, value, ws) {
        h.bytes.resize(begin, 0); assert(w::release_result(ws, n, 0)); return false;
    }
    h.billed += n;
    h.metadata.push(Property { Span { begin, begin + key.len }, Span { begin + key.len, h.bytes.len } });
    return true;
}
fn parse_header(input: const u8[:], at: i64&, h: Header&, s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    if !need(input, at, 4, ws) { return false; }
    if input[at..at + 4] != "Obj\x01" { return w::fail(ws, e::Category.Syntax, at as u64, "invalid Avro OCF magic"); }
    at += 4;
    var schema = Span {}; var have_schema = false; var have_codec = false;
    var total: u64 = 0;
    loop {
        let batch, ok = next_block(input, at, total, ws.limits.members, ws);
        if !ok { return false; }
        if batch.count == 0 { break; }
        let end = if batch.end == -1 { input.len } else { batch.end };
        for n in batch.count {
            let k, first = get_span(input[..end], at, ws);
            if !first { return false; }
            let v, second = get_span(input[..end], at, ws);
            if !second || !w::admit_extent(ws, 0, at as u64, ws.limits.input_bytes, 0, "OCF header input limit") { return false; }
            let key = input[k.start..k.end]; let value = input[v.start..v.end];
            if key == "avro.schema" {
                if have_schema { return w::fail(ws, e::Category.DuplicateField, k.start as u64, "duplicate OCF writer schema"); }
                schema = v; have_schema = true;
            } else if key == "avro.codec" {
                if have_codec { return w::fail(ws, e::Category.DuplicateField, k.start as u64, "duplicate OCF codec"); }
                have_codec = true;
                if value == "null" { h.codec = Codec.Null; }
                else if value == "deflate" { h.codec = Codec.Deflate; }
                else if value == "snappy" { h.codec = Codec.Snappy; }
                else if value == "zstandard" { h.codec = Codec.Zstandard; }
                else { return w::fail(ws, e::Category.UnsupportedCapability, v.start as u64, "unsupported Avro OCF codec"); }
            } else if !add_metadata(h, key, value, ws) { return false; }
            total++;
        }
        if !block_end(batch, at, ws) { return false; }
    }
    if !have_schema { return w::fail(ws, e::Category.MissingField, at as u64, "missing OCF writer schema"); }
    if !need(input, at, 16, ws) { return false; }
    for i in 16 { h.sync[i] = input[at + i]; } at += 16;
    // The shared JSON scanner accounts the schema slice itself.
    if !w::admit_input(ws, (at - (schema.end - schema.start)) as u64, 0) || !build_schema(input[schema.start..schema.end], s, ws) { return false; }
    // PCF fingerprints omit logical constraints, so a recompiled writer
    // with a matching fingerprint need not describe this file's values.
    h.length = at as u64; h.schema_id = s.identity;
    return true;
}
fn abandon_header(h: Header&, s: Schema&, ws: w::DecodeWorkspace&) {
    assert(w::release_result(ws, h.billed + s.billed, 0));
    clear_header(h); clear_schema(s);
}
fn read_header(input: const u8[:], h: Header&, writer: Schema&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) { return false; }
    clear_header(h); clear_schema(writer);
    var at: i64 = 0;
    if !parse_header(input, at, h, writer, ws) { abandon_header(h, writer, ws); return false; }
    ws.state = m::State.Complete; return true;
}
fn decompress_block(data: const u8[:], codec: Codec, raw: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if codec == Codec.Deflate {
        let consumed, ok = goose_wire_deflate::inflate(data, raw, ws);
        if !ok { return false; }
        return consumed == data.len as u64 || w::fail(ws, e::Category.InvalidLength, consumed, "trailing bytes after OCF DEFLATE stream");
    }
    if codec == Codec.Snappy {
        if data.len < 4 { return w::fail(ws, e::Category.InvalidLength, 0, "missing Snappy block CRC"); }
        if !goose_wire_snappy::decompress(data[..data.len - 4], raw, ws) { return false; }
        let crc, ok = goose_wire_deflate::checked_crc32(raw, ws);
        return ok && (crc == binary::u32be(data, data.len - 4) || w::fail(ws, e::Category.Syntax, 0, "Avro Snappy CRC mismatch"));
    }
    return goose_wire_zstd::decompress(data, raw, ws);
}
fn parse_batch(input: const u8[:], at: i64&, base: u64, h: Header&, writer: Schema&, reader: Schema&,
               same: bool, unwrap: bool, count: u64&, doc: tape::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let saved = w::mark(ws);
    defer assert(w::restore(ws, saved));
    let start = at;
    let n, valid = get_long(input, at, ws);
    if !valid { return false; }
    if n <= 0 { return w::fail(ws, e::Category.InvalidLength, start as u64, "nonpositive Avro object count"); }
    if !w::admit_extent(ws, count, n as u64, ws.limits.elements, at as u64, "OCF object limit") { return false; }
    let length, sized = get_long(input, at, ws);
    if !sized || !need(input, at, length, ws) { return false; }
    let pos = at; at += length;
    if !need(input, at, 16, ws) || !w::admit_input(ws, (at + 16 - start) as u64, start as u64) { return false; }
    if input[at..at + 16] != h.sync { return w::fail(ws, e::Category.Syntax, base + at as u64, "Avro sync marker mismatch"); }
    let bytes = input[pos..at];
    var raw: u8[>..<] = [];
    var p = Projection { same: same, unwrap_nullable: unwrap, base: base + pos as u64 };
    if h.codec != Codec.Null {
        if !decompress_block(bytes, h.codec, raw, ws) { return false; }
        p.physical_end = base + at as u64;
    }
    let data = if h.codec == Codec.Null { bytes } else { raw[..] };
    var offset: i64 = 0;
    for idx in n {
        let path = w::mark(ws);
        if !step_path(ws, "", count as i64) || !decode_node(data, offset, writer, 0, reader, 0, p, 1, doc, ws) || !w::restore(ws, path) { return false; }
        count++;
    }
    if offset != data.len { return w::fail(ws, e::Category.InvalidLength, base + pos as u64, "Avro object count does not consume block"); }
    at += 16;
    return true;
}
// Prefix reader for block-at-a-time consumers. Supply the suffix beginning at
// the count varint, then advance by the returned physical length on success.
fn read_block(input: const u8[:], h: Header&, writer: Schema&, reader: Schema&, doc: tape::DocumentOwner&,
              ws: w::DecodeWorkspace&, unwrap_nullable: bool = false) -> u64, bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) || !tape::begin(doc, ws, m::Domain.Wire, 1) { return 0, false; }
    defer { if !doc.published { assert(tape::reset(doc, ws)); } }
    if !ready(writer, ws) || !ready(reader, ws) { return 0, false; }
    if h.length == 0 || h.schema_id != writer.identity { return 0, w::fail(ws, e::Category.APIState, 0, "wrong OCF writer schema"); }
    var count: u64 = 0; var at: i64 = 0;
    let same = same_projection(writer, reader, ws);
    if ws.error.category != e::Category.None || !record_start(doc, m::SEQUENCE, 0, ws) || !parse_batch(input, at, 0, h, writer, reader, same, unwrap_nullable, count, doc, ws) ||
       !close(doc, 0, count, at as u64, ws) || !publish(doc, at as u64, ws) { return 0, false; }
    return at as u64, true;
}
fn read_file_data(input: const u8[:], h: Header&, writer: Schema&, reader: Schema&, same: bool,
                  doc: tape::DocumentOwner&, ws: w::DecodeWorkspace&, unwrap: bool) -> bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) || !tape::begin(doc, ws, m::Domain.Wire, 1) { return false; }
    clear_header(h); clear_schema(writer);
    defer { if !doc.published { assert(tape::reset(doc, ws)); abandon_header(h, writer, ws); } }
    var at: i64 = 0; var count: u64 = 0;
    if !w::admit_extent(ws, 0, input.len as u64, ws.limits.input_bytes, 0, "OCF input limit") ||
       !parse_header(input, at, h, writer, ws) || !ready(reader, ws) || !record_start(doc, m::SEQUENCE, 0, ws) { return false; }
    let direct = same || same_projection(writer, reader, ws);
    if ws.error.category != e::Category.None { return false; }
    while at < input.len {
        if !parse_batch(input, at, 0, h, writer, reader, direct, unwrap, count, doc, ws) { return false; }
    }
    return close(doc, 0, count, at as u64, ws) && publish(doc, at as u64, ws);
}
fn parse_container(input: const u8[:], h: Header&, writer: Schema&, doc: tape::DocumentOwner&, ws: w::DecodeWorkspace&, unwrap_nullable: bool = false) -> bool {
    return read_file_data(input, h, writer, writer, true, doc, ws, unwrap_nullable);
}
fn parse_container(input: const u8[:], h: Header&, writer: Schema&, reader: Schema&, doc: tape::DocumentOwner&, ws: w::DecodeWorkspace&, unwrap_nullable: bool = false) -> bool {
    return read_file_data(input, h, writer, reader, false, doc, ws, unwrap_nullable);
}
fn file_header(s: Schema&, h: Header&, codec: Codec, marker: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_extent(ws, h.metadata.len as u64, 2, ws.limits.members, 0, "OCF metadata limit") ||
       !emit(out, "Obj\x01", ws) || !put_long(out, h.metadata.len + 2, ws) ||
       !put_bytes(out, "avro.codec", ws) || !put_bytes(out, codec_name(codec), ws) ||
       !put_bytes(out, "avro.schema", ws) || !put_bytes(out, s.source, ws) { return false; }
    for item in h.metadata {
        if !put_bytes(out, h.bytes[item.key.start..item.key.end], ws) || !put_bytes(out, h.bytes[item.value.start..item.value.end], ws) { return false; }
    }
    return put_long(out, 0, ws) && emit(out, marker, ws);
}
fn write_batch(raw: const u8[:], n: i64, codec: Codec, marker: const u8[:], compressed: u8[>..<]&, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !put_long(out, n, ws) { return false; }
    if codec == Codec.Null { return put_long(out, raw.len, ws) && emit(out, raw, ws) && emit(out, marker, ws); }
    compressed.resize(0, 0);
    if codec == Codec.Deflate {
        if !goose_wire_deflate::deflate(raw, compressed, ws) { return false; }
    } else if codec == Codec.Snappy {
        if !goose_wire_snappy::compress(raw, compressed, ws) { return false; }
        let crc, ok = goose_wire_deflate::checked_crc32(raw, ws);
        if !ok || !w::admit_native_bytes(ws, compressed.len as u64, 4, 0) || !w::reserve(ws, 4, 0) { return false; }
        for i in 4 { compressed.push((crc >> (8 * (3 - i))) as! u8); }
    } else if !goose_wire_zstd::compress(raw, compressed, ws) { return false; }
    return put_long(out, compressed.len, ws) && emit(out, compressed, ws) && emit(out, marker, ws);
}
fn write_container(root: tape::ValueRef, s: Schema&, h: Header&, out: u8[>..<]&, ws: w::DecodeWorkspace&,
                   options: ContainerOptions = ContainerOptions {}, sync: const u8[:] = "") -> bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) || !ready(s, ws) { return false; }
    let token, ok = tape::read(root, ws);
    if !ok { return false; }
    if token.kind != m::SEQUENCE && token.kind != m::TUPLE { return mismatch(ws, "OCF requires a sequence of data"); }
    if options.block_bytes == 0 || options.block_items == 0 || sync.len != 0 && sync.len != 16 {
        return w::fail(ws, e::Category.APIState, 0, "expected positive block targets and a 16-byte sync marker");
    }
    if !w::admit_depth(ws, 0, 1, 0) || !w::admit_extent(ws, 0, token.c, ws.limits.elements, 0, "OCF object limit") { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, 1);
    var marker: u8[16] = [0; 16];
    if sync.len == 16 { for i in 16 { marker[i] = sync[i]; } }
    else if !random_bytes(marker) { return w::fail(ws, e::Category.IO, 0, "random OCF sync marker unavailable"); }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    defer { if ws.state != m::State.Complete { rollback_output(out, start, before, ws); } }
    if !file_header(s, h, options.codec, marker, out, ws) { return false; }
    var raw: u8[>..<] = []; var compressed: u8[>..<] = [];
    var child = root.index + 1; var total: u64 = 0;
    while total < token.c {
        let saved = w::mark(ws);
        defer assert(w::restore(ws, saved));
        var n: i64 = 0; raw.resize(0, 0);
        while total < token.c && n as u64 < options.block_items && raw.len as u64 < options.block_bytes {
            if !spool(s, 0, root.owner, child, Source.Tape, raw, ws, options.unwrap_nullable, 1) { return false; }
            child = root.owner.tokens[child].next; n++; total++;
        }
        if !write_batch(raw, n, options.codec, marker, compressed, out, ws) { return false; }
    }
    ws.state = m::State.Complete; return true;
}
fn write_container(root: tape::ValueRef, s: Schema&, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: ContainerOptions = ContainerOptions {}) -> bool {
    var h = Header {};
    return write_container(root, s, h, out, ws, options);
}
