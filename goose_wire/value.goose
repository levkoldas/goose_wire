namespace goose_wire_value;
import std;
import model;
import error;
import workspace;
import tape;
import name_index;
import cbor_keys;

// Frozen entries obey Goose declaration-order placement for variable keys and
// values. This is an ordered map model, not a host dictionary's equality policy.
struct Entry<K, V> { key: K, value: V }
struct OrderedMap<K, V> { entries: Entry<K, V>[] }
struct ModelTape { root: goose_wire_tape::ValueRef }
struct WireTape { root: goose_wire_tape::ValueRef }
fn model_view(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> ModelTape, bool {
    if !goose_wire_tape::valid(value) || value.owner.domain != goose_wire_model::Domain.Model {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected a published model tape");
        return ModelTape { value }, false;
    }
    return ModelTape { value }, true;
}
fn wire_view(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> WireTape, bool {
    if !goose_wire_tape::valid(value) || value.owner.domain != goose_wire_model::Domain.Wire {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected a published wire tape");
        return WireTape { value }, false;
    }
    return WireTape { value }, true;
}
// Materialized values are legal frozen inline owners, unlike root workspaces.
// They contain exactly the selected subtree, with relative next indices.
struct FrozenValue {
    domain: goose_wire_model::Domain,
    format: goose_wire_model::Format,
    profile: u64,
    model_human_readable: bool,
    tokens: const goose_wire_model::Token[],
    bytes: const u8[],
    annotations: const goose_wire_tape::Annotation[]
}
enum Materialized { Value { value: FrozenValue }, Error { error: goose_wire_error::Error } }
fn annotation_start(value: goose_wire_tape::ValueRef) -> i64 {
    var low: i64 = 0;
    var high = value.owner.annotations.len;
    while low < high {
        let middle = low + (high - low) / 2;
        if value.owner.annotations[middle].token < value.index { low = middle + 1; } else { high = middle; }
    }
    return low;
}
fn materialized_tokens<Failure>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Token[>..] {
    var result: goose_wire_model::Token[>..] = [];
    var offset: u64 = 0;
    var annotation = annotation_start(value);
    let end = value.owner.tokens[value.index].next;
    for index in value.index..end {
        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }
        var token = value.owner.tokens[index];
        token.next -= value.index;
        if goose_wire_tape::text_kind(token.kind) { token.a = offset; offset += token.b; }
        result.push(token);
        if annotation < value.owner.annotations.len && value.owner.annotations[annotation].token == index {
            let names = value.owner.annotations[annotation];
            offset += names.type_length + names.variant_length;
            annotation++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { Failure(); }
    }
    return result;
}
fn append_materialized<Failure>(result: u8[>..]&, bytes: const u8[:], text: bool,
                                acquired_text: u64&, ws: goose_wire_workspace::DecodeWorkspace&) {
    var at: i64 = 0;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::work(ws, count, 0) { Failure(); }
        if text {
            if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DecodedText, count, true, 0) { Failure(); }
            acquired_text += count;
        }
        // Grow-only final-destination append copies only this bounded span;
        // it does not geometrically relocate a previously built prefix.
        result.append(bytes[at..end]);
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { Failure(); }
    }
}
fn materialized_bytes<Failure>(value: goose_wire_tape::ValueRef, acquired_text: u64&,
                               ws: goose_wire_workspace::DecodeWorkspace&) -> u8[>..] {
    var result: u8[>..] = [];
    var annotation = annotation_start(value);
    let end = value.owner.tokens[value.index].next;
    for index in value.index..end {
        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }
        let token = value.owner.tokens[index];
        if goose_wire_tape::text_kind(token.kind) {
            append_materialized(result, value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)], token.kind == goose_wire_model::TEXT, acquired_text, ws, Failure);
        }
        if annotation < value.owner.annotations.len && value.owner.annotations[annotation].token == index {
            let names = value.owner.annotations[annotation];
            append_materialized(result, value.owner.bytes[(names.type_offset as i64)..((names.type_offset + names.type_length) as i64)], false, acquired_text, ws, Failure);
            append_materialized(result, value.owner.bytes[(names.variant_offset as i64)..((names.variant_offset + names.variant_length) as i64)], false, acquired_text, ws, Failure);
            annotation++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { Failure(); }
    }
    return result;
}
fn materialized_annotations<Failure>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_tape::Annotation[>..] {
    var result: goose_wire_tape::Annotation[>..] = [];
    var offset: u64 = 0;
    var annotation = annotation_start(value);
    let end = value.owner.tokens[value.index].next;
    for index in value.index..end {
        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }
        let token = value.owner.tokens[index];
        if goose_wire_tape::text_kind(token.kind) { offset += token.b; }
        if annotation < value.owner.annotations.len && value.owner.annotations[annotation].token == index {
            var names = value.owner.annotations[annotation];
            names.token -= value.index;
            names.type_offset = offset;
            offset += names.type_length;
            names.variant_offset = offset;
            offset += names.variant_length;
            result.push(names);
            annotation++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { Failure(); }
    }
    return result;
}
fn add_size(ws: goose_wire_workspace::DecodeWorkspace&, size: u64&, bytes: u64) -> bool {
    if !goose_wire_model::within(ws.accounting.result_bytes, size, ws.limits.result_bytes) ||
       bytes > ws.limits.result_bytes - ws.accounting.result_bytes - size {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "materialized value budget exceeded");
    }
    size += bytes;
    return true;
}
// Forward this result directly into its final field; extracting an already
// built FrozenValue from a variable ownership aggregate would require a copy.
fn materialize_into<Failure>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> FrozenValue {
    if !goose_wire_tape::valid(value) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot materialize a stale value");
        Failure();
    }
    let end = value.owner.tokens[value.index].next;
    var annotation = annotation_start(value);
    var size: u64 = 0;
    for index in value.index..end {
        if !goose_wire_workspace::work(ws, 1, 0) || !add_size(ws, size, 32) { Failure(); }
        let token = value.owner.tokens[index];
        if goose_wire_tape::text_kind(token.kind) && !add_size(ws, size, token.b) { Failure(); }
        if annotation < value.owner.annotations.len && value.owner.annotations[annotation].token == index {
            let names = value.owner.annotations[annotation];
            if !add_size(ws, size, 40) || !add_size(ws, size, names.type_length) || !add_size(ws, size, names.variant_length) {
                Failure();
            }
            annotation++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { Failure(); }
    }
    let count = (end - value.index) as u64;
    if !goose_wire_model::within(ws.accounting.tokens, count, 0xFFFFFFFFFFFFFFFF) ||
       !goose_wire_model::within(if value.owner.domain == goose_wire_model::Domain.Model { ws.accounting.model_tokens } else { ws.accounting.wire_tokens }, count, 0xFFFFFFFFFFFFFFFF) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "materialized token accounting exhausted");
        Failure();
    }
    if !goose_wire_workspace::reserve_result(ws, size, 0) {
        Failure();
    }
    if !goose_wire_workspace::retain_tokens(ws, count, 0) {
        goose_wire_workspace::release_result(ws, size, 0);
        Failure();
    }
    var acquired_text: u64 = 0;
    fn failure() {
        // Releases never perform work or cancellation probes. Cleanup remains
        // shared by direct constructors and the public owned error outcome.
        goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText, acquired_text, true, 0);
        goose_wire_workspace::release_tokens(ws, count, 0);
        goose_wire_workspace::release_result(ws, size, 0);
        Failure();
    }
    ws.accounting.tokens += count;
    if value.owner.domain == goose_wire_model::Domain.Model { ws.accounting.model_tokens += count; }
    else { ws.accounting.wire_tokens += count; }
    // Forward builders into final fields; a failure unwinds the provisional
    // native value through its caller's result channel, with no staging copy.
    return FrozenValue {
        domain: value.owner.domain, format: value.owner.format, profile: value.owner.profile,
        model_human_readable: value.owner.model_human_readable,
        tokens: materialized_tokens(value, ws, failure), bytes: materialized_bytes(value, acquired_text, ws, failure),
        annotations: materialized_annotations(value, ws, failure)
    };
}
fn materialize(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> Materialized.. {
    fn failure() {
        return Materialized.Error { error: copy(ws.error) } from materialize;
    }
    return Materialized.Value { value: materialize_into(value, ws, failure) };
}

fn append_frozen_span(value: FrozenValue&, document: goose_wire_tape::DocumentOwner&,
                     ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, length: u64, text: bool) -> bool {
    if offset != document.bytes.len as u64 || offset > value.bytes.len as u64 ||
       length > value.bytes.len as u64 - offset {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "frozen byte spans are not in canonical materialization order");
    }
    return goose_wire_tape::append_bytes(document, ws, value.bytes[(offset as i64)..((offset + length) as i64)], 0, text);
}
// Explicit owning-value replay, O(tokens + bytes + annotations) time/space.
// A frozen snapshot has no dependency on the source document's epoch (§20).
fn load(value: FrozenValue&, document: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_workspace::begin(ws, value.format, limits, value.profile) { return false; }
    document.model_human_readable = value.model_human_readable;
    if !goose_wire_tape::begin(document, ws, value.domain, value.profile) { return false; }
    if !goose_wire_tape::admit_replay(value.tokens, ws) { return false; }
    var annotation: i64 = 0;
    for token, index in value.tokens {
        if goose_wire_tape::text_kind(token.kind) &&
           !append_frozen_span(value, document, ws, token.a, token.b, token.kind == goose_wire_model::TEXT) { return false; }
        if !goose_wire_tape::append(document, ws, token) { return false; }
        if annotation < value.annotations.len && value.annotations[annotation].token == index as u32 {
            let names = value.annotations[annotation];
            if !append_frozen_span(value, document, ws, names.type_offset, names.type_length, false) ||
               !append_frozen_span(value, document, ws, names.variant_offset, names.variant_length, false) ||
               !goose_wire_tape::annotate(document, ws, names) { return false; }
            annotation++;
        }
    }
    if document.bytes.len != value.bytes.len || annotation != value.annotations.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "frozen byte arena has unreferenced data or unordered annotations");
    }
    if !goose_wire_tape::finalize(document, ws) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}

