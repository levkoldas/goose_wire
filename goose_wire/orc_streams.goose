namespace goose_wire_orc;
import std;
import binary;
import workspace;
import model;
import unicode;
import protobuf_wire;
import orc_common;
import orc_compression;
import orc_directory;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace p = goose_wire_protobuf;

// https://orc.apache.org/specification/ORCv1/#stripe-footer
// A sparse-on-disk directory is compiled to an array per type. No ordering
// assumption within the index and data regions; never open projected-out data.
fn allowed_stream(kind: u8, index: i64, dictionary: bool) -> bool {
    if index == PRESENT || index >= ROW_INDEX { return true; }
    if index == DATA { return need_data(kind); }
    if index == LENGTH { return need_lengths(kind); }
    if index == SECONDARY { return need_secondary(kind); }
    return dictionary && (index == DICTIONARY_DATA || index == 4);
}
fn directory(data: const u8[:], stripe: Stripe, types: const Type[:], pipes: Pipeline[:], zones: const Zone[:], ws: w::DecodeWorkspace&) -> bool {
    var pos = 0;
    var offset = stripe.offset;
    var column = 0;
    var zone = -1;
    while pos < data.len {
        let f, ok = p::read_field(data, pos, ws, true);
        if !ok { return false; }
        if f.number > 4 { continue; }
        if f.wire != 2 { return malformed(ws, pos); }
        let message_bytes = data[f.payload..f.end];
        if f.number == 3 {
            if !goose_wire_unicode::validate_text(message_bytes, ws) { return false; }
            let utc = message_bytes.len == 0 || message_bytes == "GMT" || message_bytes == "UTC" || message_bytes == "Etc/UTC" || message_bytes == "Etc/GMT";
            zone = if utc { -1 } else { -2 };
            if !utc {
                for rule, i in zones {
                    if !w::work(ws,1 + message_bytes.len as u64,0) { return false; }
                    if rule.name == message_bytes { zone = i; break; }
                }
            }
            continue;
        }
        if f.number == 4 { return unsupported(ws, "encrypted ORC stripe"); }
        // The proto2 defaults are PRESENT (Stream) and DIRECT (ColumnEncoding).
        var fields: i64[3] = [0;3];
        if !scalars(message_bytes, fields, ws) { return false; }
        let kind = fields[0];
        if f.number == 1 {
            let id = fields[1];
            let size = fields[2];
            if kind > BLOOM_FILTER_UTF8 || id >= pipes.len || pipes[id].streams[kind].start != 0 ||
               (kind >= ROW_INDEX && size > stripe.data - offset) || (kind < ROW_INDEX && offset < stripe.data) ||
               size > stripe.footer - offset { return bad(ws, offset, "invalid ORC stream directory"); }
            pipes[id].streams[kind] = Span { offset, offset + size }; offset += size;
        } else {
            if column >= pipes.len || kind > 3 || fields[1] > 0xFFFFFFFF || fields[2] > 0xFFFFFFFF ||
               ((kind & 1) != 0 && !text_type(types[column].kind)) { return malformed(ws, pos); }
            pipes[column].encoding = kind as u8;
            pipes[column].dictionary = fields[1]; pipes[column].bloom_encoding = fields[2];
            column++;
        }
    }
    if offset != stripe.footer || column != pipes.len { return bad(ws, offset, "incomplete ORC stripe directory"); }
    for t, id in types {
        if !w::work(ws, 1, id as u64) { return false; }
        if t.kind == TIMESTAMP { pipes[id].zone = zone; }
        let dict = (pipes[id].encoding & 1) != 0;
        for k in 6 {
            if pipes[id].streams[k].start != 0 && !allowed_stream(t.kind, k, dict) { return malformed(ws, stripe.footer); }
        }
        if id == 0 && pipes[id].streams[PRESENT].start != 0 { return unsupported(ws, "nullable ORC root struct"); }
    }
    pipes[0].rows = stripe.rows;
    return true;
}
fn load_directory(input: const u8[:], file: File&, stripe: Stripe, pipes: Pipeline[>..<]&, ws: w::DecodeWorkspace&, zones: const Zone[:] = NO_ZONES) -> bool {
    let start = pipes.len;
    if !w::reserve_array(ws, file.types.len as u64, storage_size(Pipeline {}), stripe.footer as u64) { return false; }
    for i in file.types.len {
        if !w::work(ws, 1, i as u64) { return false; }
        pipes.push(Pipeline {});
    }
    let saved = w::mark(ws);
    defer { w::restore(ws, saved); }
    let footer = input[stripe.footer..stripe.end];
    if file.codec.kind == NONE { return directory(footer, stripe, file.types, pipes[start..], zones, ws); }
    var bytes: u8[>..<] = [];
    return expand_stream(footer, file.codec, bytes, ws) && directory(bytes, stripe, file.types, pipes[start..], zones, ws);
}
fn stream(input: const u8[:], span: Span, codec: Codec, buffer: u8[>..<]&, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    let bytes = slice(input, span);
    if codec.kind == NONE { return bytes, true; }
    if !expand_stream(bytes, codec, buffer, ws) { return input[..0], false; }
    return buffer[..], true;
}
// https://orc.apache.org/specification/ORCv1/#row-group-index
// Slots 0..2 are PRESENT, DATA, LENGTH (or SECONDARY). A negative value
// means absent. Otherwise this is the number of cursors after the byte
// position: one for RLE and a second for the bit inside a boolean byte.
fn index_shape(k: u8, mask: bool, dict: bool) -> i64[3] {
    var shape: i64[3] = [-1;3];
    if mask { shape[0] = 2; }
    if need_data(k) {
        shape[1] = 0;
        if k == BOOLEAN { shape[1] = 2; }
        else if integer_type(k) || k == BYTE || k == UNION || clock_type(k) || dict { shape[1] = 1; }
    }
    if need_secondary(k) || (need_lengths(k) && !dict) { shape[2] = 1; }
    return shape;
}
struct Seek {
    stream_kind: i64 = -1, file_offset: i64 = 0, uncompressed_skip: i64 = 0,
    run_skip: i64 = 0, bit_skip: i64 = 0
}
struct RowGroup {
    positions: u64[..16] = [], stats: Statistics = Statistics {},
    seeks: Seek[3] = [Seek {};3],
    bloom_hashes: i64 = 0, bloom: Span = Span {}, legacy: bool = false
}
root struct Index {
    pipeline: Pipeline = Pipeline {}, stride: i64 = 0,
    bytes: u8[>..<] = [], groups: RowGroup[>..<] = []
}
fn clear_index(index: Index&) {
    index.pipeline = Pipeline {}; index.stride = 0;
    index.bytes.resize(0, 0); index.groups.resize(0, RowGroup {});
}
fn positions(entry: const u8[:], base: i64, bytes: const u8[:], group: RowGroup&, ws: w::DecodeWorkspace&) -> bool {
    var pos = 0;
    while pos < entry.len {
        let f, ok = p::read_field(entry, pos, ws, true);
        if !ok { return false; }
        if f.number == 1 {
            if f.wire != 0 && f.wire != 2 { return malformed(ws, pos); }
            var at = f.payload;
            while at < f.end {
                let value, valid = p::consume_varint(entry[..f.end], at, ws);
                if !valid { return false; }
                if group.positions.len >= 16 { return malformed(ws, pos); }
                group.positions.push(value);
            }
        } else if f.number == 2 {
            if f.wire != 2 { return malformed(ws, pos); }
            let stats, good = parse_stats(bytes, span_of(f,base), ws);
            if !good { return false; }
            group.stats = stats;
        }
    }
    return true;
}
fn seek_positions(group: RowGroup&, pipe: const Pipeline&, k: u8, codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    let shape = index_shape(k,pipe.streams[PRESENT].start != 0,(pipe.encoding & 1) != 0);
    var pos = 0;
    for extra, slot in shape {
        if extra < 0 { continue; }
        let kind = if slot == 2 && need_secondary(k) { 5 } else { slot };
        let span = pipe.streams[kind];
        let width = extra + (if codec.kind == NONE { 1 } else { 2 });
        if width > group.positions.len - pos || group.positions[pos] > (span.end-span.start) as u64 { return malformed(ws,span.start); }
        var cursor = Seek { stream_kind: kind, file_offset: span.start + (group.positions[pos] as i64) };
        pos++;
        if codec.kind != NONE {
            if group.positions[pos] > codec.block_size as u64 || (cursor.file_offset == span.end && group.positions[pos] != 0) {
                return bad(ws,span.start,"ORC seek outside compression block");
            }
            cursor.uncompressed_skip = group.positions[pos] as i64; pos++;
        }
        if extra > 0 {
            let byte_rle = extra == 2 || (slot == 1 && (k == BYTE || k == UNION));
            let maximum: u64 = if byte_rle || pipe.encoding < 2 { 130 } else { 512 };
            if group.positions[pos] > maximum { return bad(ws,span.start,"ORC seek outside RLE run"); }
            cursor.run_skip = group.positions[pos] as i64; pos++;
        }
        if extra == 2 {
            if group.positions[pos] > 7 { return bad(ws,span.start,"ORC seek bit outside byte"); }
            cursor.bit_skip = group.positions[pos] as i64; pos++;
        }
        if cursor.file_offset == span.end && (cursor.run_skip != 0 || cursor.bit_skip != 0) {
            return bad(ws,span.end,"ORC seek past end of stream");
        }
        group.seeks[slot] = cursor;
    }
    return pos == group.positions.len || malformed(ws,pipe.streams[ROW_INDEX].start);
}
fn bloom(entry: const u8[:], group: RowGroup&, index: Index&, ws: w::DecodeWorkspace&) -> bool {
    var pos = 0;
    group.bloom.start = index.bytes.len;
    while pos < entry.len {
        let f, ok = p::read_field(entry, pos, ws, true);
        if !ok { return false; }
        if f.number == 1 {
            if f.wire != 0 || f.bits > 255 { return malformed(ws, pos); }
            group.bloom_hashes = f.bits as i64;
        } else if f.number == 2 || f.number == 3 {
            if (f.wire != 2 && !(f.number == 2 && f.wire == 1)) || ((f.end - f.payload) & 7) != 0 { return malformed(ws, pos); }
            if !scratch(index.bytes, entry[f.payload..f.end], ws) { return false; }
        }
    }
    group.bloom.end = index.bytes.len;
    return (group.bloom_hashes > 0 && group.bloom.end > group.bloom.start) || malformed(ws, pos);
}
fn seek_before(a: Seek, b: Seek) -> bool {
    if a.file_offset != b.file_offset { return a.file_offset < b.file_offset; }
    if a.uncompressed_skip != b.uncompressed_skip { return a.uncompressed_skip < b.uncompressed_skip; }
    if a.run_skip != b.run_skip { return a.run_skip < b.run_skip; }
    return a.bit_skip < b.bit_skip;
}
// Validate the whole position sequence, but retain only two cursors per
// stream when reading a single group. Only read_index owns the raw stats.
fn read_groups(data: const u8[:], stripe: Stripe, pipe: const Pipeline&, kind: u8, codec: Codec, stride: i64,
               selected: i64, groups: RowGroup[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let start = pipe.streams[ROW_INDEX].start;
    if stride <= 0 { return malformed(ws,start); }
    let expected = stripe.rows / stride + (if stripe.rows % stride != 0 { 1 } else { 0 });
    var previous: Seek[3] = [Seek {};3];
    var pos = 0;
    var count = 0;
    while pos < data.len {
        let f, ok = p::read_field(data, pos, ws, true);
        if !ok { return false; }
        if f.number != 1 { continue; }
        if f.wire != 2 || count >= expected { return malformed(ws, pos); }
        var group = RowGroup {};
        if !positions(data[f.payload..f.end], f.payload, data, group, ws) ||
           !seek_positions(group,pipe,kind,codec,ws) { return false; }
        for cursor, slot in group.seeks {
            if cursor.stream_kind < 0 { continue; }
            if count == 0 {
                if cursor.file_offset != pipe.streams[cursor.stream_kind].start || cursor.uncompressed_skip != 0 ||
                   cursor.run_skip != 0 || cursor.bit_skip != 0 { return bad(ws,start,"invalid first ORC row index"); }
            } else if seek_before(cursor,previous[slot]) { return bad(ws,start,"nonmonotone ORC row index"); }
            previous[slot] = cursor;
        }
        if selected < 0 || count == selected || count-1 == selected {
            if !room(ws, groups.len, storage_size(group)) { return false; }
            groups.push(group);
        }
        count++;
    }
    return count == expected || malformed(ws,start);
}
fn read_indexes(input: const u8[:], file: File&, stripe: Stripe, pipe: Pipeline, kind: u8, index: Index&, ws: w::DecodeWorkspace&, with_bloom: bool = true) -> bool {
    index.pipeline = pipe; index.stride = file.stride;
    let span = pipe.streams[ROW_INDEX];
    if span.start == 0 { return true; }
    if !expand_stream(slice(input, span), file.codec, index.bytes, ws) ||
       !read_groups(index.bytes,stripe,pipe,kind,file.codec,file.stride,-1,index.groups,ws) { return false; }
    if !with_bloom { return true; }
    let legacy = pipe.streams[BLOOM_FILTER_UTF8].start == 0;
    let bits = if legacy { pipe.streams[BLOOM_FILTER] } else { pipe.streams[BLOOM_FILTER_UTF8] };
    if bits.start == 0 { return true; }
    var buffer: u8[>..<] = [];
    let data, valid = stream(input, bits, file.codec, buffer, ws);
    if !valid { return false; }
    var at = 0;
    var id = 0;
    while at < data.len {
        let f, ok = p::read_field(data, at, ws, true);
        if !ok { return false; }
        if f.number != 1 { continue; }
        if f.wire != 2 || id >= index.groups.len { return malformed(ws, at); }
        var g = index.groups[id]; g.legacy = legacy;
        if !bloom(data[f.payload..f.end], g, index, ws) { return false; }
        index.groups[id] = g; id++;
    }
    return id == index.groups.len || malformed(ws, at);
}
fn read_index(input: const u8[:], stripe: i64, column_id: i64, index: Index&, ws: w::DecodeWorkspace&) -> bool {
    if !begin_read(input, ws) { return false; }
    let saved = w::mark(ws);
    defer { w::restore(ws, saved); }
    var file = File {};
    if !tail(input, file, ws, false) { return false; }
    if stripe < 0 || stripe >= file.stripes.len || column_id < 0 || column_id >= file.types.len { return bad(ws, 0, "invalid ORC stripe or column id"); }
    var pipes: Pipeline[>..<] = [];
    let info = file.stripes[stripe];
    if !load_directory(input, file, info, pipes, ws) { return false; }
    var staged = Index {};
    if !read_indexes(input,file,info,pipes[column_id],file.types[column_id].kind,staged,ws) { return false; }
    let size = staged.bytes.len as u64 + staged.groups.len as u64 * storage_size(RowGroup {});
    if !w::work(ws,size,0) || !w::reserve_result(ws,size,0) { return false; }
    clear_index(index);
    index.pipeline = staged.pipeline; index.stride = staged.stride;
    index.bytes.append(staged.bytes); index.groups.append(staged.groups);
    ws.state = m::State.Complete; return true;
}
