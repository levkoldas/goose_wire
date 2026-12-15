namespace goose_wire_orc;
import std;
import model;
import workspace;
import error;
import columnar;
import protobuf_wire;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace p = goose_wire_protobuf;
namespace c = goose_wire_columnar;

// Field numbers and enum values: https://github.com/apache/orc-format/blob/main/src/main/proto/orc/proto/orc_proto.proto
let NONE: u8 = 0;
let ZLIB: u8 = 1;
let SNAPPY: u8 = 2;
let LZ4: u8 = 4;
let ZSTD: u8 = 5;
let BOOLEAN: u8 = 0;
let BYTE: u8 = 1;
let SHORT: u8 = 2;
let INT: u8 = 3;
let LONG: u8 = 4;
let FLOAT: u8 = 5;
let DOUBLE: u8 = 6;
let STRING: u8 = 7;
let BINARY: u8 = 8;
let TIMESTAMP: u8 = 9;
let LIST: u8 = 10;
let MAP: u8 = 11;
let STRUCT: u8 = 12;
let UNION: u8 = 13;
let DECIMAL: u8 = 14;
let DATE: u8 = 15;
let VARCHAR: u8 = 16;
let CHAR: u8 = 17;
let INSTANT: u8 = 18;
let GEOMETRY: u8 = 19;
let GEOGRAPHY: u8 = 20;
let PRESENT: u8 = 0;
let DATA: u8 = 1;
let LENGTH: u8 = 2;
let DICTIONARY_DATA: u8 = 3;
let SECONDARY: u8 = 5;
let ROW_INDEX: u8 = 6;
let BLOOM_FILTER: u8 = 7;
let BLOOM_FILTER_UTF8: u8 = 8;
let EPOCH: i64 = 1420070400;
let MAX_INT: i64 = 9223372036854775807;
let MIN_INT: i64 = -9223372036854775807 - 1;

// File metadata and synthetic-root type attributes both have column -1
// in a Batch. Prefix the latter; quote literal keys that would be mistaken
// for either a prefix or a logical-type annotation on a real column.
let ROOT_ATTRIBUTE = "orc.root.";
let RAW_ATTRIBUTE = "orc.raw.";
fn key_prefix(key: const u8[:], prefix: const u8[:]) -> bool {
    return key.len >= prefix.len && key[..prefix.len] == prefix;
}
fn attribute_prefix(id: i64, key: const u8[:]) -> const u8[:] {
    if id == 0 { return ROOT_ATTRIBUTE; }
    if key_prefix(key,RAW_ATTRIBUTE) || (id < 0 && key_prefix(key,ROOT_ATTRIBUTE)) ||
       (id > 0 && (key == "orc.type.kind" || key == "orc.type.crs" || key == "orc.type.algorithm")) {
        return RAW_ATTRIBUTE;
    }
    return "";
}

enum Strings { Auto, Direct, Dictionary }
let ALL_FIELDS: i64[0] = [];
// ORC stores the *name* of the writer's time zone, not its rules. Supply a
// table from the desired tzdb release for non-UTC local timestamps. Offsets
// are seconds east of UTC; transition instants are UNIX seconds in UTC.
struct Transition { at: i64, offset: i32 }
let NO_TRANSITIONS: Transition[0] = [];
struct Zone {
    name: const u8[:], initial: i32, transitions: const Transition[:] = NO_TRANSITIONS
}
let NO_ZONES: Zone[0] = [];
struct Options {
    compression: u8 = 0,
    block_size: i64 = 262144,
    stripe_rows: i64 = 10000,
    indexes: bool = true,
    bloom_filters: bool = false,
    strings: Strings = Strings.Auto,
    rle_v2: bool = true,
    // Read a consecutive stripe range. Projection uses zero-based root fields.
    first_stripe: i64 = 0,
    stripe_count: i64 = -1,
    // Non-negative: seek to this indexed group in the selected stripe.
    row_group: i64 = -1,
    projection: const i64[:] = ALL_FIELDS,
    schema_only: bool = false,
    timestamp_unit: c::TimeUnit = c::TimeUnit.Nanosecond,
    zones: const Zone[:] = NO_ZONES
}
fn bad(ws: w::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, max(0, at) as u64, detail);
}
fn unsupported(ws: w::DecodeWorkspace&, detail: const u8[:]) -> bool {
    return w::fail(ws, e::Category.UnsupportedCapability, 0, detail);
}
fn check_rows(ws: w::DecodeWorkspace&, rows: i64) -> bool {
    return w::admit_extent(ws, 0, rows as u64, min(ws.limits.elements, 0x7FFFFFFF), 0, "ORC column length exceeds limit");
}
fn text_type(k: u8) -> bool { k == STRING || k == CHAR || k == VARCHAR }
fn binary_type(k: u8) -> bool { k == BINARY || k == GEOMETRY || k == GEOGRAPHY }
fn clock_type(k: u8) -> bool { k == TIMESTAMP || k == INSTANT }
fn list_type(k: u8) -> bool { k == LIST || k == MAP }
fn integer_type(k: u8) -> bool { (k >= SHORT && k <= LONG) || k == DATE }
fn need_data(k: u8) -> bool { k != STRUCT && !list_type(k) }
fn need_lengths(k: u8) -> bool { text_type(k) || binary_type(k) || list_type(k) }
fn need_secondary(k: u8) -> bool { clock_type(k) || k == DECIMAL }
fn uses_rle(k: u8) -> bool { need_lengths(k) || integer_type(k) || need_secondary(k) }
fn char_width(bytes: const u8[:], width: i64, row: i64, ws: w::DecodeWorkspace&) -> bool {
    if bytes.len <= width { return true; }
    var chars = 0;
    for b, pos in bytes {
        if (pos & 255) == 0 && !w::work(ws,min(256,bytes.len-pos) as u64,pos as u64) { return false; }
        if (b & 192) != 128 {
            chars++;
            if chars > width { return bad(ws,row,"ORC character length exceeded"); }
        }
    }
    return true;
}
fn chunk_copy<A>(out: A&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    var at = 0;
    while at < bytes.len {
        let n = min(bytes.len - at, 256);
        out.append(bytes[at..at + n]);
        if !w::cancellation_probe(ws, n as u64, at as u64) { return false; }
        at += n;
    }
    return true;
}
fn scratch(out: u8[>..<]&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    return w::admit_native_bytes(ws, out.len as u64, bytes.len as u64, 0) &&
           w::reserve(ws, bytes.len as u64, 0) && w::work(ws, bytes.len as u64, 0) && chunk_copy(out, bytes, ws);
}
fn emit(out: u8[>..<]&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    return w::admit_native_bytes(ws, out.len as u64, bytes.len as u64, 0) &&
           w::admit_output(ws, bytes.len as u64, out.len as u64) && chunk_copy(out, bytes, ws);
}
fn number(out: u8[>..<]&, id: u32, bits: u64, ws: w::DecodeWorkspace&) -> bool {
    return p::write_field(out, id, p::VARINT, bits, ws);
}
fn message(out: u8[>..<]&, id: u32, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    return p::write_bytes(out, id, bytes, ws);
}
fn checked_sum(a: i64, b: i64) -> i64, bool {
    if (b > 0 && a > MAX_INT - b) || (b < 0 && a < MIN_INT - b) { return 0, false; }
    return a + b, true;
}
fn difference(a: i64, b: i64) -> i64, bool {
    if (b > 0 && a < MIN_INT + b) || (b < 0 && a > MAX_INT + b) { return 0, false; }
    return a - b, true;
}
