// https://github.com/apache/arrow/blob/main/format/Message.fbs
// https://arrow.apache.org/docs/format/Columnar.html#compression
namespace goose_wire_arrow_ipc;
import std;
import binary;
import columnar;
import workspace;
import error;
import flatbuffers_view;
import lz4;
import zstd;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

struct Body {
    nodes: F::Vector, buffers: F::Vector, counts: F::Vector, extent: Block,
    rows: i64 = 0, codec: Compression = Compression.None, legacy: bool = false,
    node: u32 = 0, buffer: u32 = 0, count: u32 = 0, end: u64 = 0
}
fn record_body(msg: Message, ws: W::DecodeWorkspace&) -> Body, bool {
    let blank = F::Vector { msg.root.data[..0] };
    var body = Body { blank, blank, blank, msg.extent };
    var t = msg.header;
    if msg.tag == DICTIONARY {
        let values, found = F::child(t, 1, ws);
        if !found { return body, false; }
        if values.at == 0 { return body, bad(ws, msg.origin, "missing IPC dictionary data"); }
        t = values;
    }
    let rows, sized = F::scalar(t, 0, 8, 0, ws);
    if !sized || !W::admit_extent(ws, 0, rows, min(ws.limits.elements, 0x7FFFFFFFFFFFFFFF), t.at, "invalid IPC batch length") { return body, false; }
    let nodes, ok = F::vector(t, 1, 16, 8, ws);
    if !ok { return body, false; }
    let buffers, found = F::vector(t, 2, 16, 8, ws);
    if !found { return body, false; }
    let compression, valid = F::child(t, 3, ws);
    if !valid { return body, false; }
    let counts, counts_ok = F::vector(t, 4, 8, 8, ws);
    if !counts_ok { return body, false; }
    body = Body { nodes, buffers, counts, msg.extent, rows as i64, Compression.None, msg.version == V4 };
    if compression.at != 0 {
        let codec, codec_ok = F::scalar(compression, 0, 1, 0, ws);
        if !codec_ok { return body, false; }
        let method, method_ok = F::scalar(compression, 1, 1, 0, ws);
        if !method_ok { return body, false; }
        if method != 0 || codec > 1 { return body, unsupported(ws, msg.origin, "unsupported IPC body compression"); }
        body.codec = if codec == 0 { Compression.LZ4Frame } else { Compression.Zstd };
    }
    return body, true;
}
fn read_node(nodes: F::Vector, index: u32, ws: W::DecodeWorkspace&) -> FieldStats, bool {
    let at, ok = F::element(nodes, index, ws);
    if !ok { return FieldStats { 0, 0 }, false; }
    let length = binary::u64le(nodes.data, at);
    let nulls = binary::u64le(nodes.data, at + 8);
    if length > 0x7FFFFFFFFFFFFFFF || nulls > length { return FieldStats { 0, 0 }, bad(ws, at, "invalid IPC field node"); }
    if !W::admit_extent(ws, 0, length, ws.limits.elements, at, "IPC column length exceeds limit") { return FieldStats { 0, 0 }, false; }
    return FieldStats { length as i64, nulls as i64 }, true;
}
fn buffer_span(body: Body&, ws: W::DecodeWorkspace&) -> C::Buffer, bool {
    let empty = C::Buffer {};
    let at, ok = F::element(body.buffers, body.buffer, ws);
    if !ok { return empty, false; }
    body.buffer++;
    let offset = binary::u64le(body.buffers.data, at);
    let size = binary::u64le(body.buffers.data, at + 8);
    if offset % 8 != 0 || offset > body.extent.body as u64 || size > body.extent.body as u64 - offset {
        return empty, bad(ws, at, "IPC buffer escapes body or is misaligned");
    }
    if size == 0 { return empty, true; }
    if offset < body.end { return empty, bad(ws, at, "overlapping or out-of-order IPC buffers"); }
    if body.codec != Compression.None && size < 8 { return empty, bad(ws, at, "truncated IPC buffer length prefix"); }
    body.end = offset + size;
    return C::Buffer { body.extent.offset + body.extent.metadata + offset as i64, size as i64, true }, true;
}
// Message.fbs requires exactly one LZ4 frame, unlike a generic LZ4 stream
// which may contain multiple data frames and skippable frames.
fn unpack_lz4(data: const u8[:], out: u8[>..<]&, ws: W::DecodeWorkspace&, expected: i64) -> bool {
    if data.len < 4 || binary::u32le(data, 0) != 0x184D2204 { return bad(ws, 0, "expected an IPC LZ4 frame"); }
    var pos = 4;
    if !W::work(ws, data.len as u64, 0) ||
       !goose_wire_lz4::read_frame(data, pos, out, ws, goose_wire_lz4::Decode { true }, expected) { return false; }
    return pos == data.len || bad(ws, pos, "trailing bytes after IPC LZ4 frame");
}
fn load_buffer(input: const u8[:], body: Body&, keep: bool, batch: C::Batch&, ws: W::DecodeWorkspace&) -> C::Buffer, bool {
    let empty = C::Buffer {};
    let span, ok = buffer_span(body, ws);
    if !ok || !keep || span.length == 0 { return empty, ok; }
    let first = span.offset;
    let size = span.length;
    if body.codec == Compression.None { return span, true; }
    let expected = binary::u64le(input, first);
    if expected == 0xFFFFFFFFFFFFFFFF { return C::Buffer { first + 8, size - 8, true }, true; }
    if expected > 0x7FFFFFFFFFFFFFFF { return empty, bad(ws, first, "negative IPC uncompressed length"); }
    let start = batch.bytes.len;
    if !W::admit_native_bytes(ws, start as u64, expected, first as u64) || !W::reserve_result(ws, expected, first as u64) { return empty, false; }
    // The codec appends directly to the result arena. Enforce the reserved
    // extent during expansion, not just after the entire frame is decoded.
    let mark = W::mark(ws);
    defer assert(W::restore(ws, mark));
    let compressed = input[first + 8..first + size];
    let unpacked = if body.codec == Compression.LZ4Frame { unpack_lz4(compressed, batch.bytes, ws, expected as i64) }
                   else { goose_wire_zstd::decompress(compressed, batch.bytes, ws, expected as i64) };
    if !unpacked { return empty, false; }
    if (batch.bytes.len - start) as u64 != expected { return empty, bad(ws, first, "IPC decompressed length mismatch"); }
    return C::Buffer { start, expected as i64 }, true;
}
fn reverse_word(data: u8[:], at: i64, width: i64) {
    for i in width / 2 {
        let last = at + width - i - 1;
        let temp = data[at + i];
        data[at + i] = data[last];
        data[last] = temp;
    }
}
// The IPC byte-order flag applies to body scalars only, never to metadata,
// compression prefixes, inline byte strings or the prefix of a long view.
fn little_endian(input: const u8[:], batch: C::Batch&, span: C::Buffer&, kind: C::Kind,
                 width: i64, ws: W::DecodeWorkspace&) -> bool {
    if span.length == 0 || width <= 1 { return true; }
    if span.external {
        let owned, ok = C::store(batch, input[span.offset..span.offset + span.length], ws);
        if !ok { return false; }
        span = owned;
    }
    for i in span.length / width {
        let at = span.offset + i * width;
        if !W::work(ws, width as u64, at as u64) { return false; }
        if kind == C::Kind.IntervalMonthDayNano || kind == C::Kind.IntervalDayTime {
            reverse_word(batch.bytes, at, 4);
            reverse_word(batch.bytes, at + 4, 4);
            if width == 16 { reverse_word(batch.bytes, at + 8, 8); }
        } else if variadic(kind) {
            reverse_word(batch.bytes, at, 4);
            if binary::u32le(batch.bytes, at) > 12 {
                reverse_word(batch.bytes, at + 8, 4);
                reverse_word(batch.bytes, at + 12, 4);
            }
        } else { reverse_word(batch.bytes, at, width); }
    }
    return true;
}
fn empty_offsets(col: C::Column&, batch: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    if col.length == 0 && col.offsets.length == 0 && (variable(col.kind) || list_offsets(col.kind)) {
        let width = if wide_offsets(col.kind) { 8 } else { 4 };
        let zero, ok = C::allocate(batch, 1, width, ws);
        if !ok { return false; }
        col.offsets = zero;
    }
    return true;
}
fn load_column(input: const u8[:], body: Body&, col: C::Column&, batch: C::Batch&, keep: bool,
               big: bool, ws: W::DecodeWorkspace&) -> bool {
    let node, found = read_node(body.nodes, body.node, ws);
    if !found { return false; }
    body.node++;
    col.length = node.length;
    col.null_count = node.null_count;
    let k = col.kind;
    let shape = layout(k, body.legacy);
    if shape.validity {
        let validity, ok = load_buffer(input, body, keep, batch, ws);
        if !ok { return false; }
        if !union_kind(k) || col.null_count != 0 { col.validity = validity; }
    }
    if shape.offsets && !union_kind(k) {
        let offsets, ok = load_buffer(input, body, keep, batch, ws);
        if !ok { return false; }
        col.offsets = offsets;
    }
    if shape.data {
        let data, ok = load_buffer(input, body, keep, batch, ws);
        if !ok { return false; }
        col.data = data;
    }
    if k == C::Kind.DenseUnion {
        let offsets, ok = load_buffer(input, body, keep, batch, ws);
        if !ok { return false; }
        col.offsets = offsets;
    }
    if variadic(k) {
        let at, ok = F::element(body.counts, body.count, ws);
        if !ok { return false; }
        body.count++;
        let count = binary::u64le(body.counts.data, at);
        if count > body.buffers.count - body.buffer { return bad(ws, at, "IPC variadic buffer count exceeds buffer vector"); }
        if keep {
            col.buffer_start = batch.buffers.len;
            col.buffer_count = count as i64;
            if !W::reserve_result(ws, count * storage_size(C::Buffer {}), at) { return false; }
        }
        for i in count as i64 {
            let span, valid = load_buffer(input, body, keep, batch, ws);
            if !valid { return false; }
            if keep { batch.buffers.push(span); }
        }
    }
    if !keep { return true; }
    if big {
        let width = if wide_offsets(k) { 8 } else { 4 };
        let unit = if variadic(k) { 16 } else if list_view(k) { width } else if k == C::Kind.Dictionary { C::fixed_width(col.index_kind) } else { C::fixed_width(k) };
        if !little_endian(input, batch, col.offsets, k, width, ws) || !little_endian(input, batch, col.data, k, unit, ws) { return false; }
    }
    return empty_offsets(col, batch, ws);
}
fn load_record(input: const u8[:], msg: Message, big: bool, links: const Link[:], batch: C::Batch&,
               first: i64, stop: i64, ws: W::DecodeWorkspace&, header_only: bool = false) -> bool {
    let record, ok = record_body(msg, ws);
    if !ok { return false; }
    var body = record;
    if !header_only && (msg.tag == RECORD || first == 0) { batch.rows = body.rows; }
    var i = first;
    while i < stop {
        var col = batch.columns[i];
        if !load_column(input, body, col, batch, !header_only && links[i].selected, big, ws) { return false; }
        if (i == first || col.parent < 0) && col.length != body.rows { return bad(ws, msg.origin, "IPC row count differs from field length"); }
        if !header_only { batch.columns[i] = col; }
        i = if col.kind == C::Kind.Dictionary { links[i].stop } else { i + 1 };
    }
    return body.node == body.nodes.count && body.buffer == body.buffers.count && body.count == body.counts.count ||
        bad(ws, msg.origin, "IPC batch node, buffer or variadic count mismatch");
}
fn dictionary_message(input: const u8[:], entry: Dictionary, ws: W::DecodeWorkspace&) -> Message, bool {
    let msg, ok = message(input, entry.extent.offset, ws);
    if !ok { return msg, false; }
    if msg.tag != DICTIONARY { return msg, bad(ws, entry.extent.offset, "IPC dictionary history no longer matches input"); }
    return msg, true;
}
// A projected-out or superseded dictionary still belongs to the physical
// stream. Walk its nodes and spans without inflating buffers or overwriting
// live values. Retained history was checked when it was first committed.
fn check_skipped_dictionaries(input: const u8[:], entries: const Dictionary[:], previous: i64,
                              next: const i64[:], slots: const DictionarySlot[:], links: const Link[:],
                              batch: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    for i in previous..entries.len {
        let pos = dictionary_slot(slots, batch.columns, entries[i].id, ws);
        if pos < 0 { return false; }
        if next[i] != -2 && slots[pos].loaded >= 0 { continue; }
        let field = slots[pos].field;
        let msg, ok = dictionary_message(input, entries[i], ws);
        if !ok || !load_record(input, msg, false, links, batch, field + 1, links[field].stop, ws, true) { return false; }
    }
    return true;
}
fn dictionary_part(input: const u8[:], entry: Dictionary, big: bool, schema: const C::Column[:],
                   first: i64, stop: i64, part: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    let msg, ok = dictionary_message(input, entry, ws);
    if !ok { return false; }
    for i in first..stop {
        var col = schema[i];
        col.parent = if i == first { -1 } else { col.parent - first };
        // All chunks share one schema. Joining names and timezones would
        // copy them at every merge and leave dead bytes in the final arena;
        // import_joined restores the original schema views.
        col.name = C::Buffer {};
        col.timezone = C::Buffer {};
        if !C::add(part, col, ws) { return false; }
    }
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    var links: Link[>..<] = [];
    return index_tree(part.columns, links, ws) && load_record(input, msg, big, links, part, 0, part.columns.len, ws);
}
fn import_joined(joined: C::Batch&, batch: C::Batch&, first: i64, ws: W::DecodeWorkspace&) -> bool {
    let span, ok = C::store(batch, joined.bytes, ws);
    if !ok { return false; }
    let base = batch.buffers.len;
    for buf in joined.buffers {
        if !W::work(ws, 1, 0) || !W::reserve_result(ws, storage_size(buf), 0) { return false; }
        batch.buffers.push(C::Buffer { span.offset + buf.offset, buf.length });
    }
    for field, i in joined.columns {
        if !W::work(ws, 1, 0) { return false; }
        var col = field;
        col.parent = batch.columns[first + i].parent;
        col.name = batch.columns[first + i].name;
        col.timezone = batch.columns[first + i].timezone;
        col.validity.offset += span.offset;
        col.data.offset += span.offset;
        col.offsets.offset += span.offset;
        col.buffer_start += base;
        batch.columns[first + i] = col;
    }
    return true;
}
// Group interleaved dictionaries in message order. Validate the entire ID
// history even under projection: a later replacement cannot repair a delta
// without a base. Never mutate retained history before committing the batch.
fn index_history(entries: const Dictionary[:], columns: const C::Column[:], slots: DictionarySlot[>..<]&,
                 next: i64[>..<]&, file: bool, ws: W::DecodeWorkspace&) -> bool {
    if entries.len == 0 { return true; }
    if !W::reserve_array(ws, entries.len as u64, 8, 0) { return false; }
    for entry, i in entries {
        let pos = dictionary_slot(slots, columns, entry.id, ws);
        if pos < 0 { return false; }
        var slot = slots[pos];
        if slot.field < 0 { return bad(ws, entry.extent.offset, "unknown IPC dictionary ID"); }
        if entry.delta {
            if slot.head < 0 { return bad(ws, entry.extent.offset, "IPC delta without a dictionary"); }
            next[slot.tail] = i;
        } else {
            if file && slot.head >= 0 { return bad(ws, entry.extent.offset, "dictionary replacement in IPC file"); }
            var old = slot.head;
            while old >= 0 {
                if !W::work(ws, 1, 0) { return false; }
                let following = next[old];
                next[old] = -2;
                old = following;
            }
            slot.head = i;
            slot.count = 0;
        }
        next.push(-1);
        slot.tail = i;
        slot.count++;
        slots[pos] = slot;
    }
    return true;
}
// A joined subtree is backed entirely by its arena. Borrow those bytes for
// the next merge, rebasing just the variadic buffer ordinals in the view.
fn joined_view(arena: C::Batch&, first: i64, stop: i64, base: i64, end: i64,
               part: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    part.rows = arena.columns[first].length;
    for i in first..stop {
        if !W::work(ws, 1, 0) { return false; }
        var col = arena.columns[i];
        col.name.external = true;
        col.timezone.external = true;
        col.validity.external = true;
        col.offsets.external = true;
        col.data.external = true;
        col.buffer_start -= base;
        if !C::add(part, col, ws) { return false; }
    }
    for i in base..end {
        var buf = arena.buffers[i];
        if !W::work(ws, 1, 0) || !W::reserve_result(ws, storage_size(buf), 0) { return false; }
        buf.external = true;
        part.buffers.push(buf);
    }
    return true;
}
fn merge_parts(input: const u8[:], arena: const u8[:], left: i64, right: i64,
               a: C::Batch&, b: C::Batch&, dst: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    let ls = if left == 1 { input } else { arena };
    let rs = if right == 1 { input } else { arena };
    if !C::validate(a, ls, ws) || !C::validate(b, rs, ws) { return false; }
    return C::join_columns(a, ls, b, rs, dst, ws);
}
// Balanced concatenation avoids repeatedly copying and validating a growing
// prefix. Alternate two arenas: when we return, all child storage has been
// released and only this subtree's columns remain appended to dst. Recursion
// halves the message count, never follows schema nesting.
recursive fn join_dictionary(input: const u8[:], entries: const Dictionary[:], next: const i64[:], cursor: i64&,
                             count: i64, big: bool, schema: const C::Column[:], first: i64, stop: i64,
                             even: C::Batch&, odd: C::Batch&, a: C::Batch&, b: C::Batch&, ws: W::DecodeWorkspace&,
                             flipped: bool = false) -> bool {
    let temp: C::Batch& = if flipped { even } else { odd };
    let baseline = ws.accounting.result_bytes;
    let columns = temp.columns.len;
    let buffers = temp.buffers.len;
    let bytes = temp.bytes.len;
    let right = count / 2;
    let left = count - right;
    if left > 1 && !join_dictionary(input, entries, next, cursor, left, big, schema, first, stop, even, odd, a, b, ws, !flipped) { return false; }
    let mid = temp.columns.len;
    let split = temp.buffers.len;
    if right > 1 && !join_dictionary(input, entries, next, cursor, right, big, schema, first, stop, even, odd, a, b, ws, !flipped) { return false; }
    if left == 1 {
        if !dictionary_part(input, entries[cursor], big, schema, first, stop, a, ws) { return false; }
        cursor = next[cursor];
    } else if !joined_view(temp, columns, mid, buffers, split, a, ws) { return false; }
    if right == 1 {
        if !dictionary_part(input, entries[cursor], big, schema, first, stop, b, ws) { return false; }
        cursor = next[cursor];
    } else if !joined_view(temp, mid, temp.columns.len, split, temp.buffers.len, b, ws) { return false; }
    let release = ws.accounting.result_bytes - baseline;
    let ok = if flipped { merge_parts(input, even.bytes, left, right, a, b, odd, ws) }
             else { merge_parts(input, odd.bytes, left, right, a, b, even, ws) };
    if !ok { return false; }
    C::clear(a);
    C::clear(b);
    temp.columns.resize(columns, C::Column {});
    temp.buffers.resize(buffers, C::Buffer {});
    temp.bytes.resize(bytes, 0);
    return W::release_result(ws, release, 0);
}
fn load_dictionary(input: const u8[:], entries: const Dictionary[:], next: const i64[:], slot: DictionarySlot,
                   big: bool, links: const Link[:], batch: C::Batch&, index: i64, ws: W::DecodeWorkspace&) -> bool {
    let first = index + 1;
    let stop = links[index].stop;
    let start = slot.head;
    if start < 0 {
        for i in first..stop {
            var col = batch.columns[i];
            if !W::work(ws, 1, 0) || !empty_offsets(col, batch, ws) { return false; }
            batch.columns[i] = col;
        }
        return true;
    }
    if slot.loaded >= 0 {
        for i in first..stop {
            if !W::work(ws, 1, 0) { return false; }
            var col = batch.columns[slot.loaded + (i - index)];
            col.parent = batch.columns[i].parent;
            col.name = batch.columns[i].name;
            col.timezone = batch.columns[i].timezone;
            batch.columns[i] = col;
        }
        return true;
    }
    if slot.count == 1 {
        let msg, ok = dictionary_message(input, entries[start], ws);
        return ok && load_record(input, msg, big, links, batch, first, stop, ws);
    }
    var joined = C::Batch {};
    var temp = C::Batch {};
    var a = C::Batch {};
    var b = C::Batch {};
    var cursor = start;
    let baseline = ws.accounting.result_bytes;
    if !join_dictionary(input, entries, next, cursor, slot.count, big, batch.columns, first, stop, joined, temp, a, b, ws) { return false; }
    let release = ws.accounting.result_bytes - baseline;
    return import_joined(joined, batch, first, ws) && W::release_result(ws, release, 0);
}
fn read_data(input: const u8[:], msg: Message, big: bool, dictionaries: const Dictionary[:], next: const i64[:],
             slots: DictionarySlot[>..<]&, links: const Link[:], batch: C::Batch&, ws: W::DecodeWorkspace&) -> bool {
    if !load_record(input, msg, big, links, batch, 0, batch.columns.len, ws) { return false; }
    if slots.len == 0 { return true; }
    for i in batch.columns.len {
        if !W::work(ws, 1, 0) { return false; }
        let field = batch.columns[i];
        if field.kind != C::Kind.Dictionary { continue; }
        let pos = dictionary_slot(slots, batch.columns, field.dictionary_id, ws);
        if pos < 0 { return false; }
        // Dictionary definitions may follow an empty or all-null array,
        // but never an array with live indices, even under projection.
        if slots[pos].head < 0 && field.length != field.null_count { return bad(ws, i, "missing IPC dictionary"); }
        if !links[i].selected { continue; }
        if !load_dictionary(input, dictionaries, next, slots[pos], big, links, batch, i, ws) { return false; }
        slots[pos].loaded = i;
    }
    return true;
}
