namespace goose_wire_snappy_lz;
import std;
import binary;
import model;
import workspace;
import error;

// Shared Snappy/LZ4 primitives. The container owns the operation, including
// external I/O accounting. The appended suffix lives until its scratch mark
// is restored. Never use the caller's pre-existing suffix as LZ history.
fn run<C, F>(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, config: C) -> bool {
    if ws.state != goose_wire_model::State.Active {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "compression requires an active workspace");
    }
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    // Prepay input traversal (including match search); expansion, hashing,
    // table initialization and writing the output are charged separately.
    if goose_wire_workspace::work(ws, input.len as u64, 0) && F(input, out, ws, config) &&
       goose_wire_workspace::cancellation_probe(ws, 1, input.len as u64) { return true; }
    out.resize(start, 0);
    goose_wire_workspace::restore(ws, saved);
    return false;
}
fn truncated(ws: goose_wire_workspace::DecodeWorkspace&, end: i64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, end as u64, "truncated compressed input");
}
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, detail);
}
fn space(ws: goose_wire_workspace::DecodeWorkspace&, size: i64, count: i64, at: i64) -> bool {
    return goose_wire_workspace::admit_native_bytes(ws, size as u64, count as u64, at as u64) &&
        goose_wire_workspace::work(ws, count as u64, at as u64) &&
        goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, count as u64, at as u64);
}
fn literal(data: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    if data.len == 0 { return true; }
    if !space(ws, out.len, data.len, at) { return false; }
    var i = 0;
    while i < data.len {
        let n = min(256, data.len - i);
        out.append(data[i..i + n]);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, (at + i) as u64) { return false; }
        i += n;
    }
    return true;
}
// Forward copies deliberately read newly produced bytes for overlapping runs.
// A dictionary can supply only the part of a match preceding this history.
fn expand(out: u8[>..<]&, floor: i64, distance: i64, length: i64, ws: goose_wire_workspace::DecodeWorkspace&,
          at: i64, dictionary: const u8[:] = "") -> bool {
    let before = distance - (out.len - floor);
    if distance == 0 || before > dictionary.len { return invalid(ws, at, "invalid LZ copy distance"); }
    if !space(ws, out.len, length, at) { return false; }
    var left = length;
    while left > 0 {
        let n = min(256, left);
        let missing = distance - (out.len - floor);
        let external = min(n, max(0, missing));
        if external > 0 {
            let pos = dictionary.len - missing;
            out.append(dictionary[pos..pos + external]);
        }
        if distance == 1 && external < n {
            let value = out[out.len - 1];
            out.resize(out.len + n - external, value);
        } else {
            for i in n - external { let value = out[out.len - distance]; out.push(value); }
        }
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at as u64) { return false; }
        left -= n;
    }
    return true;
}
fn stored(input: const u8[:], out: u8[>..<]&, start: i64, ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    let count = out.len - start;
    if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool,
        count as u64, at as u64) { return false; }
    out.resize(start, 0);
    return literal(input, out, ws, at);
}
fn patch32(out: u8[>..<]&, at: i64, value: u32) {
    for i in 4 { out[at + i] = (value >> (8 * i)) as! u8; }
}

// Direct-mapped multiplicative hash with an accelerating probe stride, as in
// https://github.com/lz4/lz4/blob/dev/lib/lz4.c (LZ4_compress_generic_validated)
// and https://github.com/google/snappy/blob/main/snappy.cc (CompressFragment).
// One candidate per probe bounds collision work. A power-of-two suffix of the
// workspace's reusable index buffer tops out at 16 KiB (LZ4_MEMORY_USAGE=14).
// Old entries need no clearing between chunks: a candidate is always checked
// against this block's history and exact four-byte prefix before extension.
struct Table { base: i64, shift: u32 = 32 }
fn init(table: Table&, length: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var slots = 1;
    while slots < min(length, 4096) { slots *= 2; table.shift--; }
    if !goose_wire_workspace::admit_extent(ws, table.base as u64, slots as u64, 0x1FFFFFFFFFFFFFFF, 0,
        "LZ hash index exceeds native extent") || !goose_wire_workspace::reserve_array(ws, slots as u64, 4, 0) ||
       !goose_wire_workspace::work(ws, slots as u64, 0) { return false; }
    while slots > 0 {
        let count = min(256, slots);
        ws.indices.resize(ws.indices.len + count, 0);
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, 0) { return false; }
        slots -= count;
    }
    return true;
}
fn release(table: Table, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes = (ws.indices.len - table.base) as u64 * 4;
    ws.indices.resize(table.base, 0);
    return goose_wire_workspace::release_scratch(ws, bytes, 0);
}
struct Match { start: i64, end: i64, distance: i64 }
fn find(input: const u8[:], anchor: i64, last: i64, limit: i64, table: Table,
        ws: goose_wire_workspace::DecodeWorkspace&, base: i64) -> Match, bool {
    let none = Match { input.len, input.len, 0 };
    // At position zero there is no history. Tiny independent blocks need
    // neither a hash probe nor an initialized table.
    if last <= 0 { return none, true; }
    var pos = anchor;
    var skip = 64;
    var probes: u64 = 0;
    while pos <= last {
        let word = binary::u32le(input, pos);
        let slot = table.base + ((word * 0x9E3779B1) >> table.shift);
        let delta = ((pos as! u32) - ws.indices[slot]) as i64;
        ws.indices[slot] = pos as! u32;
        probes++;
        if probes == 256 {
            if !goose_wire_workspace::cancellation_probe(ws, probes, (base + pos) as u64) { return none, false; }
            probes = 0;
        }
        if delta > 0 && delta <= min(pos, 65535) && binary::u32le(input, pos - delta) == word {
            var end = pos + 4;
            while end < limit {
                let stop = end + min(256, limit - end);
                let begin = end;
                while stop - end >= 8 && binary::u64le(input, end) == binary::u64le(input, end - delta) { end += 8; }
                while end < stop && input[end] == input[end - delta] { end++; }
                if !goose_wire_workspace::cancellation_probe(ws, (end - begin) as u64, (base + begin) as u64) { return none, false; }
                if end != stop { break; }
            }
            return Match { pos, end, delta }, true;
        }
        pos += min(last - pos + 1, skip >> 6);
        if skip < 2048 { skip++; }
    }
    return none, true;
}
