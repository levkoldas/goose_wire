namespace goose_wire_tape;
import std;
import model;
import error;
import workspace;
import unicode;
import number;

// Exact wire validations performed by the parser. Publication separately
// guarantees a valid token tree and scalar domains; Model has no wire syntax.
let VALID_SYNTAX: u32 = 1;
let VALID_UTF8: u32 = 2;
let VALID_DUPLICATE_KEYS: u32 = 4;

// Rare typed identities live off-tape so ordinary wire records stay 32 bytes.
struct Annotation {
    token: u32,
    type_offset: u64 = 0,
    type_length: u64 = 0,
    variant_offset: u64 = 0,
    variant_length: u64 = 0,
    field_id: u32 = 0
}
// Source ranges are owned metadata, not copies of the accepted wire bytes.
// End is exclusive, including a container's closing delimiter when present.
struct SourceSpan { start: u64 = 0, end: u64 = 0 }
// Acquired text runs, not inferred token spans (tokens may alias/reorder spans).
// Prefix totals make arbitrary tail rollback bounded by a binary search.
struct TextRegion { start: u64, end: u64, prior: u64 }
enum Storage { Result, Scratch }
root struct DocumentOwner {
    tokens: goose_wire_model::Token[>..<] = [],
    bytes: u8[>..<] = [],
    annotations: Annotation[>..<] = [],
    spans: SourceSpan[>..<] = [],
    text_regions: TextRegion[>..<] = [],
    decoded_text_bytes: u64 = 0,
    source_length: u64 = 0,
    // Historical source provenance, not a document ID or borrowing authority.
    // Ordinary owned parses/materialized copies have no source lease (zero).
    source_identity: u64 = 0,
    source_epoch: u64 = 0,
    source_base: u64 = 0,
    billing_workspace: u64 = 0,
    billing_generation: u64 = 0,
    billed_bytes: u64 = 0,
    billed_tokens: u64 = 0,
    storage: Storage = Storage.Result,
    identity: u64 = goose_wire_model::issue_identity(),
    epoch: u64 = 0,
    retired: bool = false,
    published: bool = false,
    domain: goose_wire_model::Domain = goose_wire_model::Domain.Wire,
    format: goose_wire_model::Format = goose_wire_model::Format.Model,
    profile: u64 = 0,
    // Recorder configuration, independent of the last parsed wire format.
    model_human_readable: bool = false,
    recording_target: goose_wire_model::Format = goose_wire_model::Format.Model,
    validation_flags: u32 = 0,
    max_depth: u32 = 0
}
struct ValueRef { owner: DocumentOwner&, epoch: u64, index: u32 }
struct Iterator { value: ValueRef, next: u32, remaining: u64 }

