namespace goose_wire_json_dialect;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import unicode;
import json_format;
import json_dialect_ident;
import json_dialect_hex;
import json_dialect_common;
namespace j = goose_wire_json;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace u = goose_wire_unicode;
namespace n = goose_wire_number;

// https://spec.json5.org/ and https://jsonc.org/ (including Appendix A).
// The trailing-comma switch affects JSONC only. Output uses quoted names and
// exact JSON decimals in both dialects; JSON5 also represents nonfinite floats.
struct Options {
    format: m::Format = m::Format.JSON5,
    allow_trailing_comma: bool = false,
    pretty: bool = false,
    indent: u32 = 2
}

enum Comment { None, Slash, Line, Block, Star }
// States 0..3 are the strict lexer's structure, string, number and literal.
let IDENTIFIER: u8 = 4;
let HEX: u8 = 5;
let SPECIAL: u8 = 6;

// No caller slice survives a feed. The shared parser owns token start offsets,
// UTF-16 escape and decimal states, container transitions and resume bindings.
// JSON5 §5.2 warnings are advisory; offsets are absolute input byte offsets.
struct Parser {
    core: j::Parser = j::Parser {},
    options: Options = Options {},
    comment: Comment = Comment.None,
    quote: u8 = 0,
    after_zero: bool = false,
    after_cr: bool = false,
    negative: bool = false,
    leading_dot: bool = false,
    hex: Hex = Hex {},
    utf8: u8[..4] = [],
    escape_start: u64 = 0,
    unescaped_separators: u64 = 0,
    first_separator: u64 = 0
}

fn profile(options: Options) -> u64 {
    if options.format == m::Format.JSON5 { return 1; }
    return if options.allow_trailing_comma { 2 } else { 1 };
}
fn start(ws: w::DecodeWorkspace&, options: Options) -> bool {
    if !w::begin(ws, options.format, ws.limits, profile(options)) { return false; }
    if options.format != m::Format.JSON5 && options.format != m::Format.JSONC {
        return w::fail(ws, e::Category.APIState, 0, "JSON dialect requires JSON5 or JSONC");
    }
    return true;
}
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let ready = ws.state == m::State.Ready;
    if !start(ws, options) {
        if ready { t::reset(doc, ws); }
        return false;
    }
    if !t::begin(doc, ws, m::Domain.Wire, ws.options_id) { return false; }
    p = Parser { options: options, core: j::Parser {
        started: true, generation: ws.generation, epoch: doc.epoch,
        workspace_id: ws.identity, owner_id: doc.identity, options_id: ws.options_id,
        limits: ws.limits, name_profile: ws.name_profile, name_binding: ws.name_binding,
        saved: w::mark(ws)
    } };
    return true;
}
fn syntax(ws: w::DecodeWorkspace&, offset: u64, detail: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, offset, detail);
}
fn space(cp: u32, five: bool) -> bool {
    if cp < 128 { return j::whitespace(cp as u8) || five && (cp == 11 || cp == 12); }
    // JSON5 §8: Zs, BOM, LS and PS, not arbitrary Unicode White_Space.
    return five && (cp == 0xA0 || cp == 0x1680 || cp >= 0x2000 && cp <= 0x200A ||
        cp == 0x2028 || cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000 || cp == 0xFEFF);
}
fn line_end(cp: u32, five: bool) -> bool {
    return cp == '\n' || cp == '\r' || five && (cp == 0x2028 || cp == 0x2029);
}
fn comment_char(p: Parser&, cp: u32, ws: w::DecodeWorkspace&) -> bool {
    if p.comment == Comment.Slash {
        if cp == '/' { p.comment = Comment.Line; }
        else if cp == '*' { p.comment = Comment.Block; }
        else { return syntax(ws, p.core.offset, "expected / or * after comment opener"); }
    } else if p.comment == Comment.Line {
        if line_end(cp, p.options.format == m::Format.JSON5) { p.comment = Comment.None; }
    } else if p.comment == Comment.Star && cp == '/' { p.comment = Comment.None; }
    else { p.comment = if cp == '*' { Comment.Star } else { Comment.Block }; }
    return true;
}

