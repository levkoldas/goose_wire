// Encapsulation, legacy IPC prefixes and file random access:
// https://arrow.apache.org/docs/format/Columnar.html#ipc-streaming-format
// https://github.com/apache/arrow/blob/main/format/File.fbs
namespace goose_wire_arrow_ipc;
import std;
import binary;
import model;
import columnar;
import workspace;
import error;
import flatbuffers_view;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

struct Message {
    root: F::Table, header: F::Table, extent: Block = Block {}, origin: i64 = 0,
    tag: u8 = 0, version: u64 = 0, needed: i64 = 0
}
struct Directory {
    schema: F::Table, origin: i64, start: i64, footer: F::Table,
    dictionaries: F::Vector, records: F::Vector, file: bool, needed: i64 = 0
}
// Reuse with an immutable input (or an extended prefix of that same stream).
// Cursor and dictionary history advance only once a complete batch is valid.
root struct Reader {
    offset: i64 = 0, index: i64 = 0, finished: bool = false, needed: i64 = 0,
    dictionaries: Dictionary[>..<] = [],
    // Framing hints for a suspended poll, never committed reader progress.
    probe_offset: i64 = 0, probe_index: i64 = 0, probe_dictionaries: u64 = 0
}
struct FieldStats { length: i64, null_count: i64 }
root struct Statistics {
    info: BatchInfo = BatchInfo {}, file_batches: i64 = -1,
    fields: FieldStats[>..<] = [],
    message_metadata: C::Metadata[>..<] = [], footer_metadata: C::Metadata[>..<] = []
}
fn incomplete(msg: Message&, start: i64, size: u64, partial: bool, ws: W::DecodeWorkspace&) -> bool {
    if !partial { return W::fail(ws, E::Category.UnexpectedEnd, start as u64, "truncated IPC message"); }
    if !W::admit_extent(ws, start as u64, size, min(ws.limits.input_bytes, 0x7FFFFFFFFFFFFFFF), start as u64, "IPC frame exceeds input budget") { return false; }
    msg.needed = start + size as i64;
    return true;
}
fn message(input: const u8[:], at: i64, ws: W::DecodeWorkspace&, partial: bool = false) -> Message, bool {
    let empty = F::Table { input[..0] };
    var result = Message { empty, empty };
    let first, ok = binary::read_u32le(input, at);
    if !ok {
        if at < 0 || at > input.len { return result, bad(ws, 0, "invalid IPC message offset"); }
        let pending = incomplete(result, at, 4, partial, ws);
        return result, pending;
    }
    var offset = at + 4;
    var size = first;
    if first == 0xFFFFFFFF {
        let next, full = binary::read_u32le(input, offset);
        if !full {
            let pending = incomplete(result, offset, 4, partial, ws);
            return result, pending;
        }
        size = next;
        offset += 4;
    }
    result.origin = offset;
    result.extent = Block { at, offset - at + size, 0 };
    if size == 0 { return result, true; }
    if size > 0x7FFFFFFF || result.extent.metadata % 8 != 0 {
        return result, bad(ws, at, "invalid IPC metadata extent");
    }
    if !binary::range_ok(input, offset, size) {
        let pending = incomplete(result, offset, size, partial, ws);
        return result, pending;
    }
    let root, valid = F::root_table(input[offset..offset + size], ws);
    if !valid { return result, false; }
    let version, version_ok = F::scalar(root, 0, 2, 0, ws);
    if !version_ok { return result, false; }
    if version != V4 && version != V5 { return result, unsupported(ws, at, "unsupported IPC metadata version"); }
    let tag, tagged = F::scalar(root, 1, 1, 0, ws);
    if !tagged { return result, false; }
    if tag < SCHEMA || tag > RECORD { return result, unsupported(ws, at, "expected IPC schema, dictionary or record batch"); }
    let header, found = F::child(root, 2, ws);
    if !found { return result, false; }
    if header.at == 0 { return result, bad(ws, at, "missing IPC message header"); }
    let body, sized = F::scalar(root, 3, 8, 0, ws);
    if !sized { return result, false; }
    if body % 8 != 0 || body > 0x7FFFFFFFFFFFFFFF || (tag == SCHEMA && body != 0) {
        return result, bad(ws, at, "invalid IPC message body extent");
    }
    if body > (input.len - offset - size) as u64 {
        let pending = incomplete(result, offset + size, body, partial, ws);
        return result, pending;
    }
    result.root = root;
    result.header = header;
    result.extent.body = body as i64;
    result.tag = tag as u8;
    result.version = version;
    return result, true;
}
fn directory(input: const u8[:], container: Container, ws: W::DecodeWorkspace&, partial: bool = false) -> Directory, bool {
    let file = input.len >= 6 && input[..6] == MAGIC;
    let blank = F::Table { input[..0] };
    var dir = Directory { blank, 0, 0, blank, F::Vector { input[..0] }, F::Vector { input[..0] }, file };
    if (container == Container.File && !file) || (container == Container.Stream && file) {
        return dir, bad(ws, 0, "wrong Arrow IPC container");
    }
    var header = if file { 8 } else { 0 };
    // Older arrow-rs FileWriter versions padded the magic to the configured
    // 8/16/32/64-byte buffer alignment, not always to the first 8 bytes.
    // https://github.com/apache/arrow-rs/blob/57.0.0/arrow-ipc/src/writer.rs#L1092-L1096
    while file && header < 64 && input.len >= header + 8 && binary::u64le(input, header) == 0 { header += 8; }
    if file && (header & (header - 1)) != 0 { return dir, bad(ws, header, "invalid IPC file header padding"); }
    let first, ok = message(input, header, ws, partial);
    if !ok { return dir, false; }
    if first.needed != 0 { dir.needed = first.needed; return dir, true; }
    if first.tag != SCHEMA { return dir, bad(ws, 0, "IPC input must start with a schema"); }
    dir.start = first.extent.offset + first.extent.metadata;
    dir.origin = first.origin;
    dir.schema = first.header;
    if !file { return dir, true; }
    if input.len - dir.start < 10 || input[input.len - 6..] != MAGIC { return dir, bad(ws, input.len, "missing Arrow file trailer"); }
    let len = binary::u32le(input, input.len - 10) as i64;
    if len > 0x7FFFFFFF || len > input.len - dir.start - 10 { return dir, bad(ws, input.len - 10, "invalid Arrow footer length"); }
    let origin = input.len - 10 - len;
    let footer, valid = F::root_table(input[origin..input.len - 10], ws);
    if !valid { return dir, false; }
    let version, has_version = F::scalar(footer, 0, 2, 0, ws);
    if !has_version { return dir, false; }
    // Arrow C++ writes a V5 footer even with V4 compatibility selected.
    // Check each object independently; a union's layout is determined by
    // its RecordBatch Message, not by the footer's metadata version.
    // https://github.com/apache/arrow/blob/main/cpp/src/arrow/ipc/metadata_internal.cc
    if version != V4 && version != V5 { return dir, unsupported(ws, origin, "unsupported IPC footer version"); }
    let schema, found = F::child(footer, 1, ws);
    if !found { return dir, false; }
    if schema.at == 0 { return dir, bad(ws, origin, "missing IPC footer schema"); }
    let dictionaries, dict_ok = F::vector(footer, 2, 24, 8, ws);
    if !dict_ok { return dir, false; }
    let records, record_ok = F::vector(footer, 3, 24, 8, ws);
    if !record_ok { return dir, false; }
    return Directory { schema, origin, dir.start, footer, dictionaries, records, true }, true;
}
fn block_message(input: const u8[:], dir: Directory, blocks: F::Vector, index: u32, tag: u8,
                 ws: W::DecodeWorkspace&) -> Message, bool {
    let empty = Message { F::Table { input[..0] }, F::Table { input[..0] } };
    let pos, valid = F::element(blocks, index, ws);
    if !valid { return empty, false; }
    let offset = binary::u64le(blocks.data, pos) as! i64;
    let size = binary::u32le(blocks.data, pos + 8);
    let length = binary::u64le(blocks.data, pos + 16);
    if offset < dir.start || offset >= dir.origin || offset % 8 != 0 { return empty, bad(ws, dir.origin + pos, "invalid IPC block offset"); }
    let msg, ok = message(input[..dir.origin], offset, ws);
    if !ok { return empty, false; }
    if msg.tag != tag || size != msg.extent.metadata || length != msg.extent.body as u64 {
        return empty, bad(ws, offset, "IPC block disagrees with message");
    }
    return msg, true;
}
fn track_dictionary(reader: Reader&, msg: Message, ws: W::DecodeWorkspace&, retain: bool, probing: bool = false) -> bool {
    let id, identified = F::scalar(msg.header, 0, 8, 0, ws);
    if !identified { return false; }
    let delta, ok = F::scalar(msg.header, 2, 1, 0, ws);
    if !ok { return false; }
    if delta > 1 { return bad(ws, msg.origin, "invalid dictionary delta flag"); }
    let entry = Dictionary { id as! i64, msg.extent, delta == 1 };
    let count = if probing { reader.probe_dictionaries } else { reader.dictionaries.len as u64 };
    if !W::admit_extent(ws, count, 1, ws.limits.elements, msg.origin as u64, "too many IPC dictionary messages") { return false; }
    if probing { reader.probe_dictionaries++; return true; }
    if retain {
        if !W::reserve_result(ws, storage_size(entry), msg.origin as u64) { return false; }
    } else if !W::reserve(ws, storage_size(entry), msg.origin as u64) { return false; }
    reader.dictionaries.push(entry);
    return true;
}
fn locate(input: const u8[:], dir: Directory, reader: Reader&, target: i64, ws: W::DecodeWorkspace&,
          retain: bool, partial: bool = false) -> Message, bool {
    let empty = Message { F::Table { input[..0] }, F::Table { input[..0] } };
    if target < 0 || target == 0x7FFFFFFFFFFFFFFF { return empty, W::fail(ws, E::Category.Range, 0, "invalid IPC batch index"); }
    if reader.finished {
        if !dir.file && reader.offset != input.len { return empty, bad(ws, reader.offset, "input changed after IPC end marker"); }
        return empty, true;
    }
    if dir.file {
        if target >= dir.records.count { reader.finished = true; return empty, true; }
        if reader.dictionaries.len == 0 {
            for i in dir.dictionaries.count {
                let msg, found = block_message(input, dir, dir.dictionaries, i, DICTIONARY, ws);
                if !found || !track_dictionary(reader, msg, ws, retain) { return empty, false; }
            }
        }
        reader.index = target + 1;
        reader.finished = reader.index == dir.records.count;
        return block_message(input, dir, dir.records, target as u32, RECORD, ws);
    }
    let start = if reader.offset == 0 { dir.start } else { reader.offset };
    if start < dir.start || start > input.len { return empty, bad(ws, 0, "invalid IPC cursor offset"); }
    // Do not replay a growing sequence of complete dictionaries or skipped
    // records at every framing boundary. Probe forward without retaining
    // history, then replay once when we can actually commit a batch or EOS.
    let initial = reader.index;
    var probing = partial && reader.probe_offset > start && target >= reader.probe_index;
    var at = if probing { reader.probe_offset } else { start };
    if probing { reader.index = reader.probe_index; }
    while at < input.len || partial {
        let msg, ok = message(input, at, ws, partial);
        if !ok { return empty, false; }
        if msg.needed != 0 {
            reader.probe_offset = at;
            reader.probe_index = reader.index;
            if !probing { reader.probe_dictionaries = reader.dictionaries.len as u64; }
            return msg, true;
        }
        if probing && (msg.tag == 0 || (msg.tag == RECORD && reader.index == target)) {
            probing = false;
            reader.index = initial;
            at = start;
            continue;
        }
        at += msg.extent.metadata + msg.extent.body;
        if msg.tag == 0 {
            if at != input.len { return empty, bad(ws, at, "bytes after IPC end marker"); }
            break;
        }
        if msg.tag == DICTIONARY {
            if !track_dictionary(reader, msg, ws, retain, probing) { return empty, false; }
        } else if msg.tag == RECORD {
            if !W::admit_extent(ws, reader.index as u64, 1, ws.limits.elements, msg.origin as u64, "too many IPC record batches") { return empty, false; }
            reader.index++;
            if reader.index > target {
                reader.offset = at;
                if input.len - at == 8 && input[at..] == EOS { reader.finished = true; reader.offset = input.len; }
                return msg, true;
            }
        } else { return empty, bad(ws, msg.origin, "unexpected IPC schema change"); }
    }
    reader.finished = true;
    reader.offset = at;
    return empty, true;
}
// Commit only live dictionary chunks. Prior calls' retained descriptors were
// accounted by those calls, so release only newly superseded reservations.
fn compact_history(reader: Reader&, previous: i64, next: const i64[:], ws: W::DecodeWorkspace&) -> bool {
    var kept = 0;
    var released = 0;
    for link, i in next {
        if !W::work(ws, 1, 0) { return false; }
        if link != -2 { kept++; }
        else if i >= previous { released++; }
    }
    if kept == next.len { return true; }
    if !W::release_result(ws, released as u64 * storage_size(Dictionary { 0, Block {} }), 0) { return false; }
    var dest = 0;
    for link, i in next {
        if link == -2 { continue; }
        if dest != i { reader.dictionaries[dest] = reader.dictionaries[i]; }
        dest++;
    }
    reader.dictionaries.resize(kept, Dictionary { 0, Block {} });
    return true;
}
fn begin_read(input: const u8[:], ws: W::DecodeWorkspace&) -> bool {
    return W::begin(ws, M::Format.ArrowIPC, ws.limits, 0) && W::admit_input(ws, input.len as u64, 0);
}
fn decode_next(input: const u8[:], reader: Reader&, batch: C::Batch&, ws: W::DecodeWorkspace&, options: Options,
               schema_only: bool, iterate: bool, partial: bool = false) -> bool, bool {
    if !begin_read(input, ws) { return false, false; }
    if batch.columns.len != 0 || batch.bytes.len != 0 || batch.buffers.len != 0 || batch.metadata.len != 0 || batch.rows != 0 {
        return false, W::fail(ws, E::Category.APIState, 0, "IPC destination must be empty");
    }
    let target = if iterate && (reader.offset != 0 || reader.index != 0) { reader.index } else { options.batch_index };
    if partial && target >= reader.probe_index && input.len < reader.needed {
        if !W::work(ws, 1, input.len as u64) { return false, false; }
        ws.state = M::State.Suspended;
        return false, true;
    }
    let saved = W::mark(ws);
    let results = ws.accounting.result_bytes;
    let offset = reader.offset;
    let index = reader.index;
    let finished = reader.finished;
    let dictionaries = reader.dictionaries.len;
    defer {
        assert(W::restore(ws, saved));
        if ws.state != M::State.Suspended {
            reader.needed = 0;
            reader.probe_offset = 0;
            reader.probe_index = 0;
            reader.probe_dictionaries = 0;
        }
        if ws.state != M::State.Complete {
            C::clear(batch);
            reader.offset = offset;
            reader.index = index;
            reader.finished = finished;
            reader.dictionaries.resize(dictionaries, Dictionary { 0, Block {} });
            assert(W::release_result(ws, ws.accounting.result_bytes - results, 0));
        }
    }
    let dir, valid = directory(input, options.container, ws, partial);
    if !valid { return false, false; }
    if dir.needed != 0 {
        reader.needed = dir.needed;
        ws.state = M::State.Suspended;
        return false, true;
    }
    var msg = Message { dir.schema, dir.schema };
    var end = false;
    if !schema_only {
        let record, found = locate(input, dir, reader, target, ws, iterate, partial);
        if !found { return false, false; }
        if record.needed != 0 {
            reader.needed = record.needed;
            ws.state = M::State.Suspended;
            return false, true;
        }
        if record.tag == 0 {
            if !iterate { return false, W::fail(ws, E::Category.Range, 0, "IPC batch index outside input"); }
            if finished || (index > 0 && reader.dictionaries.len == dictionaries) {
                ws.state = M::State.Complete;
                return false, true;
            }
            end = true;
        }
        msg = record;
    }
    let big, decoded = decode_schema(dir.schema, dir.origin, batch, ws, end || options.projection.len != 0);
    if !decoded { return false, false; }
    var links: Link[>..<] = [];
    var slots: DictionarySlot[>..<] = [];
    var next: i64[>..<] = [];
    if !index_tree(batch.columns, links, ws, options.projection) || !index_dictionaries(batch, input, links, slots, ws) ||
       !index_history(reader.dictionaries, batch.columns, slots, next, dir.file, ws) { return false, false; }
    if !schema_only && !end && !read_data(input, msg, big, reader.dictionaries, next, slots, links, batch, ws) { return false, false; }
    if !check_skipped_dictionaries(input, reader.dictionaries, dictionaries, next, slots, links, batch, ws) { return false, false; }
    if end { C::clear(batch); }
    else if options.projection.len != 0 && !materialize_projection(batch, links, ws) { return false, false; }
    if schema_only {
        for i in batch.columns.len {
            var col = batch.columns[i];
            if !W::work(ws, 1, 0) || !empty_offsets(col, batch, ws) { return false, false; }
            batch.columns[i] = col;
        }
    }
    if !end && !C::validate(batch, input, ws) { return false, false; }
    if iterate && !dir.file && reader.dictionaries.len > dictionaries && !compact_history(reader, dictionaries, next, ws) { return false, false; }
    ws.state = M::State.Complete;
    return !end, true;
}
fn read_batch(input: const u8[:], batch: C::Batch&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var reader = Reader {};
    let present, ok = decode_next(input, reader, batch, ws, options, false, false);
    return present && ok;
}
fn read_schema(input: const u8[:], batch: C::Batch&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var reader = Reader {};
    let present, ok = decode_next(input, reader, batch, ws, options, true, false);
    return present && ok;
}
// (present, success). Reset the workspace and clear/replace the batch between
// calls. An incomplete frame fails without consuming it or prior dictionaries.
fn read_next(input: const u8[:], reader: Reader&, batch: C::Batch&, ws: W::DecodeWorkspace&,
             options: Options = Options {}) -> bool, bool {
    return decode_next(input, reader, batch, ws, options, false, true);
}
enum Poll { NeedInput, Batch, End, Error }
// Append bytes to a stable prefix and poll again with a ready workspace.
// NeedInput publishes the exact next framing boundary in reader.needed;
// it never publishes an incomplete dictionary or touches prior batch views.
fn poll_stream(input: const u8[:], eof: bool, reader: Reader&, batch: C::Batch&, ws: W::DecodeWorkspace&,
               options: Options = Options {}) -> Poll {
    var stream = options;
    stream.container = Container.Stream;
    let present, ok = decode_next(input, reader, batch, ws, stream, false, true, !eof);
    if !ok { return Poll.Error; }
    if ws.state == M::State.Suspended { return Poll.NeedInput; }
    return if present { Poll.Batch } else { Poll.End };
}
fn collect_metadata(t: F::Table, base: i64, out: C::Metadata[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    let entries, valid = F::vector(t, 4, 4, 4, ws);
    if !valid || !W::admit_extent(ws, 0, entries.count, ws.limits.members, t.at, "too many IPC metadata entries") { return false; }
    for i in entries.count {
        let entry, found = metadata_item(entries, i, base, -1, ws);
        if !found || !W::reserve_result(ws, storage_size(entry), t.at) { return false; }
        out.push(entry);
    }
    return true;
}
// Read the physical node statistics without touching any body bytes.
fn inspect(input: const u8[:], stats: Statistics&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !begin_read(input, ws) { return false; }
    if stats.fields.len != 0 || stats.message_metadata.len != 0 || stats.footer_metadata.len != 0 {
        return W::fail(ws, E::Category.APIState, 0, "IPC statistics destination must be empty");
    }
    let saved = W::mark(ws);
    let result = ws.accounting.result_bytes;
    defer {
        assert(W::restore(ws, saved));
        if ws.state != M::State.Complete {
            stats.fields.resize(0, FieldStats { 0, 0 });
            let empty = C::Metadata { -1, C::Buffer {}, C::Buffer {} };
            stats.message_metadata.resize(0, empty);
            stats.footer_metadata.resize(0, empty);
            assert(W::release_result(ws, ws.accounting.result_bytes - result, 0));
        }
    }
    let dir, valid = directory(input, options.container, ws);
    if !valid { return false; }
    var reader = Reader {};
    let msg, found = locate(input, dir, reader, options.batch_index, ws, false);
    if !found { return false; }
    if msg.tag == 0 { return W::fail(ws, E::Category.Range, 0, "IPC batch index outside input"); }
    let body, ok = record_body(msg, ws);
    if !ok || !collect_metadata(msg.root, msg.origin, stats.message_metadata, ws) ||
       (dir.file && !collect_metadata(dir.footer, dir.origin, stats.footer_metadata, ws)) { return false; }
    var spans = body;
    while spans.buffer < spans.buffers.count {
        let span, in_bounds = buffer_span(spans, ws);
        if !in_bounds { return false; }
    }
    for i in body.nodes.count {
        let node, node_ok = read_node(body.nodes, i, ws);
        if !node_ok || !W::reserve_result(ws, storage_size(node), body.nodes.start) { return false; }
        stats.fields.push(node);
    }
    stats.info = BatchInfo { body.rows, body.nodes.count, body.buffers.count, body.codec, msg.extent };
    stats.file_batches = if dir.file { dir.records.count } else { -1 };
    ws.state = M::State.Complete;
    return true;
}