fn invalidate(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    owner.published = false;
    if owner.retired || owner.identity == 0 || owner.epoch == 0xFFFFFFFFFFFFFFFF {
        owner.retired = true;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "document epoch exhausted");
    }
    owner.epoch++;
    return true;
}
fn reset(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Retirement forbids reuse, not cleanup. Invalidate all views first,
    // then release the same live reservations even at the last epoch.
    let advanced = invalidate(owner, ws);
    if owner.billing_workspace == ws.identity && owner.billing_generation == ws.generation {
        if !release_owner(owner, ws, owner.billed_bytes, 0) ||
           !goose_wire_workspace::release_tokens(ws, owner.billed_tokens, 0) ||
           !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText,
               owner.decoded_text_bytes, owner.storage == Storage.Result, 0) { return false; }
    }
    owner.billing_workspace = 0;
    owner.billing_generation = 0;
    owner.billed_bytes = 0;
    owner.billed_tokens = 0;
    owner.decoded_text_bytes = 0;
    owner.text_regions.resize(0, TextRegion { 0, 0, 0 });
    owner.tokens.resize(0, goose_wire_model::Token { 0 });
    owner.bytes.resize(0, 0);
    owner.annotations.resize(0, Annotation { 0 });
    owner.spans.resize(0, SourceSpan {});
    owner.source_length = 0;
    owner.source_identity = 0;
    owner.source_epoch = 0;
    owner.source_base = 0;
    owner.validation_flags = 0;
    owner.max_depth = 0;
    return advanced;
}
fn begin(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         domain: goose_wire_model::Domain, profile: u64, storage: Storage = Storage.Result) -> bool {
    if !reset(owner, ws) { return false; }
    owner.billing_workspace = ws.identity;
    owner.billing_generation = ws.generation;
    owner.storage = storage;
    owner.domain = domain;
    owner.format = ws.format;
    owner.profile = profile;
    return true;
}
// Bind only at the real lease boundary, after begin and before any input/token.
// The caller snapshots the actual InputLease/SourceLease identity and epoch.
fn bind_source(owner: DocumentOwner&, identity: u64, epoch: u64, base: u64,
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if identity == 0 || owner.published || owner.retired ||
       owner.billing_workspace != ws.identity || owner.billing_generation != ws.generation ||
       owner.tokens.len != 0 || owner.spans.len != 0 || owner.source_length != 0 ||
       owner.source_identity != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, base, "source binding requires a fresh document builder and live lease identity");
    }
    owner.source_identity = identity;
    owner.source_epoch = epoch;
    owner.source_base = base;
    return true;
}
fn reserve_owner(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if owner.billing_workspace != ws.identity || owner.billing_generation != ws.generation {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "document builder belongs to another operation");
    }
    return if owner.storage == Storage.Scratch { goose_wire_workspace::reserve(ws, amount, offset) }
        else { goose_wire_workspace::reserve_result(ws, amount, offset) };
}
fn release_owner(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    return if owner.storage == Storage.Scratch { goose_wire_workspace::release_scratch(ws, amount, offset) }
        else { goose_wire_workspace::release_result(ws, amount, offset) };
}
fn admit_token_count(current: u64, additional: u64, ws: goose_wire_workspace::DecodeWorkspace&,
                     offset: u64) -> bool {
    return goose_wire_workspace::admit_extent(ws, current, additional, 0xFFFFFFFF, offset, "document token index exceeded");
}
fn admit_byte_count(current: u64, additional: u64, ws: goose_wire_workspace::DecodeWorkspace&,
                    offset: u64) -> bool {
    return goose_wire_workspace::admit_native_bytes(ws, current, additional, offset);
}
// A schema-directed reader can produce model tokens, but unlike a recorder
// it must still account for and publish one source interval per token.
fn has_source_spans(owner: DocumentOwner&) -> bool {
    owner.domain == goose_wire_model::Domain.Wire || owner.format != goose_wire_model::Format.Model || owner.spans.len != 0
}
fn append(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          token: goose_wire_model::Token, source: SourceSpan = SourceSpan {}) -> bool {
    if owner.published || owner.retired {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, token.c, "cannot edit a published document");
    }
    let has_source = has_source_spans(owner);
    let amount: u64 = if has_source { 48 } else { 32 };
    if source.start > source.end || (has_source && owner.spans.len != owner.tokens.len) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.start, "invalid source span append");
    }
    if !admit_token_count(owner.tokens.len as u64, 1, ws, token.c) { return false; }
    if !goose_wire_workspace::work(ws, 1, token.c) ||
       !reserve_owner(owner, ws, amount, token.c) { return false; }
    if !goose_wire_workspace::retain_tokens(ws, 1, token.c) {
        release_owner(owner, ws, amount, token.c);
        return false;
    }
    owner.billed_bytes += amount;
    owner.billed_tokens++;
    ws.accounting.tokens++;
    if owner.domain == goose_wire_model::Domain.Model { ws.accounting.model_tokens++; }
    else { ws.accounting.wire_tokens++; }
    owner.tokens.push(token);
    if has_source {
        owner.spans.push(source);
        owner.source_length = max(owner.source_length, source.end);
    }
    return true;
}
fn append_span(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
               token: goose_wire_model::Token, start: u64, end: u64) -> bool {
    if !has_source_spans(owner) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, start, "source spans require a parsed document");
    }
    return append(owner, ws, token, SourceSpan { start, end });
}
fn close_span(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              index: u32, end: u64) -> bool {
    if owner.published || owner.retired || index as u64 >= owner.spans.len as u64 ||
       owner.spans[index].end > end {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, end, "invalid source span completion");
    }
    owner.spans[index].end = end;
    owner.source_length = max(owner.source_length, end);
    return true;
}
fn text_region_growth(owner: DocumentOwner&) -> u64 {
    if owner.text_regions.len != 0 &&
       owner.text_regions[owner.text_regions.len - 1].end == owner.bytes.len as u64 { return 0; }
    return storage_size(TextRegion { 0, 0, 0 });
}
fn append_bytes(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                bytes: const u8[:], offset: u64, decoded_text: bool = false) -> bool {
    if owner.published || owner.retired {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "cannot edit published bytes");
    }
    if !admit_byte_count(owner.bytes.len as u64, bytes.len as u64, ws, offset) { return false; }
    let text = decoded_text && bytes.len != 0;
    let metadata: u64 = if text { text_region_growth(owner) } else { 0 };
    let extend = text && metadata == 0;
    let amount = bytes.len as u64 + metadata;
    if !goose_wire_workspace::work(ws, bytes.len as u64, offset) ||
       !reserve_owner(owner, ws, amount, offset) { return false; }
    let start = owner.bytes.len;
    if text && !extend {
        owner.text_regions.push(TextRegion { start as u64, start as u64, owner.decoded_text_bytes });
    }
    owner.billed_bytes += amount;
    var at: i64 = 0;
    var copied = true;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if text && !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DecodedText,
            count, owner.storage == Storage.Result, offset) { copied = false; break; }
        owner.bytes.append(bytes[at..end]);
        if text {
            owner.text_regions[owner.text_regions.len - 1].end = owner.bytes.len as u64;
            owner.decoded_text_bytes += count;
        }
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, offset) { copied = false; break; }
    }
    if !copied {
        var unused = (bytes.len - at) as u64;
        if text && !extend && at == 0 {
            owner.text_regions.pop();
            unused += metadata;
        }
        // Only live copied bytes remain owned. Admission work and peaks are
        // monotonic, and cleanup intentionally performs no cancellation probe.
        if !release_owner(owner, ws, unused, offset) { return false; }
        owner.billed_bytes -= unused;
        return false;
    }
    return true;
}
// Copy a mixed arena without calling annotation/numeric/raw bytes decoded text.
fn append_document_bytes(destination: DocumentOwner&, source: DocumentOwner&,
                          ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if destination.identity == source.identity {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "cannot append a byte arena to itself");
    }
    var at: u64 = 0;
    for region in source.text_regions {
        if region.start > at && !append_bytes(destination, ws,
            source.bytes[(at as i64)..(region.start as i64)], offset) { return false; }
        if !append_bytes(destination, ws, source.bytes[(region.start as i64)..(region.end as i64)],
            offset, true) { return false; }
        at = region.end;
    }
    return at == source.bytes.len as u64 ||
        append_bytes(destination, ws, source.bytes[(at as i64)..], offset);
}
fn text_kind(kind: u8) -> bool {
    kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES ||
    kind == goose_wire_model::DECIMAL || kind == goose_wire_model::EXTENSION
}
// Check the logical limits of imported tokens before copying their backing
// storage. Unary wrappers contribute depth, not array elements.
fn admit_replay(tokens: const goose_wire_model::Token[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    for token in tokens {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let kind = token.kind;
        if kind == goose_wire_model::DECIMAL {
            if !goose_wire_number::admit_bytes(0, token.b, ws, 0) { return false; }
        } else if text_kind(kind) {
            if token.b > ws.limits.string_bytes {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "token string budget exceeded");
            }
        } else if goose_wire_model::associative(kind) {
            if token.c > ws.limits.members {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "token member budget exceeded");
            }
        } else if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE ||
                  kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE {
            if token.c > ws.limits.elements {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "token element budget exceeded");
            }
        }
    }
    return true;
}
// Publish only a complete preorder root. Immediate child ranges must partition
// their parent, and every scalar advances one record. No trusted raw tape API.
fn finalize_inner(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, base_frames: i64) -> bool {
    if owner.published || owner.tokens.len == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "document is not an unfinished root");
    }
    if owner.tokens[0].next as u64 != owner.tokens.len as u64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "root interval is incomplete");
    }
    if has_source_spans(owner) && owner.spans.len != owner.tokens.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "source span count does not match tape");
    }
    if !goose_wire_workspace::admit_extent(ws, owner.source_base, owner.source_length, 0xFFFFFFFFFFFFFFFF,
        owner.source_base, "absolute source range exceeded") { return false; }
    // Pooled keys may recur in every record. Extend only a contiguous,
    // independently validated prefix: neither text-region accounting nor
    // token order guarantees that gaps contain UTF-8.
    var text_end: i64 = 0;
    for token, position in owner.tokens {
        if !goose_wire_workspace::work(ws, 1, token.c) { return false; }
        if owner.spans.len != 0 {
            let source = owner.spans[position];
            if source.start > source.end || source.end > owner.source_length {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, source.start, "source span escapes input");
            }
        }
        if token.reserved != 0 || token.kind < goose_wire_model::BOOL || token.kind > goose_wire_model::F16 ||
           token.next as u64 <= position as u64 || token.next as u64 > owner.tokens.len as u64 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "invalid token bounds");
        }
        while ws.frames.len > base_frames && ws.frames[ws.frames.len - 1].token <= position as u32 {
            ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
            ws.accounting.scratch_bytes -= 30;
        }
        if ws.frames.len > base_frames && token.next > ws.frames[ws.frames.len - 1].token {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "subtree escapes parent");
        }
        if text_kind(token.kind) && (token.a > owner.bytes.len as u64 || token.b > owner.bytes.len as u64 - token.a) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "byte span escapes owner");
        }
        if !goose_wire_model::scalar_payload_valid(token) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid scalar token payload");
        }
        if token.kind == goose_wire_model::TEXT {
            let start = token.a as i64;
            let end = start + token.b as i64;
            // RFC 3629 §4: inside valid UTF-8 a continuation byte is never
            // a scalar boundary. Empty slices are valid at every offset.
            if end > text_end || (end > start && ((owner.bytes[start] & 0xC0) == 0x80 ||
                (end < text_end && (owner.bytes[end] & 0xC0) == 0x80))) {
                if !goose_wire_unicode::validate_text(owner.bytes[start..end], ws) { return false; }
                if start <= text_end { text_end = end; }
            }
        }
        if token.kind == goose_wire_model::DECIMAL {
            let decimal, valid = goose_wire_number::scan(owner.bytes[(token.a as i64)..((token.a + token.b) as i64)], ws);
            if !valid { return false; }
        }
        if goose_wire_model::compound(token.kind) {
            var child = position + 1;
            var count: u64 = 0;
            while child < token.next as i64 {
                if !goose_wire_workspace::work(ws, 1, token.c) { return false; }
                if token.kind != goose_wire_model::MAP && goose_wire_model::associative(token.kind) &&
                   count % 2 == 0 && owner.tokens[child].kind != goose_wire_model::TEXT {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct field name must be Text");
                }
                let end = owner.tokens[child].next;
                if end as i64 <= child || end > token.next {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "invalid child interval");
                }
                child = end as i64;
                count++;
            }
            if goose_wire_model::associative(token.kind) {
                if count % 2 != 0 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "map has an unmatched key");
                }
                count /= 2;
            }
            if count != token.c {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "container count mismatch");
            }
            if (token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE ||
                token.kind == goose_wire_model::VARIANT_NEWTYPE || token.kind == goose_wire_model::TAG) && count != 1 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "unary token requires exactly one child");
            }
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next }, 0) { return false; }
            owner.max_depth = max(owner.max_depth, (ws.frames.len - base_frames) as u32);
        } else if token.next as i64 != position + 1 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, token.c, "scalar has descendants");
        }
    }
    for item, position in owner.annotations {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if item.token as u64 >= owner.tokens.len as u64 ||
           (position != 0 && owner.annotations[position - 1].token >= item.token) ||
           item.type_offset > owner.bytes.len as u64 || item.type_length > owner.bytes.len as u64 - item.type_offset ||
           item.variant_offset > owner.bytes.len as u64 || item.variant_length > owner.bytes.len as u64 - item.variant_offset {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid annotation token or byte interval");
        }
        if !goose_wire_unicode::validate_text(owner.bytes[(item.type_offset as i64)..((item.type_offset + item.type_length) as i64)], ws) ||
           !goose_wire_unicode::validate_text(owner.bytes[(item.variant_offset as i64)..((item.variant_offset + item.variant_length) as i64)], ws) { return false; }
    }
    return true;
}
fn finalize(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let ok = finalize_inner(owner, ws, saved.frames);
    let cleaned = goose_wire_workspace::restore(ws, saved);
    // Builder indices may have been reused after truncation. No reference
    // acquired before publication may become readable at the new epoch.
    if !ok || !cleaned || !invalidate(owner, ws) { return false; }
    owner.validation_flags |= VALID_UTF8;
    owner.published = true;
    return true;
}
fn valid(value: ValueRef) -> bool {
    value.owner.published && !value.owner.retired && value.epoch == value.owner.epoch &&
    value.index as u64 < value.owner.tokens.len as u64
}
fn root(owner: DocumentOwner&) -> ValueRef { ValueRef { owner, owner.epoch, 0 } }
fn read(value: ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Token, bool {
    if !valid(value) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or unpublished value reference");
        return goose_wire_model::Token { 0 }, false;
    }
    return value.owner.tokens[value.index], true;
}
fn span(value: ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> SourceSpan, bool {
    if !valid(value) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale source span reference");
        return SourceSpan {}, false;
    }
    if value.owner.spans.len == 0 { return SourceSpan {}, false; }
    if value.owner.spans.len != value.owner.tokens.len {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "source span count does not match tape");
        return SourceSpan {}, false;
    }
    let source = value.owner.spans[value.index];
    if source.start > source.end || source.end > value.owner.source_length {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, source.start, "source span escapes input");
        return SourceSpan {}, false;
    }
    return source, true;
}
fn bytes(value: ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let token, ok = read(value, ws);
    if !ok { return value.owner.bytes[..0], false; }
    if !text_kind(token.kind) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "value is not a byte span");
        return value.owner.bytes[..0], false;
    }
    let start = token.a as i64;
    let end = (token.a + token.b) as i64;
    return value.owner.bytes[start..end], true;
}
fn iterate(value: ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> Iterator, bool {
    let token, ok = read(value, ws);
    if !ok { return Iterator { value, 0, 0 }, false; }
    if !goose_wire_model::compound(token.kind) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "value has no children");
        return Iterator { value, 0, 0 }, false;
    }
    return Iterator { value, value.index + 1, token.c * (if goose_wire_model::associative(token.kind) { 2 } else { 1 }) }, true;
}
fn next(iterator: Iterator&, ws: goose_wire_workspace::DecodeWorkspace&) -> ValueRef, bool {
    if !valid(iterator.value) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale document iterator");
        return iterator.value, false;
    }
    if iterator.remaining == 0 { return iterator.value, false; }
    let result = ValueRef { iterator.value.owner, iterator.value.epoch, iterator.next };
    iterator.next = result.owner.tokens[result.index].next;
    iterator.remaining--;
    return result, true;
}

