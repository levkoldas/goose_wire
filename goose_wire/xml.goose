namespace goose_wire_xml;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import name_index;
import xml_grammar;
import xml_dtd;
import xml_nodes;
import xml_builder;
import xml_write;
import xml_model;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

type WS = goose_wire_workspace::DecodeWorkspace;
type Doc = goose_wire_tape::DocumentOwner;
type Ref = goose_wire_tape::ValueRef;

// XML 1.0 (Fifth Edition), non-validating processor, Namespaces 1.0 (Third
// Edition). https://www.w3.org/TR/xml/ §§2,4,5 and https://www.w3.org/TR/xml-names/
// There is deliberately no I/O resolver: external identifiers can be retained
// as declarations, never dereferenced. A reference that needs one is an error.
enum DTDPolicy { Forbid, Internal, AllowExternalDeclarations }
struct Options {
    dtd: DTDPolicy = DTDPolicy.Internal,
    entity_depth: u32 = 24,
    entity_references: u64 = 100000,
    expansion_bytes: u64 = 8388608
}
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Encoding { Unknown, UTF8, Little, Big }
enum Mode { Text, Tag, Reference, PI, Comment, CDATA, Doctype }
struct Framer {
    mode: Mode = Mode.Text, quote: u8 = 0,
    subset: bool = false, comment: bool = false, pi: bool = false
}
struct Binding {
    generation: u64 = 0, workspace: u64 = 0, owner: u64 = 0, epoch: u64 = 0,
    limits: m::Limits = m::Limits {}, options: Options = Options {},
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
root struct Parser {
    binding: Binding = Binding {},
    encoding: Encoding = Encoding.Unknown,
    partial: u8[..4] = [], high: u32 = 0, cr: bool = false,
    bom: u64 = 0, start: u64 = 0, offset: u64 = 0,
    framer: Framer = Framer {}, pending: u8[>..] = [],
    root_seen: bool = false, doctype: bool = false, external: bool = false, done: bool = false, building: bool = false,
    entities: Entity[>..<] = [], defaults: AttributeDecl[>..<] = [],
    data: u8[>..] = [], expansion: u64 = 0, references: u64 = 0,
    nesting: u32 = 0, xml_uri: u32 = 0, xmlns_uri: u32 = 0,
    content: Inclusion[..48] = []
}
struct Context { ws: WS&, start: u64, end: u64 }
fn syntax(x: Context, detail: const u8[:]) -> bool { return w::fail(x.ws, goose_wire_error::Category.Syntax, x.start, detail); }
fn binding(doc: Doc&, ws: WS&, options: Options) -> Binding {
    return Binding { ws.generation, ws.identity, doc.identity, doc.epoch, ws.limits, options, w::mark(ws) };
}
fn bound_to(b: const Binding&, doc: Doc&, ws: WS&) -> bool {
    return b.workspace != 0 && b.workspace == ws.identity && b.generation == ws.generation &&
        b.owner == doc.identity && b.epoch == doc.epoch;
}
fn matches(b: const Binding&, doc: Doc&, ws: WS&) -> bool {
    return bound_to(b, doc, ws) && ws.format == m::Format.XML && ws.options_id == 1 && ws.limits == b.limits;
}
fn clear_parser(p: Parser&) {
    p.entities.resize(0, Entity {}); p.defaults.resize(0, AttributeDecl {});
    p.pending.resize(0, 0); p.data.resize(0, 0); p.partial.resize(0, 0);
}
fn abandon(p: Parser&, doc: Doc&, ws: WS&) -> bool {
    clear_parser(p);
    if !t::reset(doc, ws) || !w::restore(ws, p.binding.saved) { return false; }
    p.binding.epoch = doc.epoch;
    return false;
}
fn begin(p: Parser&, doc: Doc&, ws: WS&, options: Options = Options {}, scratch: bool = false) -> bool {
    let ready = ws.state == m::State.Ready;
    if !w::begin(ws, m::Format.XML, ws.limits, 1) {
        if ready && !t::reset(doc, ws) { return false; }
        return false;
    }
    if !t::begin(doc, ws, m::Domain.Wire, 1, if scratch { t::Storage.Scratch } else { t::Storage.Result }) { return false; }
    clear_parser(p);
    p.binding = binding(doc, ws, options);
    p.encoding = Encoding.Unknown; p.high = 0; p.cr = false; p.bom = 0; p.start = 0; p.offset = 0;
    p.building = false;
    p.framer = Framer {}; p.root_seen = false; p.doctype = false; p.external = false; p.done = false;
    p.expansion = 0; p.references = 0; p.nesting = 0; p.xml_uri = 0; p.xmlns_uri = 0;
    p.content.resize(0, Inclusion {});
    if !t::append_span(doc, ws, m::Token { kind: m::SEQUENCE, flags: DOCUMENT }, 0, 0) { return abandon(p, doc, ws); }
    return true;
}
// Scan each byte once, even on single-byte feeds of an unterminated token.
// See Expat's reparse-deferral rationale: https://libexpat.github.io/doc/api/latest/#XML_SetReparseDeferralEnabled
// Only the unfinished lexical unit (a whole internal subset for DOCTYPE) is
// buffered. The same DFA frames parsed entity replacement text without copies.
fn boundary(f: Framer&, s: const u8[:]) -> bool {
    let n = s.len;
    let c = s[n - 1];
    if n == 1 {
        if c == '<' { f.mode = Mode.Tag; }
        else if c == '&' { f.mode = Mode.Reference; }
        return false;
    }
    if f.mode == Mode.Text { return false; }
    if f.mode == Mode.Reference { return c == ';'; }
    if f.mode == Mode.Tag {
        if n == 2 && c == '?' { f.mode = Mode.PI; }
        else if n == 4 && s == "<!--" { f.mode = Mode.Comment; }
        else if n == 9 && s == "<![CDATA[" { f.mode = Mode.CDATA; }
        else if n == 9 && s == "<!DOCTYPE" { f.mode = Mode.Doctype; }
    }
    if f.mode == Mode.PI { return c == '>' && s[n - 2] == '?'; }
    if f.mode == Mode.Comment { return c == '>' && n >= 7 && s[(n - 3)..] == "-->"; }
    if f.mode == Mode.CDATA { return c == '>' && n >= 12 && s[(n - 3)..] == "]]>"; }
    if f.quote != 0 { if c == f.quote { f.quote = 0; } return false; }
    if f.mode == Mode.Doctype {
        if f.comment { if c == '>' && s[(n - 3)..] == "-->" { f.comment = false; } return false; }
        if f.pi { if c == '>' && s[n - 2] == '?' { f.pi = false; } return false; }
        if s[(n - 4)..] == "<!--" { f.comment = true; return false; }
        if s[(n - 2)..] == "<?" { f.pi = true; return false; }
        if c == '[' { f.subset = true; }
        if c == ']' { f.subset = false; }
    }
    if c == '"' || c == '\'' { f.quote = c; }
    return c == '>' && !f.subset;
}
fn flush(p: Parser&, doc: Doc&, ws: WS&, end: u64, keep: i64 = 0) -> bool {
    if p.pending.len == 0 { return true; }
    let x = Context { ws, p.start, end };
    let count = p.pending.len - keep;
    if !piece(x, p, doc, p.framer.mode, p.pending[..count]) ||
       !drain_entities(x, p, doc) ||
       !w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, count as u64, p.start) { return false; }
    for i in keep { p.pending[i] = p.pending[count + i]; }
    p.pending.resize(keep, 0); p.framer = Framer {};
    if keep != 0 { p.start = end; }
    return true;
}
fn character(p: Parser&, doc: Doc&, ws: WS&, cp: u32, start: u64) -> bool {
    if !xml_char(cp) { return w::fail(ws, goose_wire_error::Category.InvalidText, start, "character not permitted by XML 1.0"); }
    if p.cr && cp == 10 { p.cr = false; return true; }
    p.cr = cp == 13;
    let c = if p.cr { 10 as u32 } else { cp };
    if (c == '<' || c == '&') && p.framer.mode == Mode.Text && !flush(p, doc, ws, start) { return false; }
    if p.pending.len == 0 { p.start = start; }
    let size: u64 = if c < 128 { 1 } else if c < 2048 { 2 } else if c < 65536 { 3 } else { 4 };
    if !w::admit_native_bytes(ws, p.pending.len as u64, size, start) ||
       !w::reserve_component(ws, m::MemoryComponent.ByteSpool, size, start) { return false; }
    if c < 128 { p.pending.push(c as u8); }
    else { goose_wire_unicode::append_scalar(p.pending, c); }
    if p.framer.mode == Mode.Text && ws.frames.len != 0 && p.pending.len >= 128 {
        // XML §2.4: only the last two brackets can start a split "]]>".
        // §2.11: a normalized CR may still consume a physical LF. Keep
        // its decoded byte pending so that the text span covers both.
        let keep = if p.cr { 1 } else if c != ']' { 0 } else if p.pending[p.pending.len - 2] == ']' { 2 } else { 1 };
        let width: u64 = if p.encoding == Encoding.UTF8 { 1 } else { 2 };
        return flush(p, doc, ws, p.offset - keep as u64 * width, keep);
    }
    if boundary(p.framer, p.pending) { return flush(p, doc, ws, p.offset); }
    // Do not wait for '>' to reject a disabled or over-budget subset.
    return p.framer.mode != Mode.Doctype || admit_doctype(Context { ws, p.start, p.offset }, p, p.pending.len as u64);
}
// XML §4.3.3 and Appendix F: both required encodings, including arbitrary
// byte splits through a BOM, multibyte scalar, code unit or surrogate pair.
fn octet(p: Parser&, doc: Doc&, ws: WS&, byte: u8) -> bool {
    if p.encoding == Encoding.UTF8 && p.partial.len == 0 && byte < 128 {
        return character(p, doc, ws, byte, p.offset - 1);
    }
    p.partial.push(byte);
    let first = p.partial[0];
    if p.encoding == Encoding.Unknown {
        if first == 255 || first == 254 {
            if p.partial.len == 1 { return true; }
            if first == byte || (byte != 255 && byte != 254) { return w::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid UTF-16 BOM"); }
            p.encoding = if first == 255 { Encoding.Little } else { Encoding.Big };
            p.bom = 2; p.partial.resize(0, 0); return true;
        }
        p.encoding = Encoding.UTF8;
    }
    if p.encoding == Encoding.UTF8 {
        let n = if first < 128 { 1 } else if first >= 194 && first <= 223 { 2 }
            else if first >= 224 && first <= 239 { 3 } else if first >= 240 && first <= 244 { 4 } else { 0 };
        if p.partial.len < n && (p.partial.len == 1 || (byte & 192) == 128) { return true; }
        let cp, next, valid = goose_wire_unicode::scan_scalar(p.partial, 0);
        let at = p.offset - p.partial.len as u64;
        if !valid { return w::fail(ws, goose_wire_error::Category.InvalidText, at, "malformed XML UTF-8"); }
        p.partial.resize(0, 0);
        if at == 0 && cp == 0xFEFF { p.bom = 3; return true; }
        return character(p, doc, ws, cp, at);
    }
    if p.partial.len < 2 { return true; }
    let unit = if p.encoding == Encoding.Big { first as u32 * 256 + byte } else { byte as u32 * 256 + first };
    p.partial.resize(0, 0);
    if p.high != 0 {
        if unit < 0xDC00 || unit > 0xDFFF { return w::fail(ws, goose_wire_error::Category.InvalidText, p.offset - 2, "expected low surrogate"); }
        let cp = 65536 + (p.high - 0xD800) * 1024 + (unit - 0xDC00);
        p.high = 0;
        return character(p, doc, ws, cp, p.offset - 4);
    }
    if unit >= 0xD800 && unit <= 0xDBFF { p.high = unit; return true; }
    return character(p, doc, ws, unit, p.offset - 2);
}
fn finish_input(p: Parser&, doc: Doc&, ws: WS&) -> bool {
    if p.partial.len != 0 || p.high != 0 || p.framer.mode != Mode.Text {
        return w::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "unfinished XML token or code point");
    }
    if !flush(p, doc, ws, p.offset) { return false; }
    if !p.root_seen || ws.frames.len != 0 { return w::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "expected complete document element"); }
    clear_parser(p);
    var retained = p.binding.saved;
    if doc.storage == t::Storage.Scratch {
        retained.scratch_bytes += doc.billed_bytes;
        retained.components.decoded_text += doc.decoded_text_bytes;
    }
    if !w::restore(ws, retained) { return false; }
    doc.tokens[0].b = if p.encoding == Encoding.Little { 2 } else if p.encoding == Encoding.Big { 3 }
        else if p.bom != 0 { 1 } else { 0 };
    doc.tokens[0].next = doc.tokens.len as u32;
    doc.validation_flags = t::VALID_SYNTAX | t::VALID_DUPLICATE_KEYS;
    if !t::close_span(doc, ws, 0, p.offset) || !t::finalize(doc, ws) { return false; }
    p.done = true; p.binding.epoch = doc.epoch;
    ws.state = m::State.Complete;
    return true;
}
// Consume contiguous UTF-8 character data directly into the result, leaving
// split scalars, CR/LF and possible ']]>' boundaries to the byte state machine.
// Compare quick-xml's borrowed event reads: https://docs.rs/quick-xml/latest/quick_xml/reader/struct.Reader.html
fn plain_run(input: const u8[:], limit: i64) -> i64 {
    var i: i64 = 0;
    while i < limit {
        let c = input[i];
        if c == '<' || c == '&' || c == ']' || c == 13 { break; }
        if c < 128 { if !xml_char(c) { break; } i++; }
        else {
            let cp, next, valid = goose_wire_unicode::scan_scalar(input[..limit], i);
            if !valid || !xml_char(cp) { break; }
            i = next;
        }
    }
    return i;
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: Doc&, ws: WS&) -> FeedResult {
    if p.building || !matches(p.binding, doc, ws) {
        w::fail(ws, goose_wire_error::Category.APIState, p.offset, "XML parser belongs to a different operation");
        if !p.done && bound_to(p.binding, doc, ws) { abandon(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    if p.done && ws.state == m::State.Complete { return FeedResult { 0, Status.ValueComplete }; }
    if ws.state == m::State.Suspended && !w::resume(ws, p.binding.generation, 1) { return FeedResult { 0, Status.Error }; }
    if ws.state != m::State.Active || doc.published {
        w::fail(ws, goose_wire_error::Category.APIState, p.offset, "XML parser is not active"); return FeedResult { 0, Status.Error };
    }
    let start = p.offset;
    var ok = w::work(ws, 0, start);
    var i: i64 = 0;
    while ok && i < input.len {
        if p.encoding == Encoding.UTF8 && !p.cr && p.partial.len == 0 && p.pending.len == 0 && ws.frames.len != 0 {
            let limit = min(min(128, input.len - i) as u64, ws.limits.input_bytes - p.offset);
            let n = plain_run(input[i..], limit as i64);
            if n != 0 {
                if !w::admit_input(ws, n as u64, p.offset) { ok = false; break; }
                let first = p.offset; p.offset += n as u64;
                ok = text(Context { ws, first, p.offset }, doc, input[i..(i + n)]);
                i += n; continue;
            }
        }
        if !w::admit_input(ws, 1, p.offset) { ok = false; break; }
        p.offset++;
        ok = octet(p, doc, ws, input[i]) && w::cancellation_probe(ws, 1, p.offset);
        i++;
    }
    if ok && !final { ws.state = m::State.Suspended; return FeedResult { p.offset - start, Status.NeedInput }; }
    if ok && finish_input(p, doc, ws) { return FeedResult { p.offset - start, Status.ValueComplete }; }
    abandon(p, doc, ws);
    return FeedResult { p.offset - start, Status.Error };
}
fn parse_document(input: const u8[:], doc: Doc&, ws: WS&, options: Options = Options {}) -> bool {
    var parser = Parser {};
    if !begin(parser, doc, ws, options) { return false; }
    let result = feed(parser, input, true, doc, ws);
    return result.status == Status.ValueComplete;
}