fn finish_text(q: j::Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return j::append_scalar(q, doc, ws, m::TEXT, q.byte_start, q.string_bytes);
}
fn identifier(p: Parser&, cp: u32, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var q: j::Parser& = p.core;
    if q.escape != 0 {
        if cp >= 128 || q.escape == 1 && cp != 'u' {
            return syntax(ws, q.offset, "identifier escape requires a Unicode escape");
        }
        let base = doc.bytes.len;
        if !j::string_byte(q, cp as u8, doc, ws) { return false; }
        if q.escape != 0 { return true; }
        let decoded, end, valid = u::scan_scalar(doc.bytes, base);
        if !valid || !identifier_char(decoded, base as u64 == q.byte_start) {
            return syntax(ws, p.escape_start, "invalid escaped identifier character");
        }
        return true;
    }
    if cp == '\\' { p.escape_start = q.offset; q.escape = 1; return true; }
    if !identifier_char(cp, q.string_bytes == 0) { return syntax(ws, q.offset, "invalid identifier character"); }
    return j::scalar_utf8(q, doc, ws, cp);
}
fn string_char(p: Parser&, cp: u32, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var q: j::Parser& = p.core;
    let five = p.options.format == m::Format.JSON5;
    if p.after_cr { p.after_cr = false; if cp == '\n' { return true; } }
    if p.after_zero {
        p.after_zero = false;
        if cp >= '0' && cp <= '9' { return syntax(ws, q.offset, "decimal digit after zero escape"); }
    }
    if q.escape == 1 && five && cp != 'u' {
        q.escape = 0;
        if line_end(cp, true) { p.after_cr = cp == '\r'; return true; }
        if cp == 'x' { q.escape = 2; q.hex_digits = 2; q.scalar = 0; return true; }
        if cp == '0' { p.after_zero = true; return j::scalar_utf8(q, doc, ws, 0); }
        if cp >= '1' && cp <= '9' { return syntax(ws, q.offset, "decimal escapes are not allowed"); }
        if cp == 'v' { return j::scalar_utf8(q, doc, ws, 11); }
        if cp < 128 {
            let decoded, recognized = j::simple_escape(cp as u8);
            if recognized { return j::scalar_utf8(q, doc, ws, decoded); }
        }
        return j::scalar_utf8(q, doc, ws, cp);
    }
    if q.escape != 0 {
        if cp >= 128 { return syntax(ws, q.offset, "invalid escape character"); }
        return j::string_byte(q, cp as u8, doc, ws);
    }
    if cp == p.quote { return finish_text(q, doc, ws); }
    if cp == '\\' { q.escape = 1; return true; }
    if cp == '\r' || cp == '\n' || !five && cp < 32 {
        return syntax(ws, q.offset, "unescaped control character in string");
    }
    if five && (cp == 0x2028 || cp == 0x2029) {
        if p.unescaped_separators == 0 { p.first_separator = q.offset; }
        p.unescaped_separators++;
    }
    return j::scalar_utf8(q, doc, ws, cp);
}