// Append identities in token order; duplicate annotation IDs are misuse.
fn annotate(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, annotation: Annotation) -> bool {
    if owner.published || annotation.token as i64 >= owner.tokens.len ||
       (owner.annotations.len > 0 && owner.annotations[owner.annotations.len - 1].token >= annotation.token) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid model annotation order");
    }
    if annotation.type_offset > owner.bytes.len as u64 ||
       annotation.type_length > owner.bytes.len as u64 - annotation.type_offset ||
       annotation.variant_offset > owner.bytes.len as u64 ||
       annotation.variant_length > owner.bytes.len as u64 - annotation.variant_offset {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "annotation span escapes byte store");
    }
    if !reserve_owner(owner, ws, 40, 0) { return false; }
    owner.billed_bytes += 40;
    owner.annotations.push(annotation);
    return true;
}
fn annotation(value: ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> Annotation, bool {
    if !valid(value) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale model annotation reference");
        return Annotation { 0 }, false;
    }
    var low: i64 = 0;
    var high = value.owner.annotations.len;
    while low < high {
        let middle = low + (high - low) / 2;
        if value.owner.annotations[middle].token < value.index { low = middle + 1; }
        else { high = middle; }
    }
    if low == value.owner.annotations.len || value.owner.annotations[low].token != value.index {
        return Annotation { 0 }, false;
    }
    return value.owner.annotations[low], true;
}

