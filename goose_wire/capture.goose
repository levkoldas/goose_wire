namespace goose_wire_capture;
import std;
import model;
import error;
import workspace;
import tape;
import value;
import decode;
import encode;
import borrowed;
import name_index;
import capture_primitives;
import direct_json;
import avl;

// Capture is an explicit residual consumer, not OrderedMap flatten's shared view.
// Dynamic subtrees are frozen owners in both variants. Only BorrowedMembers'
// names borrow the inherited caller lease/retained owner, never parser scratch.
struct OwnedMembers { entries: goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue>[] }
struct BorrowedMembers { entries: goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue>[] }
// The index lives inside the caller's traversal of the immutable bag. Refer
// to its handle, not a copy of the span or an unchecked slice of leased data.
enum OutputName { Known { bytes: const u8[:] }, Borrowed { value: const goose_wire_borrowed::BorrowedText& } }
struct NameNode { name: OutputName, left: u32 = 0, right: u32 = 0, height: u8 = 1 }
struct OutputNames { root: u32 = 0, nodes: NameNode[>..] = [] }
struct Acquisitions {
    bytes: u64, tokens: u64, components: goose_wire_model::ComponentBytes
}
fn acquisitions(ws: goose_wire_workspace::DecodeWorkspace&) -> Acquisitions {
    return Acquisitions { ws.accounting.result_bytes, ws.accounting.retained_tokens, ws.accounting.result_components };
}
fn release_acquisitions(ws: goose_wire_workspace::DecodeWorkspace&, saved: Acquisitions) -> bool {
    if ws.accounting.result_bytes < saved.bytes || ws.accounting.retained_tokens < saved.tokens {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "capture acquisition scope crossed its result prefix");
    }
    for kind in [goose_wire_model::MemoryComponent.ByteSpool, goose_wire_model::MemoryComponent.DecodedText,
                 goose_wire_model::MemoryComponent.DuplicateIndexes, goose_wire_model::MemoryComponent.NormalizationMetadata] {
        if goose_wire_model::component(ws.accounting.result_components, kind) < goose_wire_model::component(saved.components, kind) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "capture acquisition scope crossed its component prefix");
        }
    }
    for kind in [goose_wire_model::MemoryComponent.ByteSpool, goose_wire_model::MemoryComponent.DecodedText,
                 goose_wire_model::MemoryComponent.DuplicateIndexes, goose_wire_model::MemoryComponent.NormalizationMetadata] {
        if !goose_wire_workspace::release_component(ws, kind,
            goose_wire_model::component(ws.accounting.result_components, kind) - goose_wire_model::component(saved.components, kind), true, 0) { return false; }
    }
    return goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens - saved.tokens, 0) &&
        goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - saved.bytes, 0);
}
fn release_retained_acquisitions(context: goose_wire_borrowed::Context, retention: goose_wire_borrowed::RetentionMark,
                                 ws: goose_wire_workspace::DecodeWorkspace&, saved: Acquisitions) -> bool {
    return goose_wire_borrowed::rollback(context, retention, ws) && release_acquisitions(ws, saved);
}