fn special_name(kind: u8) -> const u8[:] { return if kind == 'I' { "Infinity" } else { "NaN" }; }
fn number_char(p: Parser&, c: u8, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var q: j::Parser& = p.core;
    let five = p.options.format == m::Format.JSON5;
    if q.mode == HEX {
        let digit = ascii::hex_value(c);
        if digit < 0 { return syntax(ws, q.offset, "invalid hexadecimal digit"); }
        return n::admit_bytes(q.offset - q.start, 1, ws, q.offset) && hex_digit(p.hex, digit as u8, ws, q.offset);
    }
    if q.number_state == 0 && (c == '-' || five && c == '+') {
        p.negative = c == '-'; q.number_state = 1;
        return n::admit_bytes(0, 1, ws, q.offset);
    }
    if q.number_state <= 1 {
        if five && (c == 'I' || c == 'N') {
            q.mode = SPECIAL; q.literal = c; q.literal_position = 1;
            return n::admit_bytes(q.offset - q.start, 1, ws, q.offset);
        }
        if p.negative && !t::append_bytes(doc, ws, "-", q.start) { return false; }
        if five && c == '.' {
            p.leading_dot = true;
            if !j::number_byte(q, '0', doc, ws) { return false; }
        }
    } else if five && q.number_state == 2 && (c == 'x' || c == 'X') {
        if !n::admit_bytes(q.offset - q.start, 1, ws, q.offset) ||
           !t::truncate(doc, ws, doc.tokens.len, doc.bytes.len - 1, 0) { return false; }
        q.mode = HEX; p.hex = Hex { base: ws.indices.len }; return true;
    } else if five && q.number_state == 4 && !p.leading_dot && (c == 'e' || c == 'E') {
        if !j::number_byte(q, '0', doc, ws) { return false; }
    }
    // number_byte admits the source spelling. An inserted zero can make
    // the stored decimal longer; bound it before appending, even mid-feed.
    let stored = doc.bytes.len as u64 - q.byte_start;
    if stored > q.offset - q.start && !n::admit_bytes(stored, 1, ws, q.offset) { return false; }
    return j::number_byte(q, c, doc, ws);
}
fn finish_word(p: Parser&, eof: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var q: j::Parser& = p.core;
    let category = if eof { e::Category.UnexpectedEnd } else { e::Category.Syntax };
    if q.mode == IDENTIFIER { return finish_text(q, doc, ws); }
    if q.mode == SPECIAL {
        if q.literal_position != special_name(q.literal).len {
            return w::fail(ws, category, q.offset, "incomplete nonfinite number");
        }
        var bits: u64 = if q.literal == 'I' { 0x7FF0000000000000 } else { 0x7FF8000000000000 };
        if p.negative { bits |= 0x8000000000000000; }
        return j::append_scalar(q, doc, ws, m::F64, bits, 0);
    }
    if q.mode == HEX {
        if p.hex.digits == 0 { return w::fail(ws, category, q.offset, "expected hexadecimal digit"); }
        if !finish_hex(p.hex, q, doc, ws) { return false; }
        return j::append_scalar(q, doc, ws, m::DECIMAL, q.byte_start, doc.bytes.len as u64 - q.byte_start);
    }
    if q.mode == 2 {
        if q.number_state == 4 && !p.leading_dot && p.options.format == m::Format.JSON5 {
            if !n::admit_bytes(doc.bytes.len as u64 - q.byte_start, 1, ws, q.start) ||
               !t::append_bytes(doc, ws, "0", q.start) { return false; }
            q.number_state = 5;
        }
        if !j::number_complete(q.number_state) { return w::fail(ws, category, q.offset, "incomplete decimal"); }
    } else if q.literal_position != j::literal_text(q.literal).len {
        return w::fail(ws, category, q.offset, "incomplete literal");
    }
    return j::finish_token(q, doc, ws);
}

