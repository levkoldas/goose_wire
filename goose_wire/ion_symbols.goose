namespace goose_wire_ion;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import ion_types;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;
namespace u = goose_wire_unicode;

// https://amazon-ion.github.io/ion-docs/docs/symbols.html#local-symbol-tables
// Imports are non-overlapping SID intervals. A missing table with max_id in
// the billions costs one entry, not billions of synthetic empty symbols.
fn clear_table(ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&) -> bool {
    if !w::release_scratch(ws, symbols.billed, r.pos as u64) { return false; }
    symbols.bytes.resize(0, 0);
    symbols.locals.resize(0, Entry {});
    symbols.imports.resize(0, Import { Entry {}, 0, 0, 0 });
    symbols.billed = 0; symbols.base = 9;
    return true;
}
fn table_reserve(ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, amount: u64) -> bool {
    if !w::reserve(ws, amount, r.pos as u64) { return false; }
    symbols.billed += amount;
    return true;
}
fn store_entry(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, value: m::Token) -> Entry, bool {
    let entry = Entry { symbols.bytes.len as u64, value.b, true };
    if !w::admit_native_bytes(ws, entry.start, entry.size, r.pos as u64) || !table_reserve(ws, symbols, r, value.b) { return entry, false; }
    let text = span(doc, value);
    var at = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        if !w::work(ws, (end - at) as u64, r.pos as u64) { return entry, false; }
        symbols.bytes.append(text[at..end]); at = end;
    }
    return entry, true;
}
fn entry_text(s: Parser&, item: Entry) -> const u8[:] {
    return s.bytes[(item.start as i64)..((item.start + item.size) as i64)];
}
fn symbol(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, start: i64, id: u64) -> bool {
    if id > 0 && id <= 9 { return bytes_token(doc, ws, r, start, m::TEXT, 7, system(id)); }
    if id > symbols.base {
        let i = id - symbols.base - 1;
        if i >= symbols.locals.len as u64 {
            return w::fail(ws, e::Category.Syntax, start as u64, "undefined Ion symbol ID");
        }
        let entry = symbols.locals[i as i64];
        if entry.known { return bytes_token(doc, ws, r, start, m::TEXT, 7, entry_text(symbols, entry)); }
    } else if id != 0 {
        var lo = 0;
        var hi = symbols.imports.len;
        while lo < hi {
            if !w::key_work(ws, 1, start as u64) { return false; }
            let mid = lo + (hi - lo) / 2;
            let item = symbols.imports[mid];
            if id <= item.base { hi = mid; }
            else if id > item.base + item.count { lo = mid + 1; }
            else {
                let position = id - item.base;
                if item.table >= 0 {
                    let entries = r.options.catalog[item.table].symbols;
                    if position <= entries.len as u64 && entries[position as i64 - 1].known {
                        let text = entries[position as i64 - 1].text;
                        return u::validate_text(text, ws, start as u64) && bytes_token(doc, ws, r, start, m::TEXT, 7, text);
                    }
                }
                // Unknown imported text is identified by (name,position), NOT
                // SID zero. Keep version too, so a future catalog can resolve it.
                var prefix: u8[..16] = [];
                for j in 8 { prefix.push((item.version >> (56 - j * 8)) as! u8); }
                for j in 8 { prefix.push((position >> (56 - j * 8)) as! u8); }
                let token = m::Token { kind: m::EXTENSION, flags: IMPORTED, a: doc.bytes.len as u64, b: item.name.size + 16 };
                return t::append_bytes(doc, ws, prefix, start as u64) &&
                    t::append_bytes(doc, ws, entry_text(symbols, item.name), start as u64, true) && add(doc, ws, r, token, start);
            }
        }
        return w::fail(ws, e::Category.InternalInvariant, start as u64, "missing symbol import interval");
    }
    return add(doc, ws, r, m::Token { kind: m::EXTENSION, flags: UNKNOWN }, start);
}
fn name_is(doc: t::DocumentOwner&, token: m::Token, name: const u8[:]) -> bool {
    return token.flags == 7 && token.b == name.len as u64 && span(doc, token) == name;
}
fn untag(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, index: i64) -> i64 {
    var i = index;
    while doc.tokens[i].kind == m::TAG {
        if !w::work(ws, 1, r.pos as u64) { return -1; }
        i++;
    }
    return i;
}
fn table_fields(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, index: i64, fields: i64[10]&, local: bool) -> bool {
    let stop = doc.tokens[index].next;
    var i = index + 1;
    while i < stop {
        if !w::key_work(ws, 1, r.pos as u64) { return false; }
        let key = doc.tokens[i];
        if key.flags == 7 {
            let field = system_id(span(doc, key));
            if local && (field == 6 || field == 7) && fields[field as i64] != 0 {
                return w::fail(ws, e::Category.DuplicateField, doc.spans[i].start, "repeated local symbol table field");
            }
            let value = untag(doc, ws, r, i + 1);
            if value < 0 { return false; }
            fields[field as i64] = value;
        }
        i = doc.tokens[i + 1].next;
    }
    return true;
}
fn table_version(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, index: i64) -> u64, bool {
    if index == 0 { return 1, true; }
    let v = doc.tokens[index];
    if v.kind == m::U64 && v.a > 0 { return v.a, true; }
    if v.kind == m::U128 || v.flags == 2 && v.kind == m::EXTENSION {
        return 0, w::fail(ws, e::Category.Range, doc.spans[index].start, "shared table version exceeds u64");
    }
    return 1, true;
}
// https://amazon-ion.github.io/ion-docs/docs/symbols.html#shared-symbol-tables
// Materialize into append-only catalog storage so a subsequent document
// reset cannot invalidate symbol text. Preflight work and storage before
// appending anything: grow-only storage has no rollback operation.
// The imports field is informational only, never a symbol ID displacement.
fn read_shared_table(root: t::ValueRef, entries: SharedSymbol[>..]&, bytes: u8[>..]&, ws: w::DecodeWorkspace&) -> SharedTable, bool {
    let empty = SharedTable { "", 1, entries[..0] };
    if !w::begin(ws, m::Format.Ion, ws.limits, 0) { return empty, false; }
    let item, ok = t::read(root, ws);
    if !ok { return empty, false; }
    var r = Reader { Options {} };
    let index = untag(root.owner, ws, r, root.index);
    if index < 0 { return empty, false; }
    if root.owner.format != m::Format.Ion || item.kind != m::TAG || !name_is(root.owner, item, system(9)) ||
       root.owner.tokens[index].kind != m::MAP {
        return empty, w::fail(ws, e::Category.TypeMismatch, root.index, "expected a shared symbol table");
    }
    var fields: i64[10] = [0; 10];
    if !table_fields(root.owner, ws, r, index, fields, false) { return empty, false; }
    let name = root.owner.tokens[fields[4]];
    if fields[4] == 0 || name.kind != m::TEXT || name.flags != 8 || name.b == 0 {
        return empty, w::fail(ws, e::Category.MissingField, root.owner.spans[index].start, "shared symbol table needs a non-empty string name");
    }
    let version, valid = table_version(root.owner, ws, fields[5]);
    if !valid { return empty, false; }
    let names = root.owner.tokens[fields[7]];
    let start = entries.len;
    let has_names = fields[7] != 0 && names.kind == m::SEQUENCE && names.flags == 11;
    let count = if has_names { names.c } else { 0 };
    let hole = SharedSymbol { "", false };
    let at = root.owner.spans[index].start;
    var size = name.b;
    if !w::admit_extent(ws, 0, name.b, ws.limits.string_bytes, at, "shared table name limit exceeded") { return empty, false; }
    if !w::admit_extent(ws, 0, count, ws.limits.elements, at, "shared symbol limit exceeded") ||
       !w::admit_native_bytes(ws, start as u64, count, at) { return empty, false; }
    if has_names {
        var i = fields[7] + 1;
        while i < names.next {
            let x = untag(root.owner, ws, r, i);
            if x < 0 || !w::work(ws, 2, at) { return empty, false; }
            let token = root.owner.tokens[x];
            if token.kind == m::TEXT && token.flags == 8 {
                if !w::admit_extent(ws, 0, token.b, ws.limits.string_bytes, at, "shared symbol limit exceeded") ||
                   !w::admit_native_bytes(ws, size, token.b, at) { return empty, false; }
                size += token.b;
            }
            i = root.owner.tokens[i].next;
        }
    }
    if !w::admit_native_bytes(ws, bytes.len as u64, size, at) || !w::work(ws, size, at) ||
       !w::reserve_result(ws, size + count * storage_size(hole), at) { return empty, false; }
    let begin = bytes.len;
    bytes.append(span(root.owner, name));
    if has_names {
        var i = fields[7] + 1;
        while i < names.next {
            var x = i;
            while root.owner.tokens[x].kind == m::TAG { x++; }
            let token = root.owner.tokens[x];
            if token.kind == m::TEXT && token.flags == 8 {
                let offset = bytes.len;
                bytes.append(span(root.owner, token));
                entries.push(SharedSymbol { bytes[offset..] });
            } else { entries.push(hole); }
            i = root.owner.tokens[i].next;
        }
    }
    ws.state = m::State.Complete;
    return SharedTable { bytes[begin..begin+name.b as i64], version, entries[start..] }, true;
}
fn import_table(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, index: i64) -> bool {
    if doc.tokens[index].kind != m::MAP { return true; }
    var fields: i64[10] = [0; 10];
    if !table_fields(doc, ws, r, index, fields, false) { return false; }
    let name = doc.tokens[fields[4]];
    if fields[4] == 0 || name.kind != m::TEXT || name.flags != 8 || name.b == 0 || span(doc, name) == "$ion" { return true; }
    let version, valid = table_version(doc, ws, fields[5]);
    if !valid { return false; }
    let limit = doc.tokens[fields[8]];
    let defined = fields[8] != 0 && limit.kind == m::U64;
    if defined && limit.a == 0 { return true; }
    if fields[8] != 0 && (limit.kind == m::U128 || limit.flags == 2 && limit.kind == m::EXTENSION) {
        return w::fail(ws, e::Category.Range, doc.spans[fields[8]].start, "import max_id exceeds u64");
    }
    var selected = -1;
    for table, i in r.options.catalog {
        if !w::key_work(ws, 1, r.pos as u64) { return false; }
        if table.name.len as u64 != name.b { continue; }
        var same = true;
        for c, j in table.name {
            if !w::key_work(ws, 1, r.pos as u64) { return false; }
            if c != doc.bytes[(name.a as i64) + j] { same = false; break; }
        }
        if !same { continue; }
        if table.version == version { selected = i; break; }
        if defined && (selected < 0 || table.version > r.options.catalog[selected].version) { selected = i; }
    }
    if !defined && selected < 0 {
        return w::fail(ws, e::Category.MissingField, doc.spans[index].start, "shared table requires max_id or exact catalog version");
    }
    let count = if defined { limit.a } else { r.options.catalog[selected].symbols.len as u64 };
    if count == 0 { return true; }
    let entry, stored = store_entry(doc, ws, symbols, r, name);
    if !stored { return false; }
    let item = Import { entry, version, symbols.base, count, selected };
    if !w::admit_extent(ws, item.base, count, 0xFFFFFFFFFFFFFFFF, r.pos as u64, "symbol ID space exhausted") ||
       !table_reserve(ws, symbols, r, storage_size(item)) { return false; }
    symbols.imports.push(item); symbols.base += count;
    return true;
}
fn local_table(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, index: i64) -> bool {
    var fields: i64[10] = [0; 10];
    if !table_fields(doc, ws, r, index, fields, true) { return false; }
    let imports = doc.tokens[fields[6]];
    if fields[6] == 0 || !name_is(doc, imports, system(3)) {
        if !clear_table(ws, symbols, r) { return false; }
        if fields[6] != 0 && imports.kind == m::SEQUENCE && imports.flags == 11 {
            var i = fields[6] + 1;
            while i < imports.next {
                if !w::work(ws, 1, r.pos as u64) { return false; }
                let x = untag(doc, ws, r, i);
                if x < 0 || !import_table(doc, ws, symbols, r, x) { return false; }
                i = doc.tokens[i].next;
            }
        }
    }
    let names = doc.tokens[fields[7]];
    if fields[7] != 0 && names.kind == m::SEQUENCE && names.flags == 11 {
        if !w::admit_extent(ws, symbols.locals.len as u64, names.c, 0xFFFFFFFFFFFFFFFF - symbols.base,
            r.pos as u64, "symbol ID space exhausted") { return false; }
        var i = fields[7] + 1;
        while i < names.next {
            if !w::work(ws, 1, r.pos as u64) { return false; }
            let x = untag(doc, ws, r, i);
            if x < 0 { return false; }
            let value = doc.tokens[x];
            var entry = Entry {};
            if value.kind == m::TEXT && value.flags == 8 {
                let item, stored = store_entry(doc, ws, symbols, r, value);
                if !stored { return false; }
                entry = item;
            }
            if !table_reserve(ws, symbols, r, storage_size(entry)) { return false; }
            symbols.locals.push(entry); i = doc.tokens[i].next;
        }
    }
    return true;
}
fn version_marker(text: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> bool {
    if text.len < 8 || text[..5] != "$ion_" { return false; }
    var i = 5;
    while i < text.len && ascii::is_digit(text[i]) { if !w::work(ws, 1, at) { return false; } i++; }
    if i == 5 || i >= text.len - 1 || text[i] != '_' { return false; }
    i++;
    while i < text.len && ascii::is_digit(text[i]) { if !w::work(ws, 1, at) { return false; } i++; }
    return i == text.len;
}
fn process_system(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, index: i64, bytes: i64) -> bool {
    let item = doc.tokens[index];
    if item.kind == m::TAG && name_is(doc, item, system(3)) {
        let x = untag(doc, ws, r, index);
        if x < 0 { return false; }
        if doc.tokens[x].flags != 13 { return true; }
        if !local_table(doc, ws, symbols, r, x) { return false; }
    } else if item.kind == m::TEXT && item.flags == 7 {
        let src = doc.spans[index];
        if !r.bin && version_marker(input[(src.start as i64)..(src.end as i64)], ws, src.start) {
            if !name_is(doc, item, system(2)) { return w::fail(ws, e::Category.Syntax, src.start, "unsupported Ion version"); }
            if !clear_table(ws, symbols, r) { return false; }
        } else if !name_is(doc, item, system(2)) { return ws.error.category == e::Category.None; }
    } else { return true; }
    return t::truncate(doc, ws, index, bytes, 0);
}
