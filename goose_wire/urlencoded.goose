namespace goose_wire_urlencoded;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import name_index;
import unicode;
import integer;
import number;

// https://url.spec.whatwg.org/#urlencoded-parsing and #urlencoded-serializing
// The wire MAP is an ordered list of alternating names and values, not a
// dictionary. No '?' stripping, bracket expansion, sorting or type inference.
// Whatwg preserves malformed escapes and replaces ill-formed UTF-8. Strict
// rejects both. Bytes requires valid escapes but preserves every decoded octet.
// A record always uses strict text and checks uniqueness after decoding.
enum Mode { Whatwg, Strict, Bytes }
enum Encoding { Form, RFC3986 }
struct Options {
    mode: Mode = Mode.Whatwg,
    encoding: Encoding = Encoding.Form,
    record: bool = false
}
fn profile(options: Options) -> u64 {
    var id: u64 = if options.mode == Mode.Bytes { 3 } else if options.mode == Mode.Strict { 2 } else { 1 };
    if options.encoding == Encoding.RFC3986 { id |= 4; }
    if options.record { id |= goose_wire_model::TEXT_RECORD; }
    return id;
}
fn start(options: Options, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.URLEncoded, ws.limits, profile(options)) { return false; }
    if options.record && options.mode == Mode.Bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "form records require text names and values");
    }
    return goose_wire_workspace::work(ws, 0, 0);
}

