import std;
import binary;
import columnar;
import workspace;
import error;
import model;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

fn populate(batch: c::Batch&) {
    batch.rows = 3;
    batch.columns.push(c::Column { kind: c::Kind.Bool, length: 3, null_count: 1,
        validity: c::Buffer { 0, 1, true }, data: c::Buffer { 1, 1, true } });
    batch.columns.push(c::Column { kind: c::Kind.List, length: 3, offsets: c::Buffer { 2, 16, true } });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 1, length: 3, data: c::Buffer { 18, 3, true } });
    batch.columns.push(c::Column { kind: c::Kind.Utf8, length: 3,
        offsets: c::Buffer { 2, 16, true }, data: c::Buffer { 18, 3, true } });
    batch.columns.push(c::Column { kind: c::Kind.Dictionary, length: 3, data: c::Buffer { 21, 3, true }, index_kind: c::Kind.U8 });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 4, length: 2, data: c::Buffer { 18, 2, true } });
    batch.columns.push(c::Column { kind: c::Kind.FixedBinary, length: 3, null_count: 1, validity: c::Buffer { 0, 1, true } });
}
fn union_tags() {
    var ws = w::DecodeWorkspace { format: goose_wire_model::Format.ORC };
    var a = c::Batch { rows: 1 };
    a.columns.push(c::Column { kind: c::Kind.SparseUnion, length: 1, data: c::Buffer { 0, 1, true } });
    for i in 256 {
        a.columns.push(c::Column { kind: c::Kind.I8, parent: 0, length: 1, data: c::Buffer { 1, 1, true } });
    }
    var joined = c::Batch {};
    assert(c::concat(a, "\xffa", a, "\x80b", joined, ws));
    assert(c::view(joined, "", joined.columns[0].data) == "\xff\x80");
    assert(c::view(joined, "", joined.columns[256].data) == "ab");
    assert(w::reset(ws));
    ws.format = goose_wire_model::Format.ArrowIPC;
    assert(!c::validate(a, "\xffa", ws) && ws.error.category == e::Category.InvalidLength);
}
fn bitmap_boundaries() {
    let bytes = "\xC3\x57\xFF";
    for left in 18 {
        for right in 18 {
            var ws = w::DecodeWorkspace {};
            var dst = c::Batch {};
            let data, ok = c::join_bits(dst, bytes, left, bytes, right, ws);
            assert(ok && data.length == c::bitmap_bytes(left + right));
            let joined = c::view(dst, "", data);
            for i in joined.len * 8 {
                let expected = i < left + right && c::bit(bytes, if i < left { i } else { i - left });
                assert(c::bit(joined, i) == expected);
            }
        }
    }
}
fn view_layouts() {
    var ws = w::DecodeWorkspace { format: goose_wire_model::Format.ArrowIPC };
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column { kind: c::Kind.ListView, length: 1, null_count: 1,
        validity: c::Buffer { 0, 1, true }, offsets: c::Buffer { 1, 4, true }, data: c::Buffer { 5, 4, true } });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 0, length: 1, data: c::Buffer { 0, 1, true } });
    assert(c::validate(batch, "\0\0\0\0\0\x01\0\0\0", ws));
    assert(!c::validate(batch, "\0\x01\0\0\0\x01\0\0\0", ws) && ws.error.category == e::Category.InvalidLength);
    batch.columns.resize(1, c::Column {});
    for kind in [c::Kind.BinaryView, c::Kind.Utf8View] {
        batch.columns[0] = c::Column { kind: kind, length: 1, data: c::Buffer { 0, 16, true } };
        assert(w::reset(ws) && c::validate(batch, "\x03\0\0\0abc\0\0\0\0\0\0\0\0\0", ws));
        assert(!c::validate(batch, "\x03\0\0\0abc\0\0\0\0\0\0\0\0x", ws) && ws.error.category == e::Category.InvalidLength);
    }
    batch.rows = 3;
    batch.columns[0] = c::Column { kind: c::Kind.DenseUnion, length: 3,
        data: c::Buffer { 0, 3, true }, offsets: c::Buffer { 3, 12, true } };
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 0, length: 2, data: c::Buffer { 0, 2, true } });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 0, length: 1, data: c::Buffer { 0, 1, true } });
    assert(w::reset(ws) && c::validate(batch, "\0\x01\0\x01\0\0\0\0\0\0\0\x01\0\0\0", ws));
    assert(!c::validate(batch, "\0\x01\0\x01\0\0\0\0\0\0\0\0\0\0\0", ws) && ws.error.category == e::Category.InvalidLength);
}
fn logical_values() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column {});
    for unit in [c::TimeUnit.Second, c::TimeUnit.Millisecond, c::TimeUnit.Microsecond, c::TimeUnit.Nanosecond] {
        let day = match unit { Second => 86400, Millisecond => 86400000, Microsecond => 86400000000, Nanosecond => 86400000000000 };
        let kind = if day <= 86400000 { c::Kind.Time32 } else { c::Kind.Time64 };
        batch.columns[0] = c::Column { kind: kind, length: 1, unit: unit, data: c::Buffer { 0, c::fixed_width(kind), true } };
        for value in [day - 1, day, -1] {
            var bytes: u8[>..] = [];
            binary::write_i64le(bytes, value);
            assert(w::reset(ws) && c::validate(batch, bytes, ws) == (value == day - 1));
        }
    }
    batch.columns[0] = c::Column { kind: c::Kind.Date64, length: 1, data: c::Buffer { 0, 8, true } };
    for value in [-86400000, 0, 1] {
        var bytes: u8[>..] = [];
        binary::write_i64le(bytes, value);
        assert(w::reset(ws) && c::validate(batch, bytes, ws) == (value != 1));
    }
    for kind in [c::Kind.Decimal32, c::Kind.Decimal64, c::Kind.Decimal128, c::Kind.Decimal256] {
        let width = c::fixed_width(kind);
        batch.columns[0] = c::Column { kind: kind, length: 1, precision: 2, data: c::Buffer { 0, width, true } };
        for value in [-100, -99, 99, 100] {
            var bytes: u8[32] = [0; 32];
            if value < 0 { bytes = [255; 32]; }
            bytes[0] = value as! u8;
            assert(w::reset(ws) && c::validate(batch, bytes, ws) == (value == -99 || value == 99));
        }
    }
    // 10^76 in little-endian 256-bit storage; the adjacent value still fits.
    var limit: u8[>..<] = "\0\0\0\0\0\0\0\0\0\x10\x95\x71\xf1\xa5\x75\x77\x79\x29\x65\xe8\xab\xb4\x64\x07\xb5\x15\x99\x11\xa7\xcc\x1b\x16";
    batch.columns[0].precision = 76;
    assert(w::reset(ws) && !c::validate(batch, limit, ws) && ws.error.category == e::Category.InvalidLength);
    for i in 9 { limit[i] = 255; }
    limit[9]--;
    assert(w::reset(ws) && c::validate(batch, limit, ws));
    batch.columns[0].null_count = 1;
    batch.columns[0].validity = c::Buffer { 0, 1, true };
    limit[0] = 0; limit[31] = 127;
    assert(c::validate(batch, limit, ws));
}
fn list_overflow() {
    var ws = w::DecodeWorkspace {};
    ws.limits.elements = 0x7FFFFFFFFFFFFFFF;
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column { kind: c::Kind.LargeList, length: 1, offsets: c::Buffer { 0, 16, true } });
    batch.columns.push(c::Column { kind: c::Kind.Null, parent: 0, length: 0x4000000000000000, null_count: 0x4000000000000000 });
    let source = "\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x40";
    var result = c::Batch {};
    assert(c::validate(batch, source, ws));
    assert(!c::concat(batch, source, batch, source, result, ws));
    assert(ws.error.category == e::Category.InvalidLength && result.rows == 0 && ws.accounting.result_bytes == 0);
}
fn dictionary_codes() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column { kind: c::Kind.Dictionary, length: 1, data: c::Buffer { 0, 1, true },
        sorted: true, index_kind: c::Kind.I8 });
    batch.columns.push(c::Column { kind: c::Kind.Struct, parent: 0, length: 128 });
    batch.columns.push(c::Column { kind: c::Kind.U8, parent: 1, length: 128, data: c::Buffer { 1, 128, true } });
    var values: u8[129] = [0; 129];
    values[0] = 127;
    for i in 128 { values[i + 1] = i as u8; }
    var result = c::Batch {};
    ws.limits.result_bytes = 3 * storage_size(c::Column {}) + 130;
    assert(c::concat(batch, values, batch, values, result, ws));
    assert(result.rows == 2 && result.columns[1].length == 128 && result.columns[2].length == 128);
    assert(c::view(result, "", result.columns[0].data) == "\x7f\x7f");
    values[128] = 128;
    assert(c::view(result, "", result.columns[2].data)[127] == 127);
    c::clear(result);
    assert(w::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    batch.columns[1].length = 2;
    batch.columns[2].length = 2;
    batch.columns[2].data.length = 2;
    assert(!c::concat(batch, "\x01cd", batch, "\x00ab", result, ws));
    assert(ws.error.category == e::Category.InvalidLength && result.rows == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    batch.columns[0].sorted = false;
    assert(c::concat(batch, "\x01cd", batch, "\x00ab", result, ws));
    assert(c::view(result, "", result.columns[0].data) == "\x01\x02");
    assert(c::view(result, "", result.columns[2].data) == "cdab");
}
fn sliced_lists() {
    // PyArrow slice(1, 3) of [[false], [true, null], [], [false], [true]].
    for k in [c::Kind.List, c::Kind.LargeList, c::Kind.ListView, c::Kind.LargeListView] {
        let large = k == c::Kind.LargeList || k == c::Kind.LargeListView;
        let views = k == c::Kind.ListView || k == c::Kind.LargeListView;
        let width = if large { 8 } else { 4 };
        var batch = c::Batch { rows: 3 };
        var source: u8[>..] = [];
        for value in [1, 3, 3, 4, 2, 0, 1] {
            if large { binary::write_i64le(source, value); }
            else { binary::write_i32le(source, value as i32); }
        }
        batch.columns.push(c::Column { kind: k, length: 3, offsets: c::Buffer { 0, (if views { 3 } else { 4 }) * width, true },
            data: c::Buffer { 4 * width, 3 * width, true } });
        batch.columns.push(c::Column { kind: c::Kind.Struct, parent: 0, length: 5 });
        batch.columns.push(c::Column { kind: c::Kind.Bool, parent: 1, length: 5, null_count: 1,
            validity: c::Buffer { source.len, 1, true }, data: c::Buffer { source.len + 1, 1, true } });
        batch.columns.push(c::Column { kind: c::Kind.I8, parent: 1, length: 5, data: c::Buffer { source.len + 2, 5, true } });
        source.append("\x1b\x12xabcy");
        var joined = c::Batch {};
        var ws = w::DecodeWorkspace {};
        assert(c::concat(batch, source, batch, source, joined, ws));
        assert(ws.accounting.scratch_bytes == 0 && joined.columns[1].length == 6);
        let offsets = c::view(joined, "", joined.columns[0].offsets);
        if views {
            for n, i in [0, 0, 2, 3, 0, 5] { assert(c::offset_at(offsets, i, large) == n); }
        } else {
            for n, i in [0, 2, 2, 3, 5, 5, 6] { assert(c::offset_at(offsets, i, large) == n); }
        }
        assert(c::view(joined, "", joined.columns[2].validity) == "\x2d");
        assert(c::view(joined, "", joined.columns[2].data) == "\x09");
        assert(c::view(joined, "", joined.columns[3].data) == "abcabc");
    }
}
fn sliced_runs() {
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column { kind: c::Kind.List, length: 1, offsets: c::Buffer { 0, 8, true } });
    batch.columns.push(c::Column { kind: c::Kind.RunEndEncoded, parent: 0, length: 10 });
    batch.columns.push(c::Column { kind: c::Kind.I16, parent: 1, length: 4, data: c::Buffer { 8, 8, true } });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 1, length: 4, data: c::Buffer { 16, 4, true } });
    let a = "\x03\0\0\0\x07\0\0\0\x02\0\x05\0\x08\0\x0a\0abcd";
    let b = "\x04\0\0\0\x04\0\0\0\x02\0\x05\0\x08\0\x0a\0efgh";
    var joined = c::Batch {};
    var ws = w::DecodeWorkspace {};
    assert(c::concat(batch, b, batch, a, joined, ws));
    assert(joined.columns[1].length == 4 && c::view(joined, "", joined.columns[2].data) == "\x02\0\x04\0");
    assert(c::view(joined, "", joined.columns[3].data) == "bc");
}
fn main() {
    sliced_lists();
    sliced_runs();
    dictionary_codes();
    list_overflow();
    view_layouts();
    logical_values();
    bitmap_boundaries();
    union_tags();
    let source = "\x05\x03\x00\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x03\x00\x00\x00abc\x00\x01\x00";
    var a = c::Batch {};
    var b = c::Batch {};
    var result = c::Batch {};
    var ws = w::DecodeWorkspace {};
    populate(a);
    populate(b);
    assert(c::concat(a, source, b, source, result, ws));
    assert(result.rows == 6 && result.columns[0].null_count == 2 && ws.accounting.scratch_bytes == 0);
    assert(c::view(result, "", result.columns[0].validity) == "\x2D");
    assert(c::view(result, "", result.columns[0].data) == "\x1B");
    assert(c::view(result, "", result.columns[2].data) == "abcabc");
    assert(c::view(result, "", result.columns[3].data) == "abcabc");
    assert(c::view(result, "", result.columns[4].data) == "\x00\x01\x00\x00\x01\x00");
    assert(result.columns[5].length == 2 && c::view(result, "", result.columns[5].data) == "ab");
    assert(result.columns[6].length == 6 && result.columns[6].data.length == 0);
    assert(c::view(result, "", result.columns[6].validity) == "\x2D");
    let offsets = c::view(result, "", result.columns[1].offsets);
    for n, i in [0, 1, 1, 3, 4, 4, 6] { assert(c::offset_at(offsets, i, false) == n); }
    assert(!c::validate(a, source[..23], ws) && ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws));
    a.columns[6].width = -1;
    assert(!c::validate(a, source, ws) && ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws));
    a.columns[6].width = 0;
    a.columns[5].parent = 1;
    assert(!c::validate(a, source, ws) && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    a.columns[5].parent = 4;
    a.columns[4].data.offset = 18;
    assert(!c::validate(a, source, ws) && ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws));
    a.columns[4].data.offset = 21;
    ws.limits.result_bytes = 10;
    var empty = c::Batch {};
    assert(!c::concat(a, source, b, source, empty, ws));
    assert(ws.error.category == e::Category.LimitExceeded && empty.bytes.len == 0 && empty.columns.len == 0 && empty.rows == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var bad = c::Batch { rows: 1 };
    bad.columns.push(c::Column { kind: c::Kind.Utf8, length: 1, offsets: c::Buffer { 0, 8, true }, data: c::Buffer { 8, 1, true } });
    assert(!c::validate(bad, "\x00\x00\x00\x00\x01\x00\x00\x00\xC3", ws) && ws.error.category == e::Category.InvalidText);
    assert(w::reset(ws));
    bad.columns[0].data = c::Buffer { 0x7FFFFFFFFFFFFFFF, 5 };
    assert(!c::validate(bad, source, ws) && ws.error.category == e::Category.InvalidLength);
    print("columnar layout validation, dictionary and nested batch concatenation passed");
}
