namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;
import unicode;
import protobuf_wire;
import protobuf_schema;
import cbor_keys;

fn add_type(s: Schema&, name: Span, file: i64, enumeration: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let id = s.types.len;
    let item = TypeDescriptor { name, file, enumeration, s.files[file].features.closed };
    if !goose_wire_workspace::reserve_result(ws, storage_size(item), name.start as u64) { return 0, false; }
    s.types.push(item);
    return id, true;
}
fn add_field(s: Schema&, f: FieldDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::reserve_result(ws, storage_size(f) + 16, f.name.start as u64) { return false; }
    s.fields.push(f);
    return true;
}
recursive fn parse_field(s: Schema&, l: Lexer&, owner: i64, scope: Span, oneof: Span, extendee: Span,
                         depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var f = FieldDescriptor { owner: owner, oneof: oneof, extendee: extendee, file: l.file, scope: scope };
    if !empty(oneof) { f.choice = s.types[owner].choices - 1; }
    let version = s.files[l.file].version;
    var features = s.files[l.file].features;
    let label = is(s, l, "optional") || is(s, l, "required") || is(s, l, "repeated");
    if label {
        if !empty(oneof) || is(s, l, "required") && (version != 2 || !empty(extendee)) ||
           version >= 2023 && !is(s, l, "repeated") { return syntax(ws, l.at, "illegal protobuf field label"); }
        if is(s, l, "optional") { features.presence = Presence.Explicit; }
        if is(s, l, "required") { features.presence = Presence.Required; }
        if is(s, l, "repeated") { features.presence = Presence.Repeated; }
        if !advance(s, l, ws) { return false; }
    } else if !empty(oneof) || !empty(extendee) && version >= 2023 { features.presence = Presence.Explicit; }
    else if version == 2 && !is(s, l, "map") { return syntax(ws, l.at, "proto2 field requires a label"); }
    let map = is(s, l, "map");
    if map {
        if label || !empty(oneof) || !empty(extendee) { return syntax(ws, l.at, "invalid protobuf map declaration"); }
        if !advance(s, l, ws) || !expect(s, l, "<", ws) { return false; }
        f.key = kind_of(text(s, l.token));
        if f.key == Kind.Named || f.key == Kind.Float || f.key == Kind.Double || f.key == Kind.Bytes { return syntax(ws, l.at, "invalid protobuf map key"); }
        if !advance(s, l, ws) || !expect(s, l, ",", ws) { return false; }
        features.presence = Presence.Map;
    }
    let group = is(s, l, "group");
    if group {
        if map || version != 2 { return syntax(ws, l.at, "unexpected group"); }
        if !advance(s, l, ws) { return false; }
        f.kind = Kind.Group;
    } else {
        let name, named = full_name(s, l, ws);
        if !named { return false; }
        f.type_name = name;
        f.kind = kind_of(text(s, name));
        if map && !expect(s, l, ">", ws) { return false; }
    }
    let name, valid = identifier(s, l, ws);
    if !valid || !expect(s, l, "=", ws) { return false; }
    f.name = name;
    f.number_text = l.token;
    let number, ok = integer_literal(s, l, false, ws);
    if !ok { return false; }
    if number < 1 || number > MAX_FIELD || number >= 19000 && number <= 19999 { return syntax(ws, f.number_text.start, "illegal protobuf field number"); }
    f.number = number as u32;
    f.presence_set = label || map || !empty(oneof) || !empty(extendee);
    if !field_options(s, l, features, f, ws) { return false; }
    f.presence = features.presence; f.delimited = features.delimited; f.utf8 = features.utf8;
    f.packed = features.packed;
    if !empty(f.default_literal) && (version == 3 || f.presence == Presence.Map || f.presence == Presence.Repeated || !empty(oneof)) {
        return syntax(ws, f.default_literal.start, "default disallowed for this protobuf field");
    }
    if !empty(extendee) {
        let qualified, joined = qualify(s, scope, name, false, ws);
        if !joined { return false; }
        f.name = qualified;
    }
    if group {
        if s.bytes[name.start] < 'A' || s.bytes[name.start] > 'Z' { return syntax(ws, name.start, "group name must start uppercase"); }
        let lower, lowered = qualify(s, Span {}, name, true, ws);
        if !lowered { return false; }
        let extension_name, qualified = qualify(s, if empty(extendee) { Span {} } else { scope }, lower, false, ws);
        if !qualified { return false; }
        f.name = extension_name;
        let full, joined = qualify(s, scope, name, false, ws);
        if !joined { return false; }
        let child, added = add_type(s, full, l.file, false, ws);
        if !added { return false; }
        f.type_name = full; f.target = child;
        return add_field(s, f, ws) && parse_body(s, l, child, full, Span {}, Span {}, depth + 1, ws);
    }
    return expect(s, l, ";", ws) && add_field(s, f, ws);
}
// A package is file-scoped even when it follows declarations. Qualify
// only the current file's prefix; the usual package-first case does no work.
fn set_package(s: Schema&, file: i64, package: Span, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    s.files[file].package = package;
    var i = s.types.len;
    while i > 0 && s.types[i - 1].file == file {
        i--;
        let name, ok = qualify(s, package, s.types[i].name, false, ws);
        if !ok { return false; }
        s.types[i].name = name;
    }
    i = s.fields.len;
    while i > 0 && s.fields[i - 1].file == file {
        i--;
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let f = s.fields[i];
        if !empty(f.extendee) {
            let name, ok = qualify(s, package, f.name, false, ws);
            if !ok { return false; }
            s.fields[i].name = name;
            if empty(f.scope) { s.fields[i].scope = package; }
            else {
                let scope, joined = qualify(s, package, f.scope, false, ws);
                if !joined { return false; }
                s.fields[i].scope = scope;
            }
        } else if !s.types[f.owner].enumeration { s.fields[i].scope = s.types[f.owner].name; }
        if f.kind == Kind.Group { s.fields[i].type_name = s.types[f.target].name; }
    }
    return true;
}
recursive fn parse_body(s: Schema&, l: Lexer&, owner: i64, scope: Span, oneof: Span, extendee: Span,
                        depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, l.at) { return false; }
    if depth > 0 && !expect(s, l, "{", ws) { return false; }
    let enumeration = owner >= 0 && s.types[owner].enumeration;
    let ordinary = empty(oneof) && empty(extendee) && !enumeration;
    let start = s.fields.len;
    var dummy = FieldDescriptor {};
    var seen = FeatureState {};
    while !empty(l.token) && !is(s, l, "}") {
        if is(s, l, ";") { if !advance(s, l, ws) { return false; } continue; }
        if ordinary && s.files[l.file].version >= 2024 && (is(s, l, "local") || is(s, l, "export")) {
            if !advance(s, l, ws) { return false; }
            if !is(s, l, "message") && !is(s, l, "enum") { return syntax(ws, l.at, "expected visible protobuf type"); }
        }
        if is(s, l, "option") {
            var features = s.files[l.file].features;
            if !advance(s, l, ws) || !option(s, l, features, dummy, owner, seen, ws) || !expect(s, l, ";", ws) { return false; }
            if depth == 0 { s.files[l.file].features = features; }
        } else if depth == 0 && is(s, l, "package") {
            if !empty(s.files[l.file].package) { return syntax(ws, l.at, "duplicate package"); }
            if !advance(s, l, ws) { return false; }
            let package, valid = full_name(s, l, ws);
            if !valid || !expect(s, l, ";", ws) { return false; }
            if !set_package(s, l.file, package, ws) { return false; }
        } else if depth == 0 && is(s, l, "import") {
            if !advance(s, l, ws) { return false; }
            let public_import = is(s, l, "public");
            if (public_import || is(s, l, "weak") || is(s, l, "option")) && !advance(s, l, ws) { return false; }
            let path, valid = symbol_literal(s, l, ws);
            if !valid { return false; }
            let dep = Import { l.file, path, public_import };
            if !goose_wire_workspace::reserve_result(ws, storage_size(dep), l.at as u64) { return false; }
            s.imports.push(dep);
            if !expect(s, l, ";", ws) { return false; }
        } else if depth == 0 && is(s, l, "service") {
            if !advance(s, l, ws) { return false; }
            let service, valid = identifier(s, l, ws);
            if !valid { return false; }
            if !is(s, l, "{") { return syntax(ws, l.at, "expected service body"); }
            if !skip_block(s, l, 1, ws) { return false; }
        } else if ordinary && (is(s, l, "message") || is(s, l, "enum")) {
            let enum_type = is(s, l, "enum");
            if !advance(s, l, ws) { return false; }
            let name, valid = identifier(s, l, ws);
            if !valid { return false; }
            let full, joined = qualify(s, if depth == 0 { s.files[l.file].package } else { scope }, name, false, ws);
            if !joined { return false; }
            let child, ok = add_type(s, full, l.file, enum_type, ws);
            if !ok || !parse_body(s, l, child, full, Span {}, Span {}, depth + 1, ws) { return false; }
        } else if ordinary && is(s, l, "extend") {
            if !advance(s, l, ws) { return false; }
            let target, valid = full_name(s, l, ws);
            let parent = if depth == 0 { s.files[l.file].package } else { scope };
            if !valid || !parse_body(s, l, -1, parent, Span {}, target, depth + 1, ws) { return false; }
        } else if depth == 0 { return syntax(ws, l.token.start, "unexpected file declaration"); }
        else if owner >= 0 && empty(oneof) && (is(s, l, "reserved") || !enumeration && is(s, l, "extensions")) {
            if !reservations(s, l, owner, ws) { return false; }
        } else if enumeration {
            let name, valid = identifier(s, l, ws);
            if !valid || !expect(s, l, "=", ws) { return false; }
            let begin = l.token.start;
            let number, ok = integer_literal(s, l, true, ws);
            if !ok { return false; }
            let id = (number as i32) as! u32;
            if start == s.fields.len { s.types[owner].initial = id; }
            let f = FieldDescriptor { owner: owner, name: name, number: id, kind: Kind.Enum, file: l.file, number_text: Span { begin, l.token.start } };
            if is(s, l, "[") && !skip_block(s, l, 1, ws) { return false; }
            if !expect(s, l, ";", ws) || !add_field(s, f, ws) { return false; }
        } else if ordinary && is(s, l, "oneof") {
            if !advance(s, l, ws) { return false; }
            let group, valid = identifier(s, l, ws);
            s.types[owner].choices++;
            if !valid || !parse_body(s, l, owner, scope, group, Span {}, depth + 1, ws) { return false; }
        } else if !parse_field(s, l, owner, scope, oneof, extendee, depth, ws) { return false; }
    }
    if depth == 0 { return empty(l.token) || syntax(ws, l.at, "unexpected .proto closing brace"); }
    if (!empty(oneof) || enumeration) && s.fields.len == start { return syntax(ws, l.at, "empty oneof or enum"); }
    return expect(s, l, "}", ws);
}
fn parse_file(s: Schema&, filename: const u8[:], data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_input(ws, data.len as u64, 0) || !goose_wire_unicode::validate_text(data, ws) { return false; }
    let path, ok = store(s, filename, ws);
    if !ok { return false; }
    let source, stored = store(s, data, ws);
    if !stored { return false; }
    let descriptor = FileDescriptor { path, source };
    var l = Lexer { s.files.len, source.start, source.end };
    if !goose_wire_workspace::reserve_result(ws, storage_size(descriptor), 0) { return false; }
    s.files.push(descriptor);
    if !advance(s, l, ws) { return false; }
    if is(s, l, "syntax") || is(s, l, "edition") {
        let edition = is(s, l, "edition");
        if !advance(s, l, ws) || !expect(s, l, "=", ws) { return false; }
        let literal, valid = symbol_literal(s, l, ws);
        if !valid { return false; }
        let mode = text(s, literal);
        if edition && (mode == "2023" || mode == "2024") {
            s.files[l.file].version = if mode == "2023" { 2023 } else { 2024 };
            s.files[l.file].features = Features { Presence.Explicit, true, false, false, true };
        } else if !edition && mode == "proto3" {
            s.files[l.file].version = 3;
            s.files[l.file].features = Features { Presence.Implicit, true, false, false, true };
        } else if edition || mode != "proto2" { return syntax(ws, l.at, "unknown protobuf syntax or edition"); }
        if !expect(s, l, ";", ws) { return false; }
    }
    return parse_body(s, l, -1, Span {}, Span {}, Span {}, 0, ws);
}
fn lookup(s: Schema&, name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    for item, id in s.types {
        if !goose_wire_workspace::key_work(ws, 1 + min(item.name.end - item.name.start, name.len) as u64, 0) { return -1; }
        if text(s, item.name) == name { return id; }
    }
    return -1;
}
fn resolve(s: Schema&, scope: Span, symbol: Span, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    let name = text(s, symbol);
    if name.len == 0 { return -1; }
    if name[0] == '.' { return lookup(s, name[1..], ws); }
    var end = scope.end;
    while end > scope.start {
        let prefix = s.bytes[scope.start..end];
        for t, id in s.types {
            let full = text(s, t.name);
            if !goose_wire_workspace::key_work(ws, 1 + full.len as u64, 0) { return -1; }
            if full.len == prefix.len + 1 + name.len && full[prefix.len] == '.' &&
               full[..prefix.len] == prefix && full[prefix.len + 1..] == name { return id; }
        }
        while end > scope.start { end--; if s.bytes[end] == '.' { break; } }
    }
    return lookup(s, name, ws);
}
fn descriptor(s: Schema&, id: i64, slot: i64) -> FieldDescriptor { s.fields[s.index[s.types[id].first + slot]] }
fn find_number(s: Schema&, id: i64, number: u32) -> i64 {
    var lo: i64 = 0;
    var hi = s.types[id].count;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let n = descriptor(s, id, mid).number;
        if n == number { return mid; }
        if n > number { hi = mid; } else { lo = mid + 1; }
    }
    return -1;
}
fn find_name(s: Schema&, id: i64, name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    let t = s.types[id];
    var lo = t.first;
    var hi = lo + t.count;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let slot = s.by_name[mid];
        let span = descriptor(s, id, slot).name;
        let order, compared = goose_wire_cbor_keys::bytes_compare(text(s, span), name, ws);
        if !compared { return -1; }
        if order == 0 { return slot; }
        if order > 0 { hi = mid; } else { lo = mid + 1; }
    }
    return -1;
}
// Order each owner's inclusive ranges before its reserved names. Sorting
// once finds conflicts even in empty messages and avoids a full schema
// scan for each field during both linking and evolution checks.
fn order_ranges(s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if s.ranges.len < 2 { return true; }
    let bytes = s.bytes[..];
    sort(s.ranges[..]) { a, b =>
        if !goose_wire_workspace::work(ws, 1, 0) { return false from order_ranges; }
        if a.owner != b.owner { a.owner < b.owner }
        else if a.name.start == 0 || b.name.start == 0 { a.name.start < b.name.start || a.name.start == b.name.start && a.low < b.low }
        else {
            let cmp, ok = goose_wire_cbor_keys::bytes_compare(bytes[a.name.start..a.name.end], bytes[b.name.start..b.name.end], ws);
            if !ok { return false from order_ranges; }
            cmp < 0
        }
    };
    for i in 1..s.ranges.len {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let a = s.ranges[i - 1]; let b = s.ranges[i];
        if a.owner != b.owner { continue; }
        if b.name.start == 0 {
            if a.high >= b.low { return syntax(ws, s.types[b.owner].name.start, "overlapping protobuf reserved or extension ranges"); }
        } else if a.name.start != 0 {
            let cmp, ok = goose_wire_cbor_keys::bytes_compare(text(s, a.name), text(s, b.name), ws);
            if !ok || cmp == 0 { return syntax(ws, b.name.start, "duplicate reserved protobuf name"); }
        }
    }
    return true;
}
fn in_range(s: Schema&, owner: i64, name: const u8[:], number: i64, extension: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var lo: i64 = 0; var hi = s.ranges.len;
    while lo < hi {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let mid = lo + (hi - lo) / 2;
        let r = s.ranges[mid];
        if r.owner < owner || r.owner == owner && r.name.start == 0 && r.high < number { lo = mid + 1; }
        else { hi = mid; }
    }
    if lo < s.ranges.len {
        let r = s.ranges[lo];
        if r.owner == owner && r.name.start == 0 && r.low <= number && r.extensions == extension { return true; }
    }
    if extension || name.len == 0 { return false; }
    hi = s.ranges.len;
    while lo < hi {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let mid = lo + (hi - lo) / 2;
        let r = s.ranges[mid];
        if r.owner != owner { hi = mid; continue; }
        if r.name.start == 0 { lo = mid + 1; continue; }
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(text(s, r.name), name, ws);
        if !ok { return false; }
        if cmp == 0 { return true; }
        if cmp < 0 { lo = mid + 1; } else { hi = mid; }
    }
    return false;
}
recursive fn visible(s: Schema&, file: i64, target: i64, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if file == target { return true; }
    if !depth_ok(ws, depth, 0) { return false; }
    for dep in s.imports {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if dep.file == file && (depth == 0 || dep.public_import) && visible(s, dep.dependency, target, depth + 1, ws) { return true; }
    }
    return false;
}
recursive fn check_imports(s: Schema&, file: i64, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if s.files[file].linked { return true; }
    if s.files[file].visiting { return syntax(ws, s.files[file].path.start, "cyclic protobuf imports"); }
    if !depth_ok(ws, depth, s.files[file].path.start) { return false; }
    s.files[file].visiting = true;
    for dep in s.imports {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if dep.file == file && !check_imports(s, dep.dependency, depth + 1, ws) { return false; }
    }
    s.files[file].visiting = false;
    s.files[file].linked = true;
    return true;
}
// Two permutations per message: tag order on the wire, name order on the
// tape. Both use bounded heapsort, even for descending, sparse field numbers.
fn dispatch(s: Schema&, t: TypeDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if t.count == 0 { return true; }
    let saved = goose_wire_workspace::mark(ws);
    defer assert(goose_wire_workspace::restore(ws, saved));
    var keys: Key[>..<] = [];
    if !goose_wire_workspace::reserve_array(ws, (t.count + t.choices) as u64, storage_size(Key { 0, 0, 0, 0 }), 0) { return false; }
    for i in t.count {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let index = s.index[t.first + i];
        keys.push(Key { s.fields[index].number, 0, 0, index });
    }
    if !sort_keys(keys, s.bytes, ws) { return false; }
    for i in t.choices {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        keys.push(Key { 0, 0, 0, -1 });
    }
    for i in t.count {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let index = keys[i].index;
        let f = s.fields[index];
        if i + 1 < t.count && keys[i].bits == keys[i + 1].bits && !(t.enumeration && t.aliases) {
            return syntax(ws, f.name.start, "duplicate protobuf field number");
        }
        s.index[t.first + i] = index;
        keys[i] = Key { 0, f.name.start, f.name.end, i };
        if f.choice >= 0 { keys[t.count + f.choice] = Key { 0, f.oneof.start, f.oneof.end, -1 }; }
    }
    if !sort_keys(keys, s.bytes, ws) { return false; }
    for key, i in keys {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if i > 0 && compare_key(keys[i - 1], key, s.bytes, ws) == 0 { return syntax(ws, key.start, "duplicate protobuf field or oneof name"); }
        if key.index >= 0 { s.by_name.push(key.index); }
    }
    return true;
}
// Resolve defaults after dispatch: an enum can be declared after its use.
// Keep the source literal for export and presence-sensitive compatibility.
fn check_default(s: Schema&, f: FieldDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let span = f.default_literal;
    let k = f.kind;
    if k == Kind.Enum {
        return find_name(s, f.target, text(s, span), ws) >= 0 || syntax(ws, span.start, "unknown protobuf enum default");
    }
    if k == Kind.Bool {
        let value = text(s, span);
        return value == "true" || value == "false" || syntax(ws, span.start, "expected boolean protobuf default");
    }
    var l = Lexer { f.file, span.start, span.end };
    if !advance(s, l, ws) { return false; }
    if k == Kind.String || k == Kind.Bytes {
        while quoted(s, l.token) { if !advance(s, l, ws) { return false; } }
        return empty(l.token) || syntax(ws, l.token.start, "expected quoted protobuf default");
    }
    let negative = is(s, l, "-");
    if negative && !advance(s, l, ws) { return false; }
    let value = s.bytes[l.token.start..span.end];
    if k == Kind.Float || k == Kind.Double {
        if value == "inf" || value == "nan" { return true; }
        if value.len as u64 > ws.limits.numeric_bytes { return limit(ws, l.token.start, "protobuf numeric token too long"); }
        if value.len < 2 || value[0] != '0' || !digit(value[1]) && value[1] != 'x' && value[1] != 'X' {
            var at: i64 = 0;
            while at < value.len && digit(value[at]) {
                if !goose_wire_workspace::work(ws, 1, span.start as u64) { return false; }
                at++;
            }
            if at < value.len && value[at] == '.' {
                at++;
                if at == 1 && (at == value.len || !digit(value[at])) { return syntax(ws, span.start, "missing fraction digits"); }
                while at < value.len && digit(value[at]) {
                    if !goose_wire_workspace::work(ws, 1, span.start as u64) { return false; }
                    at++;
                }
            }
            if at > 0 && at < value.len && (value[at] == 'e' || value[at] == 'E') {
                at++;
                if at < value.len && (value[at] == '+' || value[at] == '-') { at++; }
                if at == value.len { return syntax(ws, span.start, "missing exponent digits"); }
                while at < value.len && digit(value[at]) {
                    if !goose_wire_workspace::work(ws, 1, span.start as u64) { return false; }
                    at++;
                }
            }
            return at > 0 && at == value.len || syntax(ws, span.start, "invalid floating point default");
        }
    }
    let unsigned = k == Kind.Uint32 || k == Kind.Uint64 || k == Kind.Fixed32 || k == Kind.Fixed64;
    if negative && unsigned { return syntax(ws, span.start, "negative unsigned protobuf default"); }
    let narrow = k == Kind.Int32 || k == Kind.Sint32 || k == Kind.Sfixed32 || k == Kind.Uint32 || k == Kind.Fixed32;
    var maximum: u64 = if narrow { 0xFFFFFFFF } else { 0xFFFFFFFFFFFFFFFF };
    if !unsigned && k != Kind.Float && k != Kind.Double {
        maximum >>= 1;
        if negative { maximum++; }
    }
    let magnitude, valid = integer_magnitude(value, maximum, l.token.start, ws);
    return valid;
}
fn link(s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !order_ranges(s, ws) { return false; }
    for dep, i in s.imports {
        for file, j in s.files {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if text(s, dep.path) == text(s, file.path) { s.imports[i].dependency = j; break; }
        }
        if s.imports[i].dependency < 0 || s.imports[i].dependency == dep.file { return syntax(ws, dep.path.start, "unresolved or self import"); }
    }
    for file, i in s.files {
        for j in i {
            if !goose_wire_workspace::key_work(ws, 1 + (file.path.end - file.path.start) as u64, 0) { return false; }
            if text(s, file.path) == text(s, s.files[j].path) { return syntax(ws, file.path.start, "duplicate protobuf file path"); }
        }
        if !check_imports(s, i, 0, ws) { return false; }
    }
    for t, i in s.types {
        if lookup(s, text(s, t.name), ws) != i { return syntax(ws, t.name.start, "duplicate protobuf type"); }
        if t.enumeration {
            if !t.closed_set { s.types[i].closed = s.files[t.file].features.closed; }
            if !s.types[i].closed && t.initial != 0 { return syntax(ws, t.name.start, "open enum must begin with zero"); }
        }
    }
    for raw, i in s.fields {
        if !goose_wire_workspace::work(ws, 1, raw.name.start as u64) { return false; }
        var f = raw;
        if !empty(f.extendee) {
            f.owner = resolve(s, f.scope, f.extendee, ws);
            if f.owner < 0 || !visible(s, f.file, s.types[f.owner].file, 0, ws) { return syntax(ws, f.extendee.start, "unknown extendee"); }
        }
        let enumeration = s.types[f.owner].enumeration;
        // File options apply even when declared after the message. Resolve
        // them once, before checking defaults and named field constraints.
        if !enumeration && s.files[f.file].version >= 2023 {
            let inherited = s.files[f.file].features;
            if !f.presence_set { f.presence = inherited.presence; }
            if !f.packing_set { f.packed = inherited.packed; }
            if !f.encoding_set { f.delimited = inherited.delimited; }
            if !f.utf8_set { f.utf8 = inherited.utf8; }
        }
        if f.kind == Kind.Named {
            f.target = resolve(s, f.scope, f.type_name, ws);
            if f.target < 0 || !visible(s, f.file, s.types[f.target].file, 0, ws) { return syntax(ws, f.type_name.start, "unknown protobuf field type"); }
            let target = s.types[f.target];
            if target.enumeration {
                // https://protobuf.dev/programming-guides/enum/#spec
                // Proto3 and implicit presence cannot represent closed enums.
                if target.closed && (s.files[f.file].version == 3 || f.presence == Presence.Implicit) {
                    return syntax(ws, f.type_name.start, "protobuf field requires an open enum");
                }
                if f.presence == Presence.Map && target.initial != 0 {
                    return syntax(ws, f.type_name.start, "protobuf map enum must begin with zero");
                }
                f.kind = Kind.Enum;
            } else {
                if f.presence_set && f.presence == Presence.Implicit {
                    return syntax(ws, f.name.start, "protobuf message cannot specify implicit presence");
                }
                f.kind = if f.delimited && f.presence != Presence.Map { Kind.Group } else { Kind.Message };
                if f.presence == Presence.Implicit { f.presence = Presence.Explicit; }
            }
        }
        if f.encoding_set && (f.presence == Presence.Map || f.kind != Kind.Message && f.kind != Kind.Group) ||
           f.utf8_set && f.kind != Kind.String && f.key != Kind.String {
            return syntax(ws, f.name.start, "protobuf feature does not apply to field type");
        }
        if !empty(f.default_literal) && (f.kind == Kind.Message || f.kind == Kind.Group || f.presence == Presence.Implicit) {
            return syntax(ws, f.name.start, "invalid default for protobuf type");
        }
        if f.presence != Presence.Repeated || !packable(f.kind) {
            if f.packing_set && (f.packed || s.files[f.file].version >= 2023 && f.presence != Presence.Repeated && f.presence != Presence.Map) {
                return syntax(ws, f.name.start, "invalid packed option");
            }
            f.packed = false;
        }
        let number: i64 = if enumeration { f.number as! i32 } else { f.number };
        if in_range(s, f.owner, text(s, f.name), number, false, ws) ||
           in_range(s, f.owner, text(s, f.name), number, true, ws) != !empty(f.extendee) {
            return syntax(ws, f.name.start, "reserved or invalid extension field");
        }
        s.fields[i] = f;
        s.types[f.owner].count++;
        s.index.push(0);
    }
    // Compact sorted dispatch table. Memory depends on declared field count,
    // never the largest (possibly 29-bit) field number.
    var base: i64 = 0;
    for t, id in s.types {
        if !goose_wire_workspace::work(ws, 1, t.name.start as u64) { return false; }
        if t.count as u64 > ws.limits.members { return limit(ws, t.name.start, "too many protobuf fields"); }
        s.types[id].first = base; base += t.count; s.types[id].count = 0;
    }
    for f, i in s.fields {
        if !goose_wire_workspace::work(ws, 1, f.name.start as u64) { return false; }
        let t = s.types[f.owner];
        s.index[t.first + t.count] = i;
        s.types[f.owner].count++;
    }
    for t in s.types { if !dispatch(s, t, ws) { return false; } }
    for f in s.fields {
        if !goose_wire_workspace::work(ws, 1, f.name.start as u64) || !empty(f.default_literal) && !check_default(s, f, ws) { return false; }
    }
    return goose_wire_workspace::work(ws, 1, 0);
}
fn clear_schema(s: Schema&) {
    s.ready = false;
    s.by_name.resize(0, 0);
    s.files.resize(0, FileDescriptor { Span {}, Span {} }); s.imports.resize(0, Import { 0, Span {}, false });
    s.types.resize(0, TypeDescriptor { Span {}, 0 }); s.fields.resize(0, FieldDescriptor {});
    s.ranges.resize(0, Reservation { 0, Span {}, 0, 0, false }); s.index.resize(0, 0); s.bytes.resize(0, 0);
}
fn compile_set(files: const ProtoFile[:], source: const u8[:], s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !begin(ws) { return false; }
    clear_schema(s);
    let base = ws.accounting.result_bytes;
    defer {
        if !s.ready { clear_schema(s); assert(goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - base, 0)); }
    }
    if files.len == 0 && !parse_file(s, "", source, ws) { return false; }
    for file in files { if !parse_file(s, file.path, file.source, ws) { return false; } }
    if !link(s, ws) { return false; }
    s.identity = goose_wire_model::issue_identity();
    if s.identity == 0 { return limit(ws, 0, "protobuf schema identity exhausted"); }
    s.ready = true;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn import_files(files: const ProtoFile[:], s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if files.len == 0 { return begin(ws) && syntax(ws, 0, "empty protobuf file set"); }
    return compile_set(files, "", s, ws);
}
fn import_proto(source: const u8[:], s: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let files: ProtoFile[..1] = [];
    return compile_set(files, source, s, ws);
}
// Re-emit each descriptor number in decimal while retaining all source trivia,
// options, service declarations and imports, including custom annotations.
fn export_proto(s: Schema&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, file: i64 = 0) -> bool {
    if !begin(ws) { return false; }
    if !s.ready || file < 0 || file >= s.files.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unavailable protobuf file"); }
    let start = out.len;
    defer { if ws.state != goose_wire_model::State.Complete { rollback_output(out, start, ws); } }
    let source = s.files[file].source;
    var at = source.start;
    for f in s.fields {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if f.file != file || s.types[f.owner].enumeration { continue; }
        var number: u8[..10] = [];
        format(number, f.number);
        if !output(out, s.bytes[at..f.number_text.start], ws) || !output(out, number, ws) { return false; }
        at = f.number_text.end;
    }
    if !output(out, s.bytes[at..source.end], ws) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