// All output is committed in bounded runs. Admission volumes remain monotonic
// when the caller's prefix and live result reservation are rolled back.
fn emit(out: u8[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    let n = bytes.len as u64;
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, n, offset) ||
       !goose_wire_workspace::admit_output(ws, n, offset) ||
       !goose_wire_workspace::reserve_result(ws, n, offset) { return false; }
    out.append(bytes);
    return goose_wire_workspace::cancellation_probe(ws, n, offset);
}
fn finish_output(out: u8[>..<]&, prefix: i64, ws: goose_wire_workspace::DecodeWorkspace&, ok: bool) -> bool {
    if !ok {
        let count = (out.len - prefix) as u64;
        out.resize(prefix, 0);
        if !goose_wire_workspace::release_result(ws, count, 0) { return false; }
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// Encode one data component, not an already-assembled query. In RFC 3986
// §§2.1–2.3 only unreserved octets pass through; '+' is never a space.
// https://www.rfc-editor.org/rfc/rfc3986.html#section-2.3
fn literal(c: u8, encoding: Encoding) -> bool {
    ascii::is_alnum(c) || c == '-' || c == '.' || c == '_' ||
        (encoding == Encoding.Form && c == '*') || (encoding == Encoding.RFC3986 && c == '~')
}
// As in https://docs.rs/form_urlencoded/latest/src/form_urlencoded/lib.rs.html
// copy unmodified runs directly. Batch dense escapes into a fixed inline block
// rather than making one output reservation per triplet or sizing a full copy.
fn encode_bytes(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, encoding: Encoding) -> bool {
    if !goose_wire_workspace::admit_extent(ws, 0, input.len as u64, ws.limits.string_bytes, 0, "form component too long") ||
       !goose_wire_workspace::work(ws, input.len as u64, 0) { return false; }
    var at: i64 = 0;
    while at < input.len {
        let first = at;
        let end = at + min(64, input.len - at);
        while at < end && literal(input[at], encoding) { at++; }
        if at == end {
            if !emit(out, input[first..end], ws, first as u64) { return false; }
            continue;
        }
        var buffer: u8[..192] = [];
        buffer.append(input[first..at]);
        for c in input[at..end] {
            if literal(c, encoding) { buffer.push(c); }
            else if encoding == Encoding.Form && c == ' ' { buffer.push('+'); }
            else {
                buffer.push('%');
                buffer.push("0123456789ABCDEF"[c >> 4]);
                buffer.push("0123456789ABCDEF"[c & 15]);
            }
        }
        if !emit(out, buffer, ws, first as u64) { return false; }
        at = end;
    }
    return true;
}
fn encode_component(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                    encoding: Encoding = Encoding.RFC3986) -> bool {
    if !start(Options { mode: Mode.Bytes, encoding: encoding }, ws) { return false; }
    let prefix = out.len;
    let ok = goose_wire_workspace::admit_input(ws, input.len as u64, 0) && encode_bytes(input, out, ws, encoding);
    return finish_output(out, prefix, ws, ok);
}

// Percent decoding and UTF-8 decoding are separate states: a %HH sequence may
// split a scalar, and the delimiter after a lone '%' must still be structural.
// Only these two incomplete prefixes survive an offered chunk.
struct Decoder {
    escape: u8[..2] = [],
    escape_at: u64 = 0,
    utf: u8[..4] = [],
    utf_at: u64 = 0,
    needed: i64 = 0,
    size: u64 = 0
}
// https://encoding.spec.whatwg.org/#utf-8-decoder — restore a bad continuation
// to the input, replacing only the maximal invalid prefix. A BOM is data.
fn invalid_utf8(d: Decoder&, buffer: u8[..200]&, mode: Mode, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if mode != Mode.Whatwg {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, d.utf_at, "invalid form UTF-8");
    }
    buffer.append("\xEF\xBF\xBD");
    d.utf.resize(0, 0);
    return true;
}
fn octet(d: Decoder&, c: u8, offset: u64, buffer: u8[..200]&, mode: Mode, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if mode == Mode.Bytes { buffer.push(c); return true; }
    if d.utf.len != 0 {
        let lead = d.utf[0];
        let second = d.utf.len == 1;
        if c >= 0x80 && c <= 0xBF && !(second && ((lead == 0xE0 && c < 0xA0) ||
            (lead == 0xED && c > 0x9F) || (lead == 0xF0 && c < 0x90) || (lead == 0xF4 && c > 0x8F))) {
            d.utf.push(c);
            if d.utf.len == d.needed { buffer.append(d.utf); d.utf.resize(0, 0); }
            return true;
        }
        if !invalid_utf8(d, buffer, mode, ws) { return false; }
    }
    if c < 0x80 { buffer.push(c); return true; }
    d.utf_at = offset;
    if c < 0xC2 || c > 0xF4 { return invalid_utf8(d, buffer, mode, ws); }
    d.needed = if c < 0xE0 { 2 } else if c < 0xF0 { 3 } else { 4 };
    d.utf.push(c);
    return true;
}
fn malformed(d: Decoder&, buffer: u8[..200]&, mode: Mode, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if mode != Mode.Whatwg {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, d.escape_at, "expected two hex digits after percent sign");
    }
    for c, i in d.escape {
        if !octet(d, c, d.escape_at + i as u64, buffer, mode, ws) { return false; }
    }
    d.escape.resize(0, 0);
    return true;
}
fn decoded(out: u8[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, mode: Mode) -> bool {
    return emit(out, bytes, ws, offset);
}
fn decoded(doc: goose_wire_tape::DocumentOwner&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
           offset: u64, mode: Mode) -> bool {
    return goose_wire_tape::append_bytes(doc, ws, bytes, offset, mode != Mode.Bytes);
}
fn store<A>(d: Decoder&, out: A&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, mode: Mode) -> bool {
    if bytes.len == 0 { return true; }
    if !goose_wire_workspace::admit_extent(ws, d.size, bytes.len as u64, ws.limits.string_bytes, offset, "decoded form component too long") ||
       !decoded(out, bytes, ws, offset, mode) { return false; }
    d.size += bytes.len as u64;
    return true;
}
// Each block consumes at most 64 raw bytes. Its worst case is 3 bytes per
// octet (U+FFFD), plus one buffered invalid prefix and two pending '%' bytes.
fn decode_block<A>(d: Decoder&, input: const u8[:], offset: u64, final: bool, out: A&,
                   ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    let mode = if options.record { Mode.Strict } else { options.mode };
    let form = options.encoding == Encoding.Form;
    var at: i64 = 0;
    if d.escape.len == 0 && d.utf.len == 0 {
        while at < input.len && input[at] != '%' && (!form || input[at] != '+') &&
              (mode == Mode.Bytes || input[at] < 0x80) { at++; }
        if at == input.len { return store(d, out, input, ws, offset, mode); }
    }
    var buffer: u8[..200] = [];
    buffer.append(input[..at]);
    while at < input.len {
        let c = input[at];
        let here = offset + at as u64;
        at++;
        if d.escape.len != 0 {
            let digit = ascii::hex_value(c);
            if digit >= 0 {
                if d.escape.len == 1 { d.escape.push(c); continue; }
                let byte = (ascii::hex_value(d.escape[1]) * 16 + digit) as u8;
                d.escape.resize(0, 0);
                if !octet(d, byte, d.escape_at, buffer, mode, ws) { return false; }
                continue;
            }
            if !malformed(d, buffer, mode, ws) { return false; }
        }
        if c == '%' { d.escape_at = here; d.escape.push(c); }
        else if !octet(d, if form && c == '+' { ' ' } else { c }, here, buffer, mode, ws) { return false; }
    }
    if final {
        if d.escape.len != 0 && !malformed(d, buffer, mode, ws) { return false; }
        if d.utf.len != 0 && !invalid_utf8(d, buffer, mode, ws) { return false; }
    }
    return store(d, out, buffer, ws, offset, mode);
}
fn decode_component(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                    encoding: Encoding = Encoding.RFC3986, mode: Mode = Mode.Bytes) -> bool {
    let options = Options { mode: mode, encoding: encoding };
    if !start(options, ws) || !goose_wire_workspace::admit_input(ws, input.len as u64, 0) ||
       !goose_wire_workspace::work(ws, input.len as u64, 0) { return false; }
    let prefix = out.len;
    var d = Decoder {};
    var at: i64 = 0;
    while at < input.len {
        let end = at + min(64, input.len - at);
        if !decode_block(d, input[at..end], at as u64, end == input.len, out, ws, options) ||
           !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, at as u64) {
            return finish_output(out, prefix, ws, false);
        }
        at = end;
    }
    return finish_output(out, prefix, ws, true);
}