// json_format's frames: array start / after comma / after element = 0/1/2;
// object start / colon / value / after value / after comma = 3/4/5/6/7.
fn structural(p: Parser&, cp: u32, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var q: j::Parser& = p.core;
    if q.root_complete { return syntax(ws, q.offset, "trailing input after root"); }
    let five = p.options.format == m::Format.JSON5;
    let at = ws.frames.len - 1;
    q.key = false;
    if at >= 0 {
        let frame = ws.frames[at];
        let state = frame.state;
        let map = frame.kind == m::MAP;
        if cp == (if map { '}' } else { ']' }) {
            if state == 4 || state == 5 { return syntax(ws, q.offset, "missing object value"); }
            if (state == 1 || state == 7) && !five && !p.options.allow_trailing_comma {
                return syntax(ws, q.offset, "JSONC trailing comma not enabled");
            }
            return j::close_container(q, doc, ws);
        }
        if state == 2 || state == 6 {
            if cp != ',' { return syntax(ws, q.offset, "expected comma or closing delimiter"); }
            ws.frames[at].state = if map { 7 } else { 1 }; return true;
        }
        if state == 4 {
            if cp != ':' { return syntax(ws, q.offset, "expected colon after member name"); }
            ws.frames[at].state = 5; return true;
        }
        q.key = map && state != 5;
        if q.key && frame.count >= ws.limits.members || !map && frame.count >= ws.limits.elements {
            return w::fail(ws, e::Category.LimitExceeded, q.offset, "container count budget exceeded");
        }
    }
    q.start = q.offset; q.byte_start = doc.bytes.len as u64;
    if cp == '"' || five && cp == 0x27 {
        q.mode = 1; p.quote = cp as u8; q.string_bytes = 0; return true;
    }
    if q.key {
        if !five { return syntax(ws, q.offset, "JSONC member names require double quotes"); }
        q.mode = IDENTIFIER; q.string_bytes = 0; return identifier(p, cp, doc, ws);
    }
    if cp == '[' || cp == '{' {
        let kind = if cp == '[' { m::SEQUENCE } else { m::MAP };
        let frame = w::Frame { kind: kind, state: if cp == '[' { 0 } else { 3 },
            token: doc.tokens.len as u32, mark: ws.indices.len as u64 };
        return w::push_frame(ws, frame, q.offset) && j::parser_token(q, doc, ws, m::Token { kind }, q.offset, q.offset + 1);
    }
    if cp == 't' || cp == 'f' || cp == 'n' {
        q.mode = 3; q.literal = if cp == 't' { 1 } else if cp == 'f' { 2 } else { 3 };
        q.literal_position = 1; return true;
    }
    if cp == '-' || cp >= '0' && cp <= '9' || five && (cp == '+' || cp == '.' || cp == 'I' || cp == 'N') {
        q.mode = 2; q.number_state = 0; p.leading_dot = false; p.negative = false;
        return number_char(p, cp as u8, doc, ws);
    }
    return syntax(ws, q.offset, "expected value");
}
fn consume(p: Parser&, cp: u32, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.comment != Comment.None { return comment_char(p, cp, ws); }
    let mode = p.core.mode;
    if mode == 1 { return string_char(p, cp, doc, ws); }
    let blank = space(cp, p.options.format == m::Format.JSON5);
    if mode == IDENTIFIER {
        if p.core.escape != 0 || !(blank || cp == '/' || cp == ':') { return identifier(p, cp, doc, ws); }
        if !finish_word(p, false, doc, ws) { return false; }
    } else if mode != 0 {
        if blank || cp == '/' || cp == ',' || cp == ']' || cp == '}' {
            if !finish_word(p, false, doc, ws) { return false; }
        } else if mode == 3 || mode == SPECIAL {
            let literal = if mode == 3 { j::literal_text(p.core.literal) } else { special_name(p.core.literal) };
            let i = p.core.literal_position;
            if i == literal.len || cp != literal[i] { return syntax(ws, p.core.offset, "invalid literal"); }
            if mode == SPECIAL && !n::admit_bytes(p.core.offset - p.core.start, 1, ws, p.core.offset) { return false; }
            p.core.literal_position++; return true;
        } else {
            if cp >= 128 { return syntax(ws, p.core.offset, "invalid numeric character"); }
            return number_char(p, cp as u8, doc, ws);
        }
    }
    if blank { return true; }
    if cp == '/' { p.comment = Comment.Slash; return true; }
    return structural(p, cp, doc, ws);
}