fn validate(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_decode::check(cursor, ws) { return false; }
    let token = cursor.value.owner.tokens[cursor.value.index];
    if token.kind != goose_wire_model::MAP && token.kind != goose_wire_model::STRUCT && token.kind != goose_wire_model::VARIANT_STRUCT {
        return goose_wire_decode::mismatch_value(cursor, ws, goose_wire_model::MAP, token.kind);
    }
    if token.c > ws.limits.members {
        return goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.LimitExceeded, "captured member count exceeded");
    }
    let start = ws.indices.len;
    var reserved: u64 = 0;
    defer {
        ws.indices.resize(start, 0);
        goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, reserved, 0);
    }
    var key = cursor.value.index + 1;
    while key < token.next {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let name = cursor.value.owner.tokens[key];
        if name.kind != goose_wire_model::TEXT {
            return goose_wire_decode::mismatch_value(cursor, ws, goose_wire_model::TEXT, name.kind);
        }
        if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0) { return false; }
        reserved += 4;
        ws.indices.push(key);
        key = cursor.value.owner.tokens[name.next].next;
    }
    return goose_wire_name_index::check(cursor.value.owner, ws, start, ws.indices.len, 0);
}
// Call only after validate has established the published named-map scope.
// Keeping workspace out of the getter makes its transient source provenance
// precise: a document name cannot alias a workspace diagnostic path.
fn validated_name(cursor: goose_wire_decode::Cursor, key: u32) -> const u8[:] {
    let token = cursor.value.owner.tokens[key];
    return cursor.value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn retained_name<Failure>(cursor: goose_wire_decode::Cursor, key: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_borrowed::BorrowedText {
    let value = goose_wire_tape::ValueRef { cursor.value.owner, cursor.value.epoch, key };
    match cursor.borrowing {
        None => { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "borrowed capture requires caller-owned retention"); Failure(); },
        Input binding => {
            let retained, ok = goose_wire_borrowed::retain(value, goose_wire_model::TEXT, binding.lease, binding.owner, ws, binding.base_offset);
            if !ok { Failure(); }
            return goose_wire_borrowed::BorrowedText { retained };
        },
        Retained binding => {
            let retained, ok = goose_wire_borrowed::retain_only(value, goose_wire_model::TEXT, binding.owner, ws);
            if !ok { Failure(); }
            return goose_wire_borrowed::BorrowedText { retained };
        },
    }
}
fn frozen<Failure>(cursor: goose_wire_decode::Cursor, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_value::FrozenValue {
    return goose_wire_value::materialize_into(goose_wire_tape::ValueRef { cursor.value.owner, cursor.value.epoch, index }, ws, Failure);
}
fn owned_name_bytes<Failure>(cursor: goose_wire_decode::Cursor, key: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> u8[>..] {
    let bytes = validated_name(cursor, key);
    if !goose_wire_workspace::reserve_result(ws, bytes.len as u64, 0) { Failure(); }
    var acquired_text: u64 = 0;
    fn failed() {
        if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText, acquired_text, true, 0) ||
           !goose_wire_workspace::release_result(ws, bytes.len as u64, 0) { Failure(); }
        Failure();
    }
    var result: u8[>..] = [];
    goose_wire_value::append_materialized(result, bytes, true, acquired_text, ws, failed);
    return result;
}
fn owned_key<Failure>(cursor: goose_wire_decode::Cursor, key: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Text {
    return goose_wire_model::Text { bytes: owned_name_bytes(cursor, key, ws, Failure) };
}
fn owned_entry<Failure>(cursor: goose_wire_decode::Cursor, key: u32, index: u32, ordinal: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue> {
    let saved = acquisitions(ws);
    fn failed() {
        if !release_acquisitions(ws, saved) { Failure(); }
        Failure();
    }
    let mark = ws.path.len;
    {
        let bytes = validated_name(cursor, key);
        if !push_key(ws, ordinal, bytes) { failed(); }
    }
    defer pop_key(ws, mark);
    if !goose_wire_workspace::reserve_result(ws, storage_size(goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue> {
        goose_wire_model::Text { [] }, goose_wire_value::FrozenValue { goose_wire_model::Domain.Model, goose_wire_model::Format.Model, 0, false, [], [], [] }
    }), 0) { failed(); }
    return goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue> {
        key: owned_key(cursor, key, ws, failed), value: frozen(cursor, index, ws, failed)
    };
}
// Construct the entry directly into the unpublished bag. The surrounding
// read owns the retention checkpoint; this scope owns just the key path.
fn borrowed_entry<Failure>(cursor: goose_wire_decode::Cursor, key: u32, index: u32, ordinal: u64,
                           ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue> {
    let mark = ws.path.len;
    if !push_key(ws, ordinal, validated_name(cursor, key)) { Failure(); }
    defer pop_key(ws, mark);
    let retained = retained_name(cursor, key, ws, Failure);
    if !goose_wire_workspace::reserve_result(ws, storage_size(goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue> {
        retained, goose_wire_value::FrozenValue { goose_wire_model::Domain.Model, goose_wire_model::Format.Model, 0, false, [], [], [] }
    }), 0) { Failure(); }
    return goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue> {
        key: retained, value: frozen(cursor, index, ws, Failure)
    };
}
// Match returns 0xFFFFFFFF for a residual member. The reserved 0xFFFFFFFE
// identity (for example an internal enum tag) is known and is never captured.
fn read_owned<Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> OwnedMembers {
    if !validate(cursor, ws) { Failure(); }
    let saved = acquisitions(ws);
    fn failed() {
        if !release_acquisitions(ws, saved) { Failure(); }
        Failure();
    }
    var entries: goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue>[>..] = [];
    let end = cursor.value.owner.tokens[cursor.value.index].next;
    var key = cursor.value.index + 1;
    var ordinal: u64 = 0;
    while key < end {
        let bytes = validated_name(cursor, key);
        let field = Match(bytes, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        let index = cursor.value.owner.tokens[key].next;
        if field == 0xFFFFFFFF { entries.push(owned_entry(cursor, key, index, ordinal, ws, failed)); }
        key = cursor.value.owner.tokens[index].next;
        ordinal++;
    }
    return OwnedMembers { entries: entries };
}
fn read_borrowed<Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> BorrowedMembers {
    if !validate(cursor, ws) { Failure(); }
    let saved = acquisitions(ws);
    let retention, opened = goose_wire_borrowed::checkpoint(cursor.borrowing, ws);
    if !opened { Failure(); }
    var retention_live = true;
    fn failed() {
        if retention_live {
            retention_live = false;
            if !release_retained_acquisitions(cursor.borrowing, retention, ws, saved) { Failure(); }
        }
        Failure();
    }
    var entries: goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue>[>..] = [];
    let end = cursor.value.owner.tokens[cursor.value.index].next;
    var key = cursor.value.index + 1;
    var ordinal: u64 = 0;
    while key < end {
        let bytes = validated_name(cursor, key);
        let field = Match(bytes, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        let index = cursor.value.owner.tokens[key].next;
        if field == 0xFFFFFFFF { entries.push(borrowed_entry(cursor, key, index, ordinal, ws, failed)); }
        key = cursor.value.owner.tokens[index].next;
        ordinal++;
    }
    if !goose_wire_borrowed::commit(cursor.borrowing, retention, ws) { failed(); }
    retention_live = false;
    return BorrowedMembers { entries: entries };
}
fn read_owned_residual<B, Claimed, Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: const B[:]) -> OwnedMembers {
    if !validate(cursor, ws) { Failure(); }
    let saved = acquisitions(ws);
    fn failed() {
        if !release_acquisitions(ws, saved) { Failure(); }
        Failure();
    }
    var entries: goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue>[>..] = [];
    for row, ordinal in bag {
        if !goose_wire_workspace::work(ws, 1, 0) { failed(); }
        let claimed = Claimed(ordinal as u32, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        if claimed { continue; }
        let bytes = validated_name(cursor, row.key);
        let field = Match(bytes, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        if field == 0xFFFFFFFF { entries.push(owned_entry(cursor, row.key, row.value, ordinal as u64, ws, failed)); }
    }
    return OwnedMembers { entries: entries };
}
fn read_borrowed_residual<B, Claimed, Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: const B[:]) -> BorrowedMembers {
    if !validate(cursor, ws) { Failure(); }
    let saved = acquisitions(ws);
    let retention, opened = goose_wire_borrowed::checkpoint(cursor.borrowing, ws);
    if !opened { Failure(); }
    var retention_live = true;
    fn failed() {
        if retention_live {
            retention_live = false;
            if !release_retained_acquisitions(cursor.borrowing, retention, ws, saved) { Failure(); }
        }
        Failure();
    }
    var entries: goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue>[>..] = [];
    for row, ordinal in bag {
        if !goose_wire_workspace::work(ws, 1, 0) { failed(); }
        let claimed = Claimed(ordinal as u32, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        if claimed { continue; }
        let bytes = validated_name(cursor, row.key);
        let field = Match(bytes, ws);
        if ws.error.category != goose_wire_error::Category.None { failed(); }
        if field == 0xFFFFFFFF { entries.push(borrowed_entry(cursor, row.key, row.value, ordinal as u64, ws, failed)); }
    }
    if !goose_wire_borrowed::commit(cursor.borrowing, retention, ws) { failed(); }
    retention_live = false;
    return BorrowedMembers { entries: entries };
}

fn release_names(names: OutputNames&, ws: goose_wire_workspace::DecodeWorkspace&) {
    let size = storage_size(NameNode { OutputName.Known { "" } });
    assert(goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
        names.nodes.len as u64 * size, 0));
}
fn output_name(entry: const goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue>&) -> OutputName {
    return OutputName.Known { entry.key.bytes };
}
fn output_name(entry: const goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue>&) -> OutputName {
    return OutputName.Borrowed { entry.key };
}
fn name_view(name: OutputName, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    match name {
        Known value => { return value.bytes, true; },
        Borrowed value => { return goose_wire_borrowed::text(value.value, ws); },
    }
}
fn admit_output_name(names: OutputNames&, candidate: OutputName, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, valid = name_view(candidate, ws);
    if !valid { return false; }
    var path = goose_wire_avl::Path {};
    var id = names.root;
    while id != 0 {
        let other, readable = name_view(names.nodes[id - 1].name, ws);
        if !readable { return false; }
        let order, ok = goose_wire_avl::compare(bytes, other, ws, 0);
        if !ok { return false; }
        if order == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "captured output member collides with another emitted name"); }
        goose_wire_avl::descend(path, id, order > 0);
        id = if order > 0 { names.nodes[id - 1].right } else { names.nodes[id - 1].left };
    }
    let node = NameNode { candidate };
    if !goose_wire_workspace::admit_extent(ws, names.nodes.len as u64, 1, 0xFFFFFFFF, 0, "captured name index exceeded") ||
       !goose_wire_workspace::key_work(ws, path.parents.len as u64, 0) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, storage_size(node), 0) { return false; }
    names.nodes.push(node);
    names.root = goose_wire_avl::attach(names.nodes, path);
    return true;
}
fn admit_name(names: OutputNames&, candidate: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return admit_output_name(names, OutputName.Known { candidate }, ws);
}
fn admit_entry_name<T>(names: OutputNames&, entry: const T&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return admit_output_name(names, output_name(entry), ws);
}
// One resumable replay step: opens a compound or emits one scalar/span and its
// optional identity. The caller owns the depth stack and close operations.
fn emit_token<E>(document: E&, ws: goose_wire_workspace::DecodeWorkspace&, source: const goose_wire_value::FrozenValue&,
                 index: u32, annotation: i64&) -> bool {
    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
    if index >= source.tokens.len as u32 || annotation < 0 || annotation > source.annotations.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured replay position is invalid");
    }
    let token = source.tokens[index];
    if token.next <= index || token.next > source.tokens.len as u32 ||
       (!goose_wire_model::compound(token.kind) && token.next != index + 1) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured token range is invalid");
    }
    let position = goose_wire_encode::position(document);
    if goose_wire_model::compound(token.kind) {
        if !goose_wire_encode::begin_compound(document, ws, token.kind, true, token.c, token.a) { return false; }
    } else if goose_wire_tape::text_kind(token.kind) {
        if token.a > source.bytes.len as u64 || token.b > source.bytes.len as u64 - token.a {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured byte span is invalid");
        }
        let bytes = source.bytes[(token.a as i64)..((token.a + token.b) as i64)];
        if token.kind == goose_wire_model::DECIMAL {
            if !goose_wire_encode::decimal(document, ws, bytes) { return false; }
        } else if token.kind == goose_wire_model::EXTENSION {
            if !goose_wire_encode::extension(document, ws, token.flags as! i8, bytes) { return false; }
        } else if !goose_wire_encode::span(document, ws, token.kind, bytes) { return false; }
    } else if token.kind == goose_wire_model::SIMPLE {
        if !goose_wire_encode::simple(document, ws, token.a) { return false; }
    } else if !replay_scalar(document, ws, token.kind, token.a, token.b) { return false; }
    if annotation < source.annotations.len {
        let names = source.annotations[annotation];
        if names.token < index {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured annotation cursor is stale");
        }
        if names.token == index {
            if !goose_wire_model::within(names.type_offset, names.type_length, source.bytes.len as u64) ||
               !goose_wire_model::within(names.variant_offset, names.variant_length, source.bytes.len as u64) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured identity span is invalid");
            }
            if !goose_wire_encode::identity(document, ws, position,
                source.bytes[(names.type_offset as i64)..((names.type_offset + names.type_length) as i64)],
                source.bytes[(names.variant_offset as i64)..((names.variant_offset + names.variant_length) as i64)]) { return false; }
            annotation++;
        }
    }
    return true;
}
// Replay the existing retained tree directly into the selected backend. Only a
// depth-bounded end-index stack is scratch; no second tape is manufactured.
fn replay<E>(document: E&, ws: goose_wire_workspace::DecodeWorkspace&, source: const goose_wire_value::FrozenValue&) -> bool {
    if source.tokens.len == 0 || source.tokens[0].next != source.tokens.len as u32 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured value has no complete root");
    }
    var ends: u32[>..] = [];
    var reserved: u64 = 0;
    defer ws.accounting.scratch_bytes -= reserved;
    var annotation: i64 = 0;
    for token, index in source.tokens {
        if token.next <= index as u32 || token.next > source.tokens.len as u32 ||
           (ends.len != 0 && token.next > ends[ends.len - 1]) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "captured token range is invalid");
        }
        if goose_wire_model::compound(token.kind) {
            if ends.len as u64 >= ws.limits.depth {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "captured replay depth exceeded");
            }
            if !goose_wire_workspace::reserve(ws, 4, 0) { return false; }
            reserved += 4;
            ends.push(token.next);
        }
        if !emit_token(document, ws, source, index as u32, annotation) { return false; }
        while ends.len != 0 && ends[ends.len - 1] == index as u32 + 1 {
            if !goose_wire_encode::end_compound(document, ws) { return false; }
            ends.resize(ends.len - 1, 0);
            reserved -= 4;
            ws.accounting.scratch_bytes -= 4;
        }
    }
    return true;
}
fn replay_scalar<E>(document: E&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64, b: u64) -> bool {
    return goose_wire_encode::scalar(document, ws, kind, a, b);
}
fn replay_scalar(document: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64, b: u64) -> bool {
    return goose_wire_encode::scalar(document, ws, if kind == goose_wire_model::NULL { goose_wire_model::UNIT } else { kind }, a, b);
}
fn key(entry: const goose_wire_value::Entry<goose_wire_model::Text, goose_wire_value::FrozenValue>&, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return entry.key.bytes, true;
}
fn key(entry: const goose_wire_value::Entry<goose_wire_borrowed::BorrowedText, goose_wire_value::FrozenValue>&, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return goose_wire_borrowed::text(entry.key, ws);
}
fn push_key(ws: goose_wire_workspace::DecodeWorkspace&, ordinal: u64, name: const u8[:]) -> bool {
    var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, ordinal };
    if !goose_wire_workspace::work(ws, min(name.len, 64) as u64 + 1, 0) { return false; }
    goose_wire_error::set_excerpt(segment, name);
    if ws.path.len as u64 >= ws.limits.depth {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "capture diagnostic path depth exceeded");
    }
    if !goose_wire_workspace::reserve(ws, storage_size(segment), 0) { return false; }
    ws.path.push(segment);
    return true;
}
fn pop_key(ws: goose_wire_workspace::DecodeWorkspace&, mark: i64) {
    while ws.path.len > mark {
        ws.accounting.scratch_bytes -= storage_size(ws.path[ws.path.len - 1]);
        ws.path.resize(ws.path.len - 1, goose_wire_error::Segment { goose_wire_error::SegmentKind.Key });
    }
}
fn entry_path<T>(entry: const T&, ordinal: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, ok = key(entry, ws);
    return ok && push_key(ws, ordinal, bytes);
}
fn emit_entry<E, T>(document: E&, ws: goose_wire_workspace::DecodeWorkspace&, entry: const T&, ordinal: u64) -> bool {
    let mark = ws.path.len;
    if !entry_path(entry, ordinal, ws) { return false; }
    defer pop_key(ws, mark);
    {
        let bytes, ok = key(entry, ws);
        if !ok || !goose_wire_encode::text(document, ws, bytes) { return false; }
    }
    return replay(document, ws, entry.value);
}
fn admit_members<B>(ws: goose_wire_workspace::DecodeWorkspace&, bag: const B&, names: OutputNames&) -> bool {
    for &entry, ordinal in bag.entries {
        let mark = ws.path.len;
        if !entry_path(entry, ordinal as u64, ws) { return false; }
        defer pop_key(ws, mark);
        if !admit_entry_name(names, entry, ws) { return false; }
    }
    return true;
}
fn emit_members<E, B>(document: E&, ws: goose_wire_workspace::DecodeWorkspace&, bag: const B&, names: OutputNames&) -> bool {
    if !admit_members(ws, bag, names) { return false; }
    for &entry, ordinal in bag.entries {
        if !emit_entry(document, ws, entry, ordinal as u64) { return false; }
    }
    return true;
}
fn unclaimed(name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {
    return 0xFFFFFFFF;
}