// Reclaim only unpublished builder tails. Work/input admission and source
// offsets remain monotonic; no published view can point into this storage.
fn truncate(owner: DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
            token_count: i64, byte_count: i64, annotation_count: i64) -> bool {
    if owner.published || owner.billing_workspace != ws.identity || owner.billing_generation != ws.generation ||
       token_count < 0 || token_count > owner.tokens.len || byte_count < 0 || byte_count > owner.bytes.len ||
       annotation_count < 0 || annotation_count > owner.annotations.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid builder truncation");
    }
    // At most 63 iterations for an i64-sized region vector, even on cleanup
    // after work exhaustion. No allocation or re-parsing is required.
    var low: i64 = 0;
    var high = owner.text_regions.len;
    while low < high {
        let middle = low + (high - low) / 2;
        if owner.text_regions[middle].start < byte_count as u64 { low = middle + 1; }
        else { high = middle; }
    }
    var retained_text: u64 = 0;
    if low != 0 {
        let last = owner.text_regions[low - 1];
        retained_text = last.prior + min(last.end, byte_count as u64) - last.start;
    }
    let text_metadata = (owner.text_regions.len - low) as u64 * storage_size(TextRegion { 0, 0, 0 });
    let span_count = if owner.spans.len == 0 { 0 } else { token_count };
    let tokens = (owner.tokens.len - token_count) as u64;
    let amount = tokens * 32 + (owner.spans.len - span_count) as u64 * 16 +
        (owner.bytes.len - byte_count) as u64 + (owner.annotations.len - annotation_count) as u64 * 40 + text_metadata;
    if amount > owner.billed_bytes || tokens > owner.billed_tokens {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "builder truncation exceeds its reservation");
    }
    if !release_owner(owner, ws, amount, 0) || !goose_wire_workspace::release_tokens(ws, tokens, 0) ||
       !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText,
           owner.decoded_text_bytes - retained_text, owner.storage == Storage.Result, 0) { return false; }
    owner.billed_bytes -= amount;
    owner.billed_tokens -= tokens;
    owner.decoded_text_bytes = retained_text;
    owner.text_regions.resize(low, TextRegion { 0, 0, 0 });
    if low != 0 {
        owner.text_regions[low - 1].end = min(owner.text_regions[low - 1].end, byte_count as u64);
    }
    owner.annotations.resize(annotation_count, Annotation { 0 });
    owner.bytes.resize(byte_count, 0);
    owner.spans.resize(span_count, SourceSpan {});
    owner.tokens.resize(token_count, goose_wire_model::Token { 0 });
    return true;
}