// Only strict records pay for duplicate detection. The package index keeps
// decoded names in place and uses the workspace's host-keyed or sorted policy.
fn check_record(doc: goose_wire_tape::DocumentOwner&, root: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = ws.indices.len;
    let count = doc.tokens[root].c;
    // Form and RFC 3986 escaping are both injective on decoded names.
    // Encoding still checks each component against the writer's limits.
    if doc.format == goose_wire_model::Format.URLEncoded && doc.validation_flags & goose_wire_tape::VALID_DUPLICATE_KEYS != 0 {
        return goose_wire_workspace::key_work(ws, count, 0);
    }
    if count > 1 && !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, count * 4, 0) {
        return false;
    }
    var key = root + 1;
    while key < doc.tokens[root].next {
        let name = doc.tokens[key];
        if name.kind != goose_wire_model::TEXT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "form record requires text keys");
        }
        if !goose_wire_workspace::admit_extent(ws, 0, name.b, ws.limits.string_bytes, 0, "form name too long") ||
           !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if count == 1 { return goose_wire_workspace::key_work(ws, 1, 0); }
        ws.indices.push(key);
        key = doc.tokens[name.next].next;
    }
    if !goose_wire_name_index::check(doc, ws, start, ws.indices.len, 0) {
        if ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.has_token && doc.spans.len != 0 {
            ws.error.offset = doc.source_base + doc.spans[ws.error.token].start;
        }
        return false;
    }
    return true;
}
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    generation: u64 = 0,
    epoch: u64 = 0,
    workspace_id: u64 = 0,
    owner_id: u64 = 0,
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    options: Options = Options {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    offset: u64 = 0,
    field_start: u64 = 0,
    in_value: bool = false,
    decoder: Decoder = Decoder {}
}
fn abort(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Capture a bounded path while the unfinished name is still owned.
    if ws.error.path.len == 0 && (ws.error.category == goose_wire_error::Category.Syntax ||
       ws.error.category == goose_wire_error::Category.InvalidText) {
        var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, doc.tokens[0].c };
        if p.in_value {
            let key = doc.tokens[doc.tokens.len - 1];
            if key.kind == goose_wire_model::TEXT {
                segment.kind = goose_wire_error::SegmentKind.Field;
                goose_wire_error::set_excerpt(segment, doc.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
            } else { goose_wire_error::describe_key(segment, key); }
        }
        ws.error.path.push(segment);
    }
    let released = goose_wire_tape::reset(doc, ws);
    let restored = goose_wire_workspace::restore(ws, p.saved);
    p.state = if released && restored { ws.state } else { goose_wire_model::State.Failed };
    return false;
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         options: Options = Options {}) -> bool {
    if (p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended) &&
       (p.workspace_id != ws.identity || p.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "form parser already active");
    }
    let ready = ws.state == goose_wire_model::State.Ready;
    if !start(options, ws) {
        if ready { goose_wire_tape::reset(doc, ws); }
        return false;
    }
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, ws.options_id) { return false; }
    p = Parser { state: ws.state, workspace_id: ws.identity, generation: ws.generation,
        name_profile: ws.name_profile, name_binding: ws.name_binding,
        owner_id: doc.identity, epoch: doc.epoch, limits: ws.limits, options: options, saved: goose_wire_workspace::mark(ws) };
    if !goose_wire_workspace::admit_depth(ws, 0, 1, 0) ||
       !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { goose_wire_model::MAP }, 0, 0) {
        return abort(p, doc, ws);
    }
    return true;
}
fn close_field(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, end: u64) -> bool {
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, end) { return false; }
    let kind = if p.options.mode == Mode.Bytes { goose_wire_model::BYTES } else { goose_wire_model::TEXT };
    let size = p.decoder.size;
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token {
        kind: kind, next: (doc.tokens.len + 1) as u32, a: doc.bytes.len as u64 - size, b: size
    }, p.field_start, end) { return false; }
    p.decoder.size = 0;
    p.field_start = end;
    return true;
}
fn boundary(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
            end: u64, equals: bool) -> bool {
    if equals || p.in_value || p.field_start != end {
        if !close_field(p, doc, ws, end) { return false; }
        if !equals {
            // Missing '=' means an empty value with an empty source interval.
            if !p.in_value && !close_field(p, doc, ws, end) { return false; }
            doc.tokens[0].c++;
        }
    }
    p.in_value = equals;
    p.field_start = p.offset;
    return true;
}
fn consume(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Neither charge for nor inspect the excluded suffix. Otherwise a
    // large final chunk can hide an earlier error behind the work limit.
    let allowed = min(input.len as u64, ws.limits.input_bytes - p.offset) as i64;
    if !goose_wire_workspace::work(ws, allowed as u64, p.offset) { return false; }
    var at: i64 = 0;
    while at < allowed {
        let limit = at + min(64, allowed - at);
        var end = at;
        while end < limit && input[end] != '&' && (p.in_value || input[end] != '=') { end++; }
        let delimiter = end < limit;
        let equals = delimiter && input[end] == '=';
        let next = if delimiter { end + 1 } else { end };
        let n = (next - at) as u64;
        let offset = p.offset;
        if !goose_wire_workspace::admit_input(ws, n, offset) { return false; }
        p.offset += n;
        if !p.in_value && offset == p.field_start && (equals || end != at) &&
           !goose_wire_workspace::admit_extent(ws, doc.tokens[0].c, 1, ws.limits.members, offset, "form pair limit exceeded") { return false; }
        if !decode_block(p.decoder, input[at..end], offset, delimiter, doc, ws, p.options) ||
           !goose_wire_workspace::cancellation_probe(ws, n, offset) { return false; }
        if delimiter && !boundary(p, doc, ws, p.offset - 1, equals) { return false; }
        at = next;
    }
    if allowed < input.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.offset, "input byte budget exceeded");
    }
    if !final { return true; }
    if !decode_block(p.decoder, input[..0], p.offset, true, doc, ws, p.options) ||
       !boundary(p, doc, ws, p.offset, false) || !goose_wire_tape::close_span(doc, ws, 0, p.offset) { return false; }
    doc.tokens[0].next = doc.tokens.len as u32;
    if p.options.record && !check_record(doc, 0, ws) { return false; }
    if !goose_wire_workspace::restore(ws, p.saved) || !goose_wire_tape::finalize(doc, ws) { return false; }
    doc.validation_flags |= goose_wire_tape::VALID_SYNTAX;
    if p.options.record { doc.validation_flags |= goose_wire_tape::VALID_DUPLICATE_KEYS; }
    p.epoch = doc.epoch;
    return true;
}
fn bound(p: const Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.workspace_id == ws.identity && p.generation == ws.generation && p.owner_id == doc.identity &&
    p.epoch == doc.epoch && doc.billing_workspace == ws.identity && doc.billing_generation == ws.generation &&
    p.offset == ws.accounting.input_bytes && !doc.retired && !ws.retired
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if !bound(p, doc, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale form parser or different owner");
        return FeedResult { 0, Status.Error };
    }
    if p.state == goose_wire_model::State.Complete && ws.state == p.state && doc.published && input.len == 0 {
        return FeedResult { 0, Status.ValueComplete };
    }
    let active = p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended;
    if !active || p.state != ws.state || doc.published || p.limits != ws.limits || ws.options_id != profile(p.options) ||
       p.name_profile != ws.name_profile || p.name_binding != ws.name_binding ||
       doc.profile != ws.options_id || doc.format != goose_wire_model::Format.URLEncoded || ws.format != doc.format {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "form parser state or options changed");
        if active && !doc.published { abort(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    let prior = p.offset;
    if !consume(p, input, final, doc, ws) {
        abort(p, doc, ws);
        return FeedResult { p.offset - prior, Status.Error };
    }
    ws.state = if final { goose_wire_model::State.Complete } else { goose_wire_model::State.Suspended };
    p.state = ws.state;
    return FeedResult { p.offset - prior, if final { Status.ValueComplete } else { Status.NeedInput } };
}
fn cancel(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !bound(p, doc, ws) || doc.published ||
       (p.state != goose_wire_model::State.Active && p.state != goose_wire_model::State.Suspended) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "no matching active form parser");
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, p.offset, "form parsing cancelled");
    return abort(p, doc, ws);
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, options) && feed(p, input, true, doc, ws).status == Status.ValueComplete;
}