// Optional text-key accelerator. The tape remains an ordered map, including
// duplicate model entries; this index returns the first observed matching key.
// Compound/non-text keys remain available through ordinary ordered iteration.
root struct TextIndex {
    source: goose_wire_tape::ValueRef,
    keys: u32[>..<] = [],
    built: bool = false,
    billing_workspace: u64 = 0,
    billing_generation: u64 = 0,
    billed_bytes: u64 = 0
}
fn reset_index(index: TextIndex&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if index.billing_workspace == ws.identity && index.billing_generation == ws.generation {
        if !goose_wire_workspace::release_result(ws, index.billed_bytes, 0) ||
           !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, index.billed_bytes, true, 0) { return false; }
    }
    index.keys.resize(0, 0);
    index.built = false;
    index.billing_workspace = 0;
    index.billing_generation = 0;
    index.billed_bytes = 0;
    return true;
}
fn index_order(index: TextIndex&, left: u32, right: u32,
               ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    let order, compared = goose_wire_name_index::compare(index.source.owner, left, right, ws, 0);
    if !compared || order != 0 { return order, compared; }
    // Total-order ties by original token position without changing tape order.
    return if left < right { -1 } else if left > right { 1 } else { 0 }, true;
}
fn index_sift(index: TextIndex&, root: i64, count: i64,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var at = root;
    while at < count / 2 {
        var child = at * 2 + 1;
        if child + 1 < count {
            let order, compared = index_order(index, index.keys[child], index.keys[child + 1], ws);
            if !compared { return false; }
            if order < 0 { child++; }
        }
        let order, compared = index_order(index, index.keys[at], index.keys[child], ws);
        if !compared { return false; }
        if order >= 0 { return true; }
        let prior = index.keys[at]; index.keys[at] = index.keys[child]; index.keys[child] = prior;
        at = child;
    }
    return true;
}
fn build_index(index: TextIndex&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, readable = goose_wire_tape::read(index.source, ws);
    if !readable { return false; }
    if index.built || index.keys.len != 0 || index.billed_bytes != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "text index must be reset before rebuilding");
    }
    if !goose_wire_model::associative(token.kind) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "text index requires a map");
    }
    // Preflight kinds before any index allocation. No coercion or key dropping.
    var child = index.source.index + 1;
    for _ in token.c {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let key = index.source.owner.tokens[child];
        if key.kind != goose_wire_model::TEXT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "text index does not reinterpret non-text map keys");
        }
        child = index.source.owner.tokens[key.next].next;
    }
    let amount = token.c * 4; // Published map counts are bounded by u32 tokens.
    if amount != 0 {
        if !goose_wire_workspace::reserve_result(ws, amount, 0) { return false; }
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, amount, true, 0) {
            goose_wire_workspace::release_result(ws, amount, 0);
            return false;
        }
    }
    index.billing_workspace = ws.identity;
    index.billing_generation = ws.generation;
    index.billed_bytes = amount;
    index.keys.resize(token.c as i64, 0);
    child = index.source.index + 1;
    for position in token.c as i64 {
        if !goose_wire_workspace::key_work(ws, 1, 0) {
            reset_index(index, ws);
            return false;
        }
        index.keys[position] = child;
        child = index.source.owner.tokens[index.source.owner.tokens[child].next].next;
    }
    // In-place heapsort needs no second root-sized index or unbounded stack.
    var start = index.keys.len / 2;
    while start != 0 {
        start--;
        if !index_sift(index, start, index.keys.len, ws) { reset_index(index, ws); return false; }
    }
    var end = index.keys.len;
    while end > 1 {
        end--;
        let prior = index.keys[0]; index.keys[0] = index.keys[end]; index.keys[end] = prior;
        if !index_sift(index, 0, end, ws) { reset_index(index, ws); return false; }
    }
    index.built = true;
    return true;
}
fn lookup(index: TextIndex&, name: const u8[:],
          ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_tape::ValueRef, bool {
    if !index.built || !goose_wire_tape::valid(index.source) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "text index is unbuilt or its document epoch expired");
        return index.source, false;
    }
    var low: i64 = 0; var high = index.keys.len;
    while low < high {
        let middle = low + (high - low) / 2;
        let key = goose_wire_tape::ValueRef { index.source.owner, index.source.epoch, index.keys[middle] };
        let bytes, readable = goose_wire_tape::bytes(key, ws);
        if !readable { return index.source, false; }
        let order, compared = goose_wire_cbor_keys::bytes_compare(bytes, name, ws);
        if !compared { return index.source, false; }
        if order < 0 { low = middle + 1; } else { high = middle; }
    }
    if low == index.keys.len { return index.source, false; }
    let key = goose_wire_tape::ValueRef { index.source.owner, index.source.epoch, index.keys[low] };
    let bytes, readable = goose_wire_tape::bytes(key, ws);
    if !readable { return index.source, false; }
    let order, compared = goose_wire_cbor_keys::bytes_compare(bytes, name, ws);
    if !compared || order != 0 { return index.source, false; }
    return goose_wire_tape::ValueRef { index.source.owner, index.source.epoch, index.source.owner.tokens[key.index].next }, true;
}