// RFC 3629 applies even to ignored comments. Keep an incomplete scalar only,
// so the lexer sees a single character and spans always use its first byte.
fn input_byte(p: Parser&, c: u8, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.utf8.len == 0 {
        if c < 128 { return consume(p, c, doc, ws); }
        if c < 0xC2 || c > 0xF4 { return w::fail(ws, e::Category.InvalidText, p.core.offset, "invalid UTF-8 leading byte"); }
        p.utf8.push(c); return true;
    }
    let first = p.utf8[0];
    if c < 0x80 || c > 0xBF || p.utf8.len == 1 &&
        (first == 0xE0 && c < 0xA0 || first == 0xED && c > 0x9F ||
         first == 0xF0 && c < 0x90 || first == 0xF4 && c > 0x8F) {
        return w::fail(ws, e::Category.InvalidText, p.core.offset + p.utf8.len as u64, "invalid UTF-8 continuation");
    }
    p.utf8.push(c);
    if p.utf8.len < (if first < 0xE0 { 2 } else if first < 0xF0 { 3 } else { 4 }) { return true; }
    let cp, next, ok = u::scan_scalar(p.utf8, 0);
    if !ok { return w::fail(ws, e::Category.InvalidText, p.core.offset, "invalid UTF-8 scalar"); }
    p.utf8.resize(0, 0);
    return consume(p, cp, doc, ws);
}

