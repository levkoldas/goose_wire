namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import tape;
import error;
import number;
import unicode;
import ion_types;
import ion_numbers;
import ion_time;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;
namespace n = goose_wire_number;
namespace u = goose_wire_unicode;

struct Layout { sid: u64 = 0, after: i64 = 0, field: bool = false }
struct Binding { index: u32, start: u64, size: u64 }
struct Shared { start: u64, size: u64, version: u64, count: u64, base: u64, source: i64 = -1 }
root struct Plan {
    layout: Layout[>..<] = [], names: Binding[>..<] = [], shared: Shared[>..<] = [],
    base: u64 = 9
}
struct Writer {
    doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, out: u8[>..<]&, plan: Plan&,
    first: u32, stop: u32, native: bool, bin: bool, imports: const SharedTable[:], at: u64 = 0
}
fn unsupported(x: Writer&, detail: const u8[:]) -> bool {
    return w::fail(x.ws, e::Category.UnsupportedCapability, x.at, detail);
}
fn admit(x: Writer&, count: u64) -> bool {
    return w::admit_native_bytes(x.ws, x.out.len as u64, count, x.at) &&
        w::admit_output(x.ws, count, x.at) && w::reserve_result(x.ws, count, x.at);
}
fn put(x: Writer&, c: u8) -> bool {
    if !admit(x, 1) { return false; }
    x.out.push(c); return true;
}
fn emit(x: Writer&, data: const u8[:]) -> bool {
    if !admit(x, data.len as u64) { return false; }
    var i = 0;
    while i < data.len {
        let end = i + min(256, data.len - i);
        if x.bin {
            for j in i..end { x.out.push(data[data.len - 1 - j]); }
        } else { x.out.append(data[i..end]); }
        if !w::cancellation_probe(x.ws, (end - i) as u64, x.at) { return false; }
        i = end;
    }
    return true;
}
fn variant(kind: u8) -> bool { kind >= m::VARIANT_UNIT && kind <= m::VARIANT_STRUCT }
fn tag(kind: u8) -> bool { kind == m::TAG || variant(kind) && kind != m::VARIANT_UNIT }
// These unary tokens add no Ion container of their own. Annotations
// separated only by such wrappers belong to the same Ion value.
fn wraps_value(kind: u8) -> bool {
    kind == m::TAG || kind == m::VARIANT_NEWTYPE || kind == m::NEWTYPE || kind == m::SOME
}
fn symbolic(x: Writer&, item: m::Token) -> bool {
    return x.native && (item.kind == m::TEXT && item.flags == 7 || item.kind == m::TAG ||
        item.kind == m::EXTENSION && (item.flags == UNKNOWN || item.flags == IMPORTED));
}
fn code(x: Writer&, token: m::Token) -> u8 {
    let kind = token.kind;
    if kind == m::BOOL { return 1; }
    if kind >= m::I8 && kind <= m::U128 { return if kind <= m::I128 && token.b >> 63 != 0 { 3 } else { 2 }; }
    if kind == m::F16 || kind == m::F32 || kind == m::F64 { return 4; }
    if kind == m::DECIMAL { return 5; }
    if kind == m::VARIANT_UNIT || symbolic(x, token) { return 7; }
    if kind == m::TEXT || kind == m::CHAR { return 8; }
    if kind == m::BYTES { return if x.native && token.flags == 9 { 9 } else { 10 }; }
    if m::associative(kind) { return 13; }
    if kind == m::SEQUENCE && x.native && token.flags == DATAGRAM { return DATAGRAM; }
    if kind == m::SEQUENCE || kind == m::TUPLE || kind == m::TUPLE_STRUCT || kind == m::VARIANT_TUPLE {
        return if x.native && token.flags == 12 { 12 } else { 11 };
    }
    if x.native && (kind == m::NULL || kind == m::EXTENSION) { return token.flags; }
    return 0;
}
fn name_binding(x: Writer&, index: u32) -> Binding, bool {
    let token = x.doc.tokens[index];
    if variant(token.kind) {
        let ann, ok = t::annotation(t::ValueRef { x.doc, x.doc.epoch, index }, x.ws);
        if !ok { return Binding { index, 0, 0 }, unsupported(x, "Ion variants require a variant name"); }
        return Binding { index, ann.variant_offset, ann.variant_length }, true;
    }
    if token.a > x.doc.bytes.len as u64 || token.b > x.doc.bytes.len as u64 - token.a {
        return Binding { index, 0, 0 }, w::fail(x.ws, e::Category.InvalidLength, x.at, "Ion symbol span out of range");
    }
    return Binding { index, token.a, token.b }, true;
}
fn bound_name(x: Writer&, b: Binding) -> const u8[:] {
    return x.doc.bytes[(b.start as i64)..((b.start + b.size) as i64)];
}
fn compare_names(x: Writer&, left: const u8[:], right: const u8[:]) -> i64, bool {
    if !w::key_work(x.ws, 1, x.at) { return 0, false; }
    for i in min(left.len, right.len) {
        if !w::key_work(x.ws, 1, x.at) { return 0, false; }
        if left[i] != right[i] { return left[i] as i64 - right[i], true; }
    }
    return left.len - right.len, true;
}
fn shared_name(x: Writer&, table: Shared) -> const u8[:] {
    if table.source >= 0 { return x.imports[table.source].name; }
    return x.doc.bytes[(table.start as i64)..((table.start + table.size) as i64)];
}
fn explicit_imports(x: Writer&) -> bool {
    for table, i in x.imports {
        if !w::key_work(x.ws, 1, x.at) { return false; }
        if table.name.len == 0 || table.name == "$ion" || table.version == 0 {
            return w::fail(x.ws, e::Category.Syntax, x.at, "invalid shared symbol table identity");
        }
        if !w::admit_extent(x.ws, 0, table.name.len as u64, x.ws.limits.string_bytes, x.at, "table name limit exceeded") ||
           !u::validate_text(table.name, x.ws, x.at) { return false; }
        if table.symbols.len == 0 { continue; }
        let entry = Shared { 0, table.name.len as u64, table.version, table.symbols.len as u64, 0, i };
        if !w::reserve(x.ws, storage_size(entry), x.at) { return false; }
        x.plan.shared.push(entry);
    }
    return true;
}
fn import_symbol(x: Writer&, b: Binding) -> bool {
    if b.size <= 16 { return unsupported(x, "missing shared symbol identity"); }
    if !w::admit_extent(x.ws, 0, b.size - 16, x.ws.limits.string_bytes, x.at, "table name limit exceeded") { return false; }
    let raw = bound_name(x, b);
    let version = binary::u64be(raw, 0);
    let position = binary::u64be(raw, 8);
    if version == 0 || position == 0 || !u::validate_text(raw[16..], x.ws, x.at) { return unsupported(x, "invalid shared symbol identity"); }
    var selected = -1;
    for table, i in x.plan.shared {
        if !w::key_work(x.ws, 1, x.at) { return false; }
        if table.version != version || table.size != b.size - 16 { continue; }
        let order, ok = compare_names(x, raw[16..], shared_name(x, table));
        if !ok { return false; }
        if order == 0 { selected = i; break; }
    }
    if selected == -1 {
        let shared = Shared { b.start + 16, b.size - 16, version, position, 0 };
        if !w::reserve(x.ws, storage_size(shared), x.at) { return false; }
        selected = x.plan.shared.len; x.plan.shared.push(shared);
    } else { x.plan.shared[selected].count = max(x.plan.shared[selected].count, position); }
    x.plan.layout[b.index - x.first].sid = selected as u64;
    return true;
}
// Bottom-up merge over names only. Memory O(symbol occurrences), deterministic
// O(S log S) comparisons including on an adversarial no-entropy host. Resolve
// identical spellings to one SID. See https://www.nist.gov/dads/HTML/mergesort.html
fn order_names(x: Writer&) -> bool {
    let count = x.plan.names.len;
    if count < 2 { return true; }
    let size = storage_size(Binding { 0, 0, 0 });
    if !w::reserve_array(x.ws, count as u64, size, x.at) { return false; }
    var tmp: Binding[>..<] = [];
    var width = 1;
    while width < count {
        var base = 0;
        while base < count {
            let middle = min(base + width, count);
            let end = min(middle + width, count);
            var left = base; var right = middle;
            while left < middle || right < end {
                if !w::work(x.ws, 1, x.at) { return false; }
                var before = right == end;
                if left < middle && right < end {
                    let cmp, ok = compare_names(x, bound_name(x, x.plan.names[left]), bound_name(x, x.plan.names[right]));
                    if !ok { return false; }
                    before = cmp <= 0;
                }
                if before { tmp.push(x.plan.names[left]); left++; }
                else { tmp.push(x.plan.names[right]); right++; }
            }
            base = end;
        }
        for b, i in tmp { if !w::work(x.ws, 1, x.at) { return false; } x.plan.names[i] = b; }
        tmp.resize(0, Binding { 0, 0, 0 }); width *= 2;
    }
    return w::release_scratch(x.ws, count as u64 * size, x.at);
}
// Find each imported spelling in the sorted occurrence list, not the reverse:
// a shared table may be sparse or contain duplicates. First match wins.
fn assign_import(x: Writer&, table: Shared) -> bool {
    for entry, j in x.imports[table.source].symbols {
        if !w::key_work(x.ws, 1, x.at) { return false; }
        if !entry.known { continue; }
        var low = 0;
        var high = x.plan.names.len;
        while low < high {
            let mid = low + (high-low)/2;
            let cmp, ok = compare_names(x, bound_name(x, x.plan.names[mid]), entry.text);
            if !ok { return false; }
            if cmp < 0 { low = mid + 1; } else { high = mid; }
        }
        while low < x.plan.names.len {
            let b = x.plan.names[low];
            if x.plan.layout[b.index-x.first].sid != 0 { break; }
            let cmp, ok = compare_names(x, bound_name(x, b), entry.text);
            if !ok { return false; }
            if cmp != 0 { break; }
            x.plan.layout[b.index-x.first].sid = table.base + j as u64 + 1;
            low++;
        }
    }
    return true;
}
fn assign_ids(x: Writer&) -> bool {
    for table, i in x.plan.shared {
        if !w::work(x.ws, 1, x.at) || !w::admit_extent(x.ws, x.plan.base, table.count, 0xFFFFFFFFFFFFFFFF,
            x.at, "Ion shared symbol ID overflow") { return false; }
        x.plan.shared[i].base = x.plan.base; x.plan.base += table.count;
    }
    if x.plan.shared.len > 0 {
        for i in x.first..x.stop {
            if !w::work(x.ws, 1, x.at) { return false; }
            let token = x.doc.tokens[i];
            if token.flags == IMPORTED && symbolic(x, token) {
                let table = x.plan.shared[x.plan.layout[i-x.first].sid as i64];
                x.plan.layout[i-x.first].sid = table.base + binary::u64be(span(x.doc, token), 8);
            }
        }
    }
    if !order_names(x) { return false; }
    for table in x.plan.shared {
        if !w::work(x.ws, 1, x.at) || table.source >= 0 && !assign_import(x, table) { return false; }
    }
    if !x.bin { return true; }
    var unique = 0;
    for i in x.plan.names.len {
        let b = x.plan.names[i];
        if !w::work(x.ws, 1, x.at) { return false; }
        if x.plan.layout[b.index-x.first].sid != 0 { continue; }
        var same = false;
        if unique != 0 {
            let cmp, ok = compare_names(x, bound_name(x, b), bound_name(x, x.plan.names[unique-1]));
            if !ok { return false; }
            same = cmp == 0;
        }
        if !same { x.plan.names[unique] = b; unique++; }
        if !w::admit_extent(x.ws, x.plan.base, unique as u64, 0xFFFFFFFFFFFFFFFF, x.at, "Ion symbol ID overflow") { return false; }
        x.plan.layout[b.index - x.first].sid = x.plan.base + unique as u64;
    }
    x.plan.names.resize(unique, Binding { 0, 0, 0 });
    return true;
}
fn ensure_layout(x: Writer&) -> bool {
    if x.plan.layout.len != 0 { return true; }
    let count: u64 = x.stop - x.first;
    if !w::reserve_array(x.ws, count, storage_size(Layout {}), x.at) { return false; }
    for j in count as i64 { if !w::work(x.ws, 1, x.at) { return false; } x.plan.layout.push(Layout {}); }
    return true;
}
// System values disappear from user datagrams even when the symbol is
// quoted. Do not silently turn an extracted subtree or variant into one.
// https://amazon-ion.github.io/ion-docs/docs/symbols.html#ion-version-markers
fn user_symbol(x: Writer&, b: Binding, kind: u8) -> bool {
    let name = bound_name(x, b);
    if !tag(kind) { return name != system(2) || unsupported(x, "top-level Ion version symbol is a system value"); }
    if name != system(3) { return true; }
    var i = b.index;
    while wraps_value(x.doc.tokens[i].kind) {
        if !w::work(x.ws, 1, x.at) { return false; }
        i++;
    }
    return code(x, x.doc.tokens[i]) != 13 || unsupported(x, "top-level Ion symbol table is a system value");
}
fn prepare(x: Writer&) -> bool {
    if !explicit_imports(x) || (x.bin || x.imports.len > 0) && !ensure_layout(x) { return false; }
    let saved = w::mark(x.ws);
    var next_root = x.first;
    for i in x.first..x.stop {
        x.at = i;
        let token = x.doc.tokens[i];
        if !w::work(x.ws, 1, x.at) { return false; }
        let top = i == next_root;
        if top {
            next_root = if token.kind == m::SOME || token.kind == m::NEWTYPE || code(x, token) == DATAGRAM { i + 1 } else { token.next };
        }
        while x.ws.frames.len > saved.frames && x.ws.frames[x.ws.frames.len-1].token <= i {
            x.ws.frames.pop(); if !w::release_scratch(x.ws, 30, x.at) { return false; }
        }
        if m::compound(token.kind) && !w::push_frame(x.ws, w::Frame { token: token.next }, x.at) { return false; }
        if m::associative(token.kind) {
            if token.c > x.ws.limits.members { return w::fail(x.ws, e::Category.LimitExceeded, x.at, "Ion member limit exceeded"); }
            var child = i + 1;
            while child < token.next {
                if !w::work(x.ws, 1, x.at) { return false; }
                let key = x.doc.tokens[child];
                if key.kind != m::TEXT && !(key.kind == m::EXTENSION && symbolic(x, key)) { return unsupported(x, "Ion fields require string or symbol keys"); }
                if x.bin || x.imports.len > 0 { x.plan.layout[child-x.first].field = true; }
                child = x.doc.tokens[key.next].next;
            }
        } else if m::compound(token.kind) && token.c > x.ws.limits.elements && code(x, token) >= 11 {
            return w::fail(x.ws, e::Category.LimitExceeded, x.at, "Ion element limit exceeded");
        }
        if token.kind == m::TAG && (!x.native || token.flags != 7 && token.flags != UNKNOWN && token.flags != IMPORTED) {
            return unsupported(x, "Ion annotations require symbolic names");
        }
        if token.kind == m::SIMPLE || token.kind == m::EXTENSION &&
           (!x.native || token.flags != 2 && token.flags != 3 && token.flags != 6 && !symbolic(x, token)) {
            return unsupported(x, "no Ion representation for source extension");
        }
        if token.kind == m::NULL && x.native && token.flags > 13 { return unsupported(x, "unknown Ion typed null"); }
        if token.kind == m::DECIMAL || token.kind == m::EXTENSION && token.flags <= 6 {
            if !n::admit_bytes(0, token.b, x.ws, x.at) { return false; }
        } else if (token.kind == m::TEXT || token.kind == m::BYTES || token.kind == m::TAG && token.flags != IMPORTED) &&
                  token.b > x.ws.limits.string_bytes {
            return w::fail(x.ws, e::Category.LimitExceeded, x.at, "Ion string limit exceeded");
        }
        if !symbolic(x, token) && !variant(token.kind) &&
           (x.plan.layout.len == 0 || !x.plan.layout[i-x.first].field) { continue; }
        let b, ok = name_binding(x, i);
        if !ok { return false; }
        if x.native && token.flags == IMPORTED {
            if !ensure_layout(x) || !import_symbol(x, b) { return false; }
            continue;
        }
        if x.native && token.flags == UNKNOWN { continue; }
        if !w::admit_extent(x.ws, 0, b.size, x.ws.limits.string_bytes, x.at, "Ion symbol limit exceeded") ||
           !u::validate_text(bound_name(x, b), x.ws, x.at) || top && !user_symbol(x, b, token.kind) { return false; }
        if !x.bin && x.imports.len == 0 { continue; }
        let sid = system_id(bound_name(x, b));
        if sid != 0 { x.plan.layout[i-x.first].sid = sid; continue; }
        if !w::reserve(x.ws, storage_size(b), x.at) { return false; }
        x.plan.names.push(b);
    }
    while x.ws.frames.len > saved.frames { x.ws.frames.pop(); if !w::release_scratch(x.ws, 30, x.at) { return false; } }
    return assign_ids(x);
}