fn write_field(doc: goose_wire_tape::DocumentOwner&, index: u32, name: bool, depth: u32,
               out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    var at = index;
    var level = depth;
    var token = doc.tokens[at];
    while !name && (token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE) {
        if !goose_wire_workspace::work(ws, 1, 0) || !goose_wire_workspace::admit_depth(ws, level, 1, 0) { return false; }
        level++;
        ws.accounting.max_depth = max(ws.accounting.max_depth, level);
        at++;
        token = doc.tokens[at];
    }
    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
    let kind = token.kind;
    if kind == goose_wire_model::TEXT || (kind == goose_wire_model::BYTES && options.mode == Mode.Bytes) ||
       (!name && kind == goose_wire_model::DECIMAL) {
        if kind == goose_wire_model::DECIMAL && !goose_wire_number::admit_bytes(0, token.b, ws, 0) { return false; }
        return encode_bytes(doc.bytes[(token.a as i64)..((token.a + token.b) as i64)], out, ws, options.encoding);
    }
    if name { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected a form name"); }
    if !goose_wire_model::scalar_payload_valid(token) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid scalar payload");
    }
    var text: u8[..40] = [];
    if kind == goose_wire_model::BOOL { text.append(if token.a == 1 { "true" } else { "false" }); }
    else if kind == goose_wire_model::CHAR {
        if !goose_wire_unicode::append_scalar(text, token.a as u32) { return false; }
    } else if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::Int128 { token.a, token.b });
    } else if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::UInt128 { token.a, token.b });
    } else if kind == goose_wire_model::F16 || kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        let finite = if kind == goose_wire_model::F64 { goose_wire_number::append_f64(text, binary::f64_of_bits(token.a)) }
            else if kind == goose_wire_model::F32 { goose_wire_number::append_f32(text, binary::f32_of_bits(token.a as u32)) }
            else { goose_wire_number::append_f32(text, goose_wire_number::widen_half(token.a as u16)) };
        if !finite { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "nonfinite form number"); }
    } else {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "form values require a flat scalar or explicit adapter");
    }
    if kind != goose_wire_model::BOOL && kind != goose_wire_model::CHAR &&
       !goose_wire_number::admit_bytes(0, text.len as u64, ws, 0) { return false; }
    return encode_bytes(text, out, ws, options.encoding);
}
fn write_pairs(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    let container, valid = goose_wire_tape::read(root, ws);
    if !valid { return false; }
    let sequence = !options.record && (container.kind == goose_wire_model::SEQUENCE || container.kind == goose_wire_model::TUPLE);
    if !sequence && container.kind != goose_wire_model::MAP && container.kind != goose_wire_model::STRUCT {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected a form map, struct or sequence of pairs");
    }
    if !goose_wire_workspace::admit_depth(ws, 0, 1, 0) ||
       !goose_wire_workspace::admit_extent(ws, 0, container.c, ws.limits.members, 0, "form pair limit exceeded") ||
       (sequence && !goose_wire_workspace::admit_extent(ws, 0, container.c, ws.limits.elements, 0, "form sequence limit exceeded")) { return false; }
    ws.accounting.max_depth = 1;
    if (options.record || container.kind == goose_wire_model::STRUCT) && !check_record(root.owner, root.index, ws) { return false; }
    var at = root.index + 1;
    for i in container.c as i64 {
        if sequence {
            let pair = root.owner.tokens[at];
            if (pair.kind != goose_wire_model::TUPLE && pair.kind != goose_wire_model::SEQUENCE) || pair.c != 2 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected a name-value pair");
            }
            if !goose_wire_workspace::admit_depth(ws, 1, 1, 0) ||
               !goose_wire_workspace::admit_extent(ws, 0, 2, ws.limits.elements, 0, "form pair element limit exceeded") { return false; }
            ws.accounting.max_depth = max(ws.accounting.max_depth, 2);
            at++;
        }
        let depth: u32 = if sequence { 2 } else { 1 };
        let value = root.owner.tokens[at].next;
        if (i != 0 && !emit(out, "&", ws, 0)) || !write_field(root.owner, at, true, depth, out, ws, options) ||
           !emit(out, "=", ws, 0) || !write_field(root.owner, value, false, depth, out, ws, options) { return false; }
        at = root.owner.tokens[value].next;
    }
    return true;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !start(options, ws) { return false; }
    let prefix = out.len;
    let saved = goose_wire_workspace::mark(ws);
    let ok = write_pairs(root, out, ws, options);
    let restored = goose_wire_workspace::restore(ws, saved);
    return finish_output(out, prefix, ws, ok && restored);
}