// Classify only bounded runs, leaving quotes, escapes, comment delimiters
// and every non-ASCII lead to the state machine. As in the strict scanner,
// fall back to byte admission near limits for an exact error position.
// See https://arxiv.org/abs/1902.08318 for structural scanning principles.
fn run_length(p: Parser&, chunk: const u8[:]) -> i64 {
    if p.utf8.len != 0 { return 0; }
    var i: i64 = 0;
    if p.comment == Comment.Line {
        while i < chunk.len && chunk[i] < 128 && chunk[i] != '\n' && chunk[i] != '\r' { i++; }
    } else if p.comment == Comment.Block {
        while i < chunk.len && chunk[i] < 128 && chunk[i] != '*' { i++; }
    } else if p.comment == Comment.None {
        if p.core.mode == 1 && p.core.escape == 0 && !p.after_cr && !p.after_zero {
            while chunk.len - i >= 8 && u::json_ascii_block(chunk, i) &&
                (p.quote == '"' || !u::zero_byte(binary::u64le(chunk, i) ^ 0x2727272727272727)) { i += 8; }
            while i < chunk.len && chunk[i] >= 32 && chunk[i] < 128 && chunk[i] != p.quote && chunk[i] != '\\' { i++; }
        } else if p.core.mode == IDENTIFIER && p.core.escape == 0 {
            while i < chunk.len && chunk[i] < 128 && identifier_char(chunk[i], false) { i++; }
        } else if p.core.mode == 2 && (p.core.number_state == 3 || p.core.number_state == 5 || p.core.number_state == 8) {
            // Only the integer, fraction and exponent digit self-loops.
            // In particular, the first zero cannot start a digit run.
            while i < chunk.len && j::digit(chunk[i]) { i++; }
        } else if p.core.mode == 0 {
            while i < chunk.len && j::whitespace(chunk[i]) { i++; }
        }
    }
    return i;
}
fn scan(p: Parser&, input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var at: i64 = 0;
    while at < input.len {
        let offset = ws.accounting.input_bytes;
        if input.len - at >= 2 {
            let count = run_length(p, input[at..at + min(128, input.len - at)]) as u64;
            let text = p.core.mode == 1 || p.core.mode == IDENTIFIER;
            let decimal = p.core.mode == 2;
            if count >= 2 && m::within(offset, count, ws.limits.input_bytes) &&
               m::within(ws.accounting.work, if text || decimal { count * 2 } else { count }, ws.limits.work) &&
               (!decimal || m::within(max(offset - p.core.start, doc.bytes.len as u64 - p.core.byte_start),
                   count, min(ws.limits.numeric_bytes, n::MAX_NUMERIC_BYTES)) &&
                m::within(ws.accounting.result_bytes, count, ws.limits.result_bytes)) &&
               (!text || m::within(p.core.string_bytes, count, ws.limits.string_bytes) &&
                m::within(ws.accounting.result_bytes, count + t::text_region_growth(doc), ws.limits.result_bytes)) {
                if !w::work(ws, count, offset) || !w::admit_input(ws, count, offset) { return false; }
                if text && !j::scalar_bytes(p.core, doc, ws, input[at..at + count as i64]) { return false; }
                if decimal && !t::append_bytes(doc, ws, input[at..at + count as i64], offset) { return false; }
                at += count as i64; p.core.offset += count;
                if !w::cancellation_probe(ws, count, p.core.offset) { return false; }
                continue;
            }
        }
        if !w::work(ws, 1, offset) || !w::admit_input(ws, 1, offset) || !input_byte(p, input[at], doc, ws) { return false; }
        if p.utf8.len == 0 { p.core.offset = offset + 1; }
        at++;
        if !w::cancellation_probe(ws, 1, offset + 1) { return false; }
    }
    return true;
}
fn finish(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.input_bytes;
    if p.utf8.len != 0 { return w::fail(ws, e::Category.UnexpectedEnd, offset, "unfinished UTF-8 scalar"); }
    if p.comment != Comment.None && p.comment != Comment.Line {
        return w::fail(ws, e::Category.UnexpectedEnd, offset, "unfinished comment");
    }
    if p.core.mode == 1 || p.core.escape != 0 {
        return w::fail(ws, e::Category.UnexpectedEnd, offset, "unfinished string or escape");
    }
    if p.core.mode != 0 && !finish_word(p, true, doc, ws) { return false; }
    if !p.core.root_complete { return w::fail(ws, e::Category.UnexpectedEnd, offset, "unfinished document"); }
    return j::publish(p.core, doc, ws);
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> j::FeedResult {
    let failed = j::FeedResult { 0, j::Status.Error };
    if ws.state == m::State.Failed || ws.state == m::State.Cancelled { return failed; }
    if !p.core.started || p.core.workspace_id != ws.identity || p.core.owner_id != doc.identity ||
       p.core.generation != ws.generation || p.core.epoch != doc.epoch {
        w::fail(ws, e::Category.APIState, 0, "stale dialect parser or document"); return failed;
    }
    if p.core.options_id != ws.options_id || p.core.limits != ws.limits || p.core.name_profile != ws.name_profile ||
       p.core.name_binding != ws.name_binding || p.options.format != ws.format || profile(p.options) != ws.options_id {
        w::fail(ws, e::Category.APIState, p.core.offset, "dialect parser configuration changed");
        if !p.core.done { j::discard_dialect(p.core, doc, ws); }
        return failed;
    }
    if p.core.done && input.len == 0 { return j::FeedResult { 0, j::Status.ValueComplete }; }
    if doc.published || (ws.state != m::State.Active && ws.state != m::State.Suspended) {
        w::fail(ws, e::Category.APIState, p.core.offset, "dialect parser is not active"); return failed;
    }
    if p.core.offset + p.utf8.len as u64 != ws.accounting.input_bytes {
        w::fail(ws, e::Category.APIState, p.core.offset, "dialect parser continuation already consumed");
        j::discard_dialect(p.core, doc, ws); return failed;
    }
    ws.state = m::State.Active;
    let start = ws.accounting.input_bytes;
    if !w::cancellation_probe(ws, 0, start) || !scan(p, input, doc, ws) || final && !finish(p, doc, ws) {
        j::discard_dialect(p.core, doc, ws); return j::FeedResult { ws.accounting.input_bytes - start, j::Status.Error };
    }
    if !final { ws.state = m::State.Suspended; }
    return j::FeedResult { input.len as u64, if final { j::Status.ValueComplete } else { j::Status.NeedInput } };
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, options) && feed(p, input, true, doc, ws).status == j::Status.ValueComplete;
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start(ws, options) { return false; }
    let saved = w::mark(ws);
    let prefix = out.len;
    let initial = ws.accounting.result_bytes;
    let style = if options.pretty { j::Style.Pretty } else { j::Style.Compact };
    var sink = j::DialectOutput { out };
    let ok = j::write_walk(root, sink, ws, j::WriteOptions { style: style, indent: options.indent });
    if !ok { j::write_error_path(root.owner, ws); }
    if !w::restore(ws, saved) || !ok {
        out.resize(prefix, 0);
        w::release_result(ws, ws.accounting.result_bytes - initial, 0);
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
