import std;
import binary;
import arrow_ipc;
import columnar;
import workspace;
import model;
import error;
import flatbuffers_view;
namespace A = goose_wire_arrow_ipc;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

fn sample(batch: C::Batch&) {
    batch.rows = 3;
    batch.bytes.append("kindkey\xFF");
    batch.bytes.append("\x00\x01\x00");
    batch.bytes.append("\x05");
    batch.bytes.append("redblue");
    batch.bytes.append("\x00\x00\x00\x00\x03\x00\x00\x00\x07\x00\x00\x00");
    batch.columns.push(C::Column { kind: C::Kind.Dictionary, name: C::Buffer { 0, 4 }, length: 3,
        data: C::Buffer { 8, 3 }, dictionary_id: 12, index_kind: C::Kind.I8 });
    batch.columns.push(C::Column { kind: C::Kind.Utf8, parent: 0, length: 2,
        offsets: C::Buffer { 19, 12 }, data: C::Buffer { 12, 7 } });
    batch.columns.push(C::Column { kind: C::Kind.FixedList, length: 3,
        null_count: 1, validity: C::Buffer { 11, 1 }, width: 1024 });
    batch.columns.push(C::Column { kind: C::Kind.U8, parent: 2, length: 3072, data: C::Buffer { 31, 3072 } });
    batch.bytes.resize(31 + 3072, 97);
    batch.metadata.push(C::Metadata { -1, C::Buffer { 4, 3 }, C::Buffer { 7, 1 } });
    batch.metadata.push(C::Metadata { 2, C::Buffer { 4, 3 }, C::Buffer { 0, 4 } });
}
fn roundtrip(container: A::Container, codec: A::Compression) {
    var ws = W::DecodeWorkspace {};
    var data = C::Batch {};
    sample(data);
    var out: u8[>..<] = [13];
    let pairs = [A::KeyValue { "a", "\xFE" }];
    var opts = A::Options { container: container, compression: codec, alignment: 64, message_metadata: pairs };
    if container == A::Container.File { opts.footer_metadata = pairs; }
    assert(A::write_batch(data, "", out, ws, opts));
    assert(out[0] == 13 && ws.accounting.output_bytes == (out.len - 1) as u64 && ws.accounting.scratch_bytes == 0);
    var bytes: u8[>..] = [];
    bytes.append(out[1..]);
    assert(W::reset(ws));
    var stats = A::Statistics {};
    assert(A::inspect(bytes, stats, ws));
    assert(stats.info.compression == codec && stats.info.rows == 3 && stats.info.nodes == 3);
    assert(stats.fields[1].null_count == 1 && stats.message_metadata.len == 1);
    assert(C::view(data, bytes, stats.message_metadata[0].value) == "\xFE");
    if container == A::Container.File {
        assert(stats.file_batches == 1 && stats.footer_metadata.len == 1);
        let schema, valid = A::message(bytes, 8, ws);
        var custom: C::Metadata[>..<] = [];
        assert(valid && A::collect_metadata(schema.root, schema.origin, custom, ws));
        assert(custom.len == 1 && C::view(data, bytes, custom[0].value) == "\xFE");
    }
    var decoded = C::Batch {};
    assert(W::reset(ws));
    assert(A::read_batch(bytes, decoded, ws));
    assert(ws.state == M::State.Complete && ws.format == M::Format.ArrowIPC && ws.accounting.scratch_bytes == 0);
    assert(decoded.rows == 3 && decoded.columns.len == 4 && decoded.columns[0].index_kind == C::Kind.I8);
    assert(C::view(decoded, bytes, decoded.columns[0].name) == "kind");
    assert(C::view(decoded, bytes, decoded.columns[1].data) == "redblue");
    assert(C::view(decoded, bytes, decoded.metadata[0].value) == "\xFF");
    assert(C::view(decoded, bytes, decoded.columns[3].data) == data.bytes[31..]);
    if codec == A::Compression.None { assert(decoded.bytes.len == 0 && decoded.columns[3].data.external); }
    else { assert(decoded.bytes.len == 3072 && !decoded.columns[3].data.external); }
    C::clear(decoded);
    assert(W::reset(ws));
    let indices: u32[1] = [0];
    ws.limits.result_bytes = 2 * storage_size(C::Column {}) + storage_size(data.metadata[0]);
    assert(A::read_batch(bytes, decoded, ws, A::Options { projection: indices }));
    assert(decoded.columns.len == 2 && decoded.bytes.len == 0 && decoded.metadata.len == 1);
    ws.limits = M::Limits {};
    C::clear(decoded);
    assert(W::reset(ws));
    let second: u32[1] = [1];
    assert(A::read_schema(bytes, decoded, ws, A::Options { projection: second }));
    assert(decoded.columns.len == 2 && decoded.columns[1].parent == 0 && decoded.metadata[1].column == 0);
    C::clear(decoded);
    assert(W::reset(ws));
    let short = stats.info.extent.offset + stats.info.extent.metadata + stats.info.extent.body - 1;
    assert(!A::read_batch(bytes[..short], decoded, ws));
    assert(decoded.columns.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn iteration(container: A::Container) {
    var ws = W::DecodeWorkspace {};
    var data = C::Batch {};
    sample(data);
    var other = C::Batch {};
    sample(other);
    other.bytes[8] = 1;
    if container == A::Container.Stream { other.bytes[12] = 'R'; }
    var out: u8[>..<] = [];
    var writer = A::Writer { data, "", out, ws, A::Options { container: container } };
    assert(A::begin_writer(writer));
    assert(A::append_batch(writer, data, ""));
    assert(A::append_batch(writer, other, ""));
    assert(A::finish_writer(writer));
    var input: u8[>..] = [];
    input.append(out);
    var reader = A::Reader {};
    var got = C::Batch {};
    for i in 3 {
        assert(W::reset(ws));
        C::clear(got);
        let present, ok = A::read_next(input, reader, got, ws);
        assert(ok && present == (i < 2));
        if present {
            assert(C::view(got, input, got.columns[0].data)[0] == i);
            assert(reader.dictionaries.len == 1);
        }
    }
    assert(W::reset(ws));
    assert(A::read_batch(input, got, ws, A::Options { batch_index: 1 }));
    assert(C::view(got, input, got.columns[1].data) == other.bytes[12..19]);
}
fn incremental() {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var wire: u8[>..<] = [];
    assert(A::write_batch(data, "", wire, ws, A::Options { compression: A::Compression.LZ4Frame }));
    var reader = A::Reader {};
    var out = C::Batch {};
    var input: u8[>..] = [];
    var emitted = false;
    loop {
        assert(W::reset(ws));
        let state = A::poll_stream(input, false, reader, out, ws);
        if state == A::Poll.NeedInput {
            assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && out.columns.len == 0);
            assert(reader.needed > input.len && reader.needed <= wire.len);
            input.append(wire[input.len..min(input.len + 13, reader.needed)]);
        } else if state == A::Poll.Batch {
            assert(!emitted && out.rows == 3 && C::view(out, input, out.columns[1].data) == "redblue");
            emitted = true;
            C::clear(out);
        } else {
            assert(state == A::Poll.End && emitted && input.len == wire.len);
            break;
        }
    }
    input.push(42);
    assert(W::reset(ws));
    assert(A::poll_stream(input, true, reader, out, ws) == A::Poll.Error);
    assert(reader.finished && out.columns.len == 0 && ws.accounting.result_bytes == 0);
}
fn incremental_seek() {
    var data = C::Batch { rows: 1 };
    data.columns.push(C::Column { kind: C::Kind.U8, length: 1, data: C::Buffer { 0, 1, true } });
    var ws = W::DecodeWorkspace {};
    var wire: u8[>..<] = [];
    var writer = A::Writer { data, "x", wire, ws };
    assert(A::begin_writer(writer));
    for i in 64 { assert(A::append_batch(writer, data, "x")); }
    assert(A::finish_writer(writer));
    var input: u8[>..] = [];
    input.append(wire);
    var got = C::Batch {};
    var reader = A::Reader {};
    let opts = A::Options { batch_index: 63 };
    // Suspending a seek does not commit the skipped records. A different
    // target already in the same prefix should be immediately available.
    let short = input[..input.len - 16];
    assert(W::reset(ws) && A::poll_stream(short, false, reader, got, ws, opts) == A::Poll.NeedInput);
    assert(reader.index == 0 && reader.offset == 0 && reader.needed > short.len);
    assert(W::reset(ws) && A::poll_stream(short, false, reader, got, ws) == A::Poll.Batch);
    assert(reader.index == 1 && reader.needed == 0 && C::view(got, input, got.columns[0].data) == "x");
    C::clear(got);
    var previous: u64 = 0;
    for n in [32, 64] {
        var cursor = A::Reader {};
        var work: u64 = 0;
        loop {
            assert(W::reset(ws));
            let size = cursor.needed;
            let state = A::poll_stream(input[..size], false, cursor, got, ws, A::Options { batch_index: n - 1 });
            work += ws.accounting.work;
            if state == A::Poll.Batch { break; }
            assert(state == A::Poll.NeedInput && cursor.needed > size && cursor.index == 0);
        }
        assert(cursor.index == n && C::view(got, input, got.columns[0].data) == "x");
        // Doubling the number of boundaries must not quadruple scan work.
        if previous != 0 { assert(work < 3 * previous); }
        previous = work;
        C::clear(got);
    }
}
fn aligned_file_header() {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var wire: u8[>..<] = [];
    assert(A::write_batch(data, "", wire, ws, A::Options { container: A::Container.File }));
    var base: u8[>..] = [];
    base.append(wire);
    let dir, ok = A::directory(base, A::Container.File, ws);
    assert(ok);
    // Rebase both footer block vectors as in a 64-byte-aligned arrow-rs file.
    var input: u8[>..] = [];
    input.append(base[..8]);
    input.resize(64, 0);
    input.append(base[8..]);
    for blocks in [dir.dictionaries, dir.records] {
        let at = dir.origin + blocks.start;
        let offset = binary::u64le(base, at) + 56;
        for i in 8 { input[at + 56 + i] = (offset >> (8 * i)) as! u8; }
    }
    var reader = A::Reader {};
    var got = C::Batch {};
    assert(W::reset(ws));
    let present, read = A::read_next(input, reader, got, ws);
    assert(present && read && reader.finished && C::view(got, input, got.columns[1].data) == "redblue");
    C::clear(got);
    assert(W::reset(ws) && A::poll_stream(input, true, reader, got, ws) == A::Poll.Error);
    assert(reader.finished && reader.index == 1 && got.columns.len == 0);
}
fn limits() {
    var ws = W::DecodeWorkspace {};
    var sample_batch = C::Batch {};
    sample(sample_batch);
    var out: u8[>..<] = [42];
    let opts = A::Options { container: A::Container.File };
    ws.limits.output_bytes = 500;
    assert(!A::write_batch(sample_batch, "", out, ws, opts));
    assert(ws.error.category == E::Category.LimitExceeded && ws.accounting.scratch_bytes == 0 && out.len == 1 && out[0] == 42);
    assert(W::reset(ws));
    ws.limits = M::Limits {};
    assert(A::write_batch(sample_batch, "", out, ws, opts));
    var input: u8[>..] = [];
    input.append(out[1..]);
    var batch = C::Batch {};
    assert(W::reset(ws));
    ws.limits.result_bytes = 300;
    assert(!A::read_batch(input, batch, ws) && ws.error.category == E::Category.LimitExceeded);
    assert(batch.columns.len == 0 && batch.metadata.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    ws.limits = M::Limits {};
    assert(W::configure_test_cancellation(ws, 25));
    assert(!A::read_batch(input, batch, ws) && ws.state == M::State.Cancelled);
    assert(batch.columns.len == 0 && batch.metadata.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn schema_without_records(container: A::Container) {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_schema(data, "", out, ws, A::Options { container: container }));
    var input: u8[>..] = [];
    input.append(out);
    var schema = C::Batch {};
    assert(W::reset(ws));
    assert(A::read_schema(input, schema, ws));
    assert(schema.rows == 0 && schema.columns.len == 4 && schema.columns[1].kind == C::Kind.Utf8);
    assert(C::view(schema, input, schema.metadata[0].value) == "\xFF");
    var reader = A::Reader {};
    C::clear(schema);
    assert(W::reset(ws));
    let present, ok = A::read_next(input, reader, schema, ws);
    assert(ok && !present && reader.finished && reader.index == 0);
}
fn damaged_buffer(codec: A::Compression) {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_batch(data, "", out, ws, A::Options { container: A::Container.File, compression: codec }));
    var input: u8[>..] = [];
    input.append(out);
    assert(W::reset(ws));
    var stats = A::Statistics {};
    assert(A::inspect(input, stats, ws));
    let extent = stats.info.extent;
    let msg, found = A::message(input, extent.offset, ws);
    assert(found);
    let body, valid = A::record_body(msg, ws);
    assert(valid);
    let at = body.buffers.start + (body.buffers.count - 1) * 16;
    let relative = binary::u64le(body.buffers.data, at);
    let buffer = extent.offset + extent.metadata + relative as i64;
    let length = binary::u64le(input, buffer);
    assert(length == data.columns[3].data.length as u64);
    input[buffer] ^= 1;
    var got = C::Batch {};
    var reader = A::Reader {};
    assert(W::reset(ws));
    let available, ok = A::read_next(input, reader, got, ws);
    assert(!available && !ok && reader.index == 0 && !reader.finished && reader.dictionaries.len == 0);
    assert(got.bytes.len == 0 && got.columns.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    // An understated IPC prefix must not allow the codec to expand the
    // whole frame into the result arena before rejecting the mismatch.
    for i in 1..8 { input[buffer + i] = 0; }
    input[buffer] = 1;
    assert(W::reset(ws) && !A::read_batch(input, got, ws));
    assert(ws.error.category == E::Category.Syntax && ws.accounting.peak_components.byte_spool < length);
    assert(got.bytes.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    // Projecting the intact dictionary field must not inflate or inspect
    // the unrelated damaged values, even when the file itself is compressed.
    let only: u32[1] = [0];
    assert(W::reset(ws));
    assert(A::read_batch(input, got, ws, A::Options { projection: only }));
    assert(C::view(got, input, got.columns[1].data) == "redblue");
    C::clear(got);
    for i in 8 { input[buffer + i] = out[buffer + i]; }
    // The same projection still checks every physical range in the header.
    input[msg.origin + at + 7] = 128;
    assert(W::reset(ws));
    assert(!A::read_batch(input, got, ws, A::Options { projection: only }));
    assert(got.columns.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    // A misdirected buffer may be aligned and entirely inside the body,
    // yet point at the bytes belonging to a different field.
    for i in 8 { input[msg.origin + at + i] = 0; }
    assert(W::reset(ws));
    var damaged = A::Statistics {};
    assert(!A::inspect(input, damaged, ws));
    assert(damaged.fields.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    assert(!A::read_batch(input, got, ws, A::Options { projection: only }));
}
fn shared_dictionaries() {
    var data = C::Batch { rows: 1 };
    data.bytes.resize(2048, 97);
    for i in 2 {
        let index = if i == 0 { C::Kind.I8 } else { C::Kind.U8 };
        data.columns.push(C::Column { kind: C::Kind.Dictionary, length: 1, data: C::Buffer { 0, 1 },
            dictionary_id: -3, index_kind: index });
        data.columns.push(C::Column { kind: C::Kind.U8, parent: i * 2, length: 2048, data: C::Buffer { 0, 2048 } });
    }
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_batch(data, "", out, ws, A::Options { compression: A::Compression.LZ4Frame }));
    var input: u8[>..] = [];
    input.append(out);
    var got = C::Batch {};
    assert(W::reset(ws));
    ws.limits.result_bytes = 4 * storage_size(C::Column {}) + 2048;
    assert(A::read_batch(input, got, ws));
    assert(got.columns[1].parent == 0 && got.columns[3].parent == 2 && got.bytes.len == 2048);
    assert(C::view(got, input, got.columns[3].data) == data.bytes);
    C::clear(got);
    let second: u32[1] = [1];
    assert(W::reset(ws));
    assert(A::read_batch(input, got, ws, A::Options { projection: second }));
    assert(got.columns[0].index_kind == C::Kind.U8 && got.columns[1].parent == 0);
    assert(C::view(got, input, got.columns[1].data) == data.bytes);
    // Sharing an ID is a constraint on the schema, even without records.
    data.columns[3].kind = C::Kind.I8;
    assert(W::reset(ws));
    out.resize(0, 0);
    assert(!A::write_schema(data, "", out, ws));
    assert(out.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn dictionary_projection(container: A::Container) {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_batch(data, "", out, ws, A::Options { container: container, compression: A::Compression.Zstd }));
    var input: u8[>..] = [];
    input.append(out);
    let schema, valid = A::message(input, if container == A::Container.File { 8 } else { 0 }, ws);
    let dict, found = A::message(input, schema.extent.offset + schema.extent.metadata, ws);
    let id, present = F::field(dict.header, 0, 8, 8, ws);
    assert(valid && found && present && id != 0 && dict.tag == A::DICTIONARY);
    let body, sized = A::record_body(dict, ws);
    assert(sized);
    let at = body.buffers.start + (body.buffers.count - 1) * 16;
    let buffer = dict.extent.offset + dict.extent.metadata + binary::u64le(body.buffers.data, at) as i64;
    // A projection may skip the body, not introduce a new dictionary ID.
    input[dict.origin + id] = 99;
    let only: u32[1] = [1];
    var got = C::Batch {};
    var reader = A::Reader {};
    assert(W::reset(ws));
    let available, ok = A::read_next(input, reader, got, ws, A::Options { projection: only });
    assert(!available && !ok && reader.index == 0 && reader.dictionaries.len == 0);
    assert(got.columns.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    input[dict.origin + id] = 12;
    // The skipped dictionary must pass the same physical range checks as
    // skipped record fields. A failed read must not commit the new ID.
    let high = dict.origin + at + 7;
    input[high] = 128;
    assert(W::reset(ws));
    let damaged, accepted = A::read_next(input, reader, got, ws, A::Options { projection: only });
    assert(!damaged && !accepted && reader.index == 0 && reader.dictionaries.len == 0);
    assert(got.columns.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    input[high] = 0;
    // An invalid compression prefix in the payload, however, is not read.
    input[buffer] = 254;
    assert(W::reset(ws));
    let retried, success = A::read_next(input, reader, got, ws, A::Options { projection: only });
    assert(retried && success && got.columns[0].kind == C::Kind.FixedList && got.columns[1].parent == 0);
}
fn delayed_dictionary() {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_batch(data, "", out, ws));
    var base: u8[>..] = [];
    base.append(out);
    let schema, valid = A::message(base, 0, ws);
    let dict, found = A::message(base, schema.extent.metadata, ws);
    assert(valid && found && dict.tag == A::DICTIONARY);
    let record = dict.extent.offset + dict.extent.metadata + dict.extent.body;
    let only: u32[1] = [1];
    var got = C::Batch {};
    var missing: u8[>..] = [];
    missing.append(base[..schema.extent.metadata]);
    missing.append(base[record..]);
    assert(W::reset(ws) && !A::read_batch(missing, got, ws, A::Options { projection: only }));
    assert(got.columns.len == 0 && ws.accounting.result_bytes == 0);

    // Insert a zero-row record before the first dictionary. This is legal:
    // no key is referenced until the next record. Change projection between
    // calls, then consume trailing replacements without a spurious record.
    var empty = C::Batch {};
    assert(W::reset(ws) && A::read_schema(base, empty, ws));
    out.resize(0, 0);
    assert(W::reset(ws) && A::write_batch(empty, base, out, ws));
    var wire: u8[>..] = [];
    wire.append(out);
    var stats = A::Statistics {};
    assert(W::reset(ws) && A::inspect(wire, stats, ws));
    var input: u8[>..] = [];
    input.append(base[..schema.extent.metadata]);
    input.append(wire[stats.info.extent.offset..wire.len - 8]);
    input.append(base[dict.extent.offset..base.len - 8]);
    for i in 2 { input.append(base[dict.extent.offset..record]); }
    input.append(A::EOS);
    var reader = A::Reader {};
    assert(W::reset(ws));
    let first, ok = A::read_next(input, reader, got, ws, A::Options { projection: only });
    assert(first && ok && got.rows == 0 && got.columns.len == 2 && reader.dictionaries.len == 0);
    C::clear(got);
    assert(W::reset(ws));
    let second, loaded = A::read_next(input, reader, got, ws);
    assert(second && loaded && got.rows == 3 && C::view(got, input, got.columns[1].data) == "redblue");
    C::clear(got);
    assert(W::reset(ws));
    let extra, ended = A::read_next(input, reader, got, ws);
    assert(!extra && ended && reader.finished && reader.index == 2 && reader.dictionaries.len == 1);
    assert(got.columns.len == 0 && reader.dictionaries[0].extent.offset == input.len - 8 - dict.extent.metadata - dict.extent.body);
}
fn dictionary_deltas() {
    // PyArrow 26.0.1, emit_dictionary_deltas=True: the DictionaryBatch
    // extending dictionary<int8, uint8> ID 0 from [0] to [0, 1].
    var delta: u8[>..] = [];
    delta.append("\xff\xff\xff\xff\xa0\0\0\0\x14\0\0\0\0\0\0\0\x0c\0\x16\0\x06\0\x05\0\x08\0\x0c\0\x0c\0\0\0");
    delta.append("\0\x02\x04\0\x18\0\0\0\x08\0\0\0\0\0\0\0\0\0\x0a\0\x0e\0\0\0\x08\0\x07\0\x0a\0\0\0");
    delta.append("\0\0\0\x01\x10\0\0\0\0\0\x0a\0\x18\0\x0c\0\x04\0\x08\0\x0a\0\0\0\x3c\0\0\0\x10\0\0\0");
    delta.append("\x01\0\0\0\0\0\0\0\0\0\0\0\x02\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0");
    delta.append("\0\0\0\0\0\0\0\0\x01\0\0\0\0\0\0\0\0\0\0\0\x01\0\0\0\x01\0\0\0\0\0\0\0");
    delta.append("\0\0\0\0\0\0\0\0\x01\0\0\0\0\0\0\0");
    var data = C::Batch { rows: 1 };
    data.bytes.push(0);
    data.columns.push(C::Column { kind: C::Kind.Dictionary, length: 1, data: C::Buffer { 0, 1 }, index_kind: C::Kind.I8 });
    data.columns.push(C::Column { kind: C::Kind.U8, parent: 0, length: 1, data: C::Buffer { 0, 1 } });
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(A::write_batch(data, "", out, ws));
    var base: u8[>..] = [];
    base.append(out);
    var stats = A::Statistics {};
    assert(W::reset(ws) && A::inspect(base, stats, ws));
    let record = stats.info.extent;
    let schema, ok = A::message(base, 0, ws);
    assert(ok);
    var input: u8[>..] = [];
    input.append(base[..record.offset]);
    for i in 1..65 {
        delta[delta.len - 8] = i as u8;
        input.append(delta);
    }
    let body = input.len + record.metadata;
    input.append(base[record.offset..]);
    input[body] = 64;
    var got = C::Batch {};
    assert(W::reset(ws) && A::read_batch(input, got, ws));
    let values = C::view(got, input, got.columns[1].data);
    assert(got.columns[1].length == 65 && values.len == 65 && C::view(got, input, got.columns[0].data)[0] == 64);
    for value, i in values { assert(value == i); }
    C::clear(got);
    // A later replacement must not mask an illegal delta without a base.
    var invalid: u8[>..] = [];
    invalid.append(base[..schema.extent.metadata]);
    invalid.append(delta);
    invalid.append(base[schema.extent.metadata..]);
    assert(W::reset(ws) && !A::read_batch(invalid, got, ws));
    assert(got.columns.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn projected_struct_delta() {
    // PyArrow 26.0.1 delta for dictionary<int8, struct<ts: timestamp[ms]>>.
    var delta: u8[>..] = [];
    delta.append("\xff\xff\xff\xff\xc0\0\0\0\x14\0\0\0\0\0\0\0\x0c\0\x16\0\x06\0\x05\0\x08\0\x0c\0\x0c\0\0\0");
    delta.append("\0\x02\x04\0\x18\0\0\0\x08\0\0\0\0\0\0\0\0\0\x0a\0\x0e\0\0\0\x08\0\x07\0\x0a\0\0\0");
    delta.append("\0\0\0\x01\x10\0\0\0\0\0\x0a\0\x18\0\x0c\0\x04\0\x08\0\x0a\0\0\0\x4c\0\0\0\x10\0\0\0");
    delta.append("\x01\0\0\0\0\0\0\0\0\0\0\0\x03\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0");
    delta.append("\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x08\0\0\0\0\0\0\0");
    delta.append("\0\0\0\0\x02\0\0\0\x01\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x01\0\0\0\0\0\0\0");
    delta.append("\0\0\0\0\0\0\0\0\x65\0\0\0\0\0\0\0");
    var data = C::Batch { rows: 1 };
    data.bytes.append("\0\x64\0\0\0\0\0\0\0tsUTC");
    data.columns.push(C::Column { kind: C::Kind.Null, length: 1, null_count: 1 });
    data.columns.push(C::Column { kind: C::Kind.Dictionary, length: 1, data: C::Buffer { 0, 1 }, index_kind: C::Kind.I8 });
    data.columns.push(C::Column { kind: C::Kind.Struct, parent: 1, length: 1 });
    data.columns.push(C::Column { kind: C::Kind.Timestamp, name: C::Buffer { 9, 2 }, parent: 2, length: 1,
        data: C::Buffer { 1, 8 }, timezone: C::Buffer { 11, 3 } });
    data.metadata.push(C::Metadata { 3, C::Buffer { 9, 2 }, C::Buffer { 11, 3 } });
    var ws = W::DecodeWorkspace {};
    var wire: u8[>..<] = [];
    assert(A::write_batch(data, "", wire, ws));
    var base: u8[>..] = [];
    base.append(wire);
    var stats = A::Statistics {};
    assert(W::reset(ws) && A::inspect(base, stats, ws));
    let record = stats.info.extent;
    var input: u8[>..] = [];
    input.append(base[..record.offset]);
    input.append(delta);
    delta[delta.len - 8] = 102;
    input.append(delta);
    let index = input.len + record.metadata;
    input.append(base[record.offset..]);
    input[index] = 2;
    var reader = A::Reader {};
    var got = C::Batch {};
    let second: u32[1] = [1];
    let options = A::Options { projection: second };
    // A resumed poll still checks dictionary limits at each complete
    // message, without committing the prefix or poisoning the retry.
    ws.limits.elements = 1;
    assert(W::reset(ws) && A::poll_stream(input[..record.offset], false, reader, got, ws, options) == A::Poll.NeedInput);
    assert(W::reset(ws) && A::poll_stream(input[..record.offset + delta.len], false, reader, got, ws, options) == A::Poll.Error);
    assert(ws.error.category == E::Category.LimitExceeded && reader.needed == 0 && reader.dictionaries.len == 0);
    ws.limits = M::Limits {};
    assert(W::reset(ws) && A::poll_stream(input[..index], false, reader, got, ws, options) == A::Poll.NeedInput);
    assert(reader.dictionaries.len == 0 && ws.accounting.result_bytes == 0);
    assert(W::reset(ws) && A::poll_stream(input, false, reader, got, ws, options) == A::Poll.Batch);
    let times = got.columns[2];
    assert(times.parent == 1 && times.length == 3 && got.bytes.len == 24);
    assert(binary::u64le(C::view(got, input, times.data), 16) == 102);
    assert(C::view(got, input, times.name) == "ts" && C::view(got, input, times.timezone) == "UTC");
    assert(got.metadata.len == 1 && got.metadata[0].column == 2 && C::view(got, input, got.metadata[0].value) == "UTC");
}
fn writer_rollback() {
    var data = C::Batch {};
    sample(data);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [42];
    var writer = A::Writer { data, "", out, ws };
    assert(A::begin_writer(writer) && A::append_batch(writer, data, ""));
    assert(!A::begin_writer(writer));
    assert(!writer.live && out.len == 1 && out[0] == 42 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    var stale = A::Writer { data, "", out, ws };
    assert(A::begin_writer(stale));
    assert(W::reset(ws));
    out.resize(1, 0);
    out.push(43);
    A::abort_writer(stale);
    assert(out.len == 2 && out[1] == 43 && ws.state == M::State.Ready);
}
fn padded_dictionary(codec: A::Compression) {
    // Equal logical booleans with different padding and an optional all-valid bitmap.
    var data = C::Batch { rows: 1 };
    for i in 2 {
        data.columns.push(C::Column { kind: C::Kind.Dictionary, length: 1, data: C::Buffer { 0, 1, true }, index_kind: C::Kind.I8 });
        data.columns.push(C::Column { kind: C::Kind.Bool, parent: 2 * i, length: 3,
            validity: C::Buffer { 1, i, true }, data: C::Buffer { 2 + i, 4096, true } });
    }
    var source: u8[>..] = [];
    source.append("\x02\x07\xfd\x05");
    source.resize(4099, 17);
    var wire: u8[>..<] = [];
    var ws = W::DecodeWorkspace {};
    assert(A::write_batch(data, source, wire, ws, A::Options { container: A::Container.File, compression: codec }));
    var bytes: u8[>..] = [];
    bytes.append(wire);
    var got = C::Batch {};
    let only: u32[1] = [0];
    assert(W::reset(ws));
    ws.limits.result_bytes = 2 * storage_size(C::Column {});
    assert(A::read_batch(bytes, got, ws, A::Options { projection: only }));
    assert(got.columns[1].validity.length == 0 && C::view(got, bytes, got.columns[1].data) == "\x05");
    source[2] ^= 1;
    assert(W::reset(ws) && !A::write_batch(data, source, wire, ws));
    assert(ws.error.category == E::Category.Syntax);
}
fn sliced_views(codec: A::Compression) {
    var data = C::Batch { rows: 2 };
    var source: u8[>..] = [];
    source.append("\x01\0\0\0x\0\0\0\0\0\0\0\0\0\0\0");
    source.append("\x0d\0\0\0abcd\x01\0\0\0\x02\0\0\0");
    source.append("\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff");
    source.append("\x01--abcdefghijklm");
    source.resize(8192, 42);
    for i in 3 { data.buffers.push(C::Buffer { 49, source.len - 49, true }); }
    data.columns.push(C::Column { kind: C::Kind.Utf8View, length: 2, data: C::Buffer { 0, 32, true }, buffer_count: 3 });
    data.columns.push(C::Column { kind: C::Kind.BinaryView, length: 2, null_count: 1,
        validity: C::Buffer { 48, 1, true }, data: C::Buffer { 16, 32, true }, buffer_count: 3 });
    var wire: u8[>..<] = [];
    var ws = W::DecodeWorkspace {};
    ws.limits.output_bytes = 2048;
    assert(A::write_batch(data, source, wire, ws, A::Options { compression: codec, alignment: 64 }));
    var bytes: u8[>..] = [];
    bytes.append(wire);
    var got = C::Batch {};
    let only: u32[1] = [1];
    assert(W::reset(ws) && A::read_batch(bytes, got, ws, A::Options { projection: only }));
    assert(got.columns[0].buffer_count == 2 && got.buffers[0].length == 0);
    assert(C::view(got, bytes, got.buffers[1]) == "--abcdefghijklm");
    assert(C::view(got, bytes, got.columns[0].validity) == "\x01");
    var joined = C::Batch {};
    assert(W::reset(ws) && C::concat(data, source, data, source, joined, ws));
    for col in joined.columns {
        let values = C::view(joined, "", col.data);
        let at = if col.kind == C::Kind.Utf8View { 16 } else { 0 };
        assert(col.buffer_count == 4 && binary::u32le(values, at + 40) == 3);
        assert(C::view(joined, "", joined.buffers[col.buffer_start + 3]) == "--abcdefghijklm");
    }
    data.rows = 1;
    data.columns.resize(1, C::Column {});
    data.columns[0].length = 1;
    wire.resize(0, 0);
    assert(W::reset(ws) && A::write_batch(data, source, wire, ws, A::Options { compression: codec }));
    bytes.resize(0, 0);
    bytes.append(wire);
    C::clear(got);
    assert(W::reset(ws) && A::read_batch(bytes, got, ws));
    assert(got.buffers.len == 0 && C::view(got, bytes, got.columns[0].data) == source[..16]);
}
fn main() {
    for codec in [A::Compression.None, A::Compression.LZ4Frame, A::Compression.Zstd] {
        padded_dictionary(codec);
        sliced_views(codec);
    }
    for container in [A::Container.Stream, A::Container.File] {
        for codec in [A::Compression.None, A::Compression.LZ4Frame, A::Compression.Zstd] { roundtrip(container, codec); }
        iteration(container);
        schema_without_records(container);
        dictionary_projection(container);
    }
    limits();
    incremental();
    incremental_seek();
    aligned_file_header();
    for codec in [A::Compression.LZ4Frame, A::Compression.Zstd] { damaged_buffer(codec); }
    shared_dictionaries();
    delayed_dictionary();
    dictionary_deltas();
    projected_struct_delta();
    writer_rollback();
    print("Arrow IPC stream and file tests passed");
}
