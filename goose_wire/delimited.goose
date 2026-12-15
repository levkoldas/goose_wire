namespace goose_wire_delimited;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import unicode;
import integer;
import number;
import delimited_index;

// https://www.rfc-editor.org/rfc/rfc4180#section-2 : spaces are data, CR/LF
// inside quotes are preserved, and a doubled quote represents one quote.
// Default input additionally accepts UTF-8, LF and CR. Any writes CRLF.
// TSV defaults to spreadsheet-style quoting. For unquoted named TSV use
// headers: true, quote: 0 (https://www.iana.org/assignments/media-types/text/tab-separated-values).
enum LineEnding { Any, CRLF, LF, CR }
// Kinds are the shared scalar tags. Without a schema every cell is TEXT:
// identifiers like 00123 are never implicitly converted. In a nullable column
// an unquoted empty field is NULL, while "" is the empty string.
struct Column { kind: u8 = goose_wire_model::TEXT, nullable: bool = false }
let NO_COLUMNS: Column[0] = [];
struct Options {
    format: goose_wire_model::Format = goose_wire_model::Format.CSV,
    separator: u8 = 0,
    quote: u8 = '"',
    quote_all: bool = false,
    headers: bool = false,
    strict_width: bool = true,
    line_ending: LineEnding = LineEnding.Any,
    strict_ascii: bool = false,
    // Excel UTF-8 signature and optional explicit sep=X preamble. The latter
    // is opt-in in both directions so a real first record isn't lost.
    // https://support.microsoft.com/en-us/office/opening-csv-utf-8-files-correctly-in-excel-8a935af5-3416-4edd-ba7e-3dfd2bc4a032
    // https://help.libreoffice.org/latest/en-US/text/shared/guide/csv_params.html
    excel: bool = false,
    separator_directive: bool = false,
    columns: const Column[:] = NO_COLUMNS
}
fn rfc4180() -> Options { Options { line_ending: LineEnding.CRLF, strict_ascii: true } }
fn separator(options: Options) -> u8 {
    if options.separator != 0 { return options.separator; }
    return if options.format == goose_wire_model::Format.TSV { '\t' } else { ',' };
}
fn valid_separator(byte: u8, quote: u8) -> bool {
    (byte == '\t' || byte >= 32 && byte < 127) && byte != quote
}
fn start(options: Options, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, options.format, ws.limits, 1) { return false; }
    if (options.format != goose_wire_model::Format.CSV && options.format != goose_wire_model::Format.TSV) ||
       !valid_separator(separator(options), options.quote) ||
       (options.quote != 0 && (options.quote < 32 || options.quote >= 127)) ||
       (options.quote == 0 && options.quote_all) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid delimited dialect");
    }
    if !goose_wire_workspace::admit_depth(ws, 0, 1, 0) || !goose_wire_workspace::work(ws, 1, 0) { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, 1);
    for column in options.columns {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if (column.kind < goose_wire_model::BOOL || column.kind > goose_wire_model::TEXT) &&
           column.kind != goose_wire_model::DECIMAL {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "unsupported column type");
        }
    }
    return true;
}
fn check_width(count: u64, previous: u64, named: bool, options: Options,
               ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    let limit = if named { ws.limits.members } else { ws.limits.elements };
    if !goose_wire_workspace::admit_extent(ws, 0, count, min(limit, 0xFFFFFFFF), offset, "too many columns") { return false; }
    if count == 0 || (previous != 0 && (options.strict_width || named) && previous != count) ||
       (options.columns.len != 0 && count != options.columns.len as u64) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, offset, "wrong number of columns");
    }
    return true;
}
fn admit_row(index: u64, header: bool, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !header && !goose_wire_workspace::admit_extent(ws, index, 1, ws.limits.elements, offset, "too many rows") { return false; }
    if !goose_wire_workspace::admit_depth(ws, 1, 1, offset) { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, 2);
    return goose_wire_workspace::work(ws, 1, offset);
}
fn typed(text: const u8[:], column: Column, quoted: bool, token: goose_wire_model::Token&,
         ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !quoted && text.len == 0 && column.nullable { token.kind = goose_wire_model::NULL; return true; }
    let kind = column.kind;
    token.kind = kind;
    if kind == goose_wire_model::TEXT { return true; }
    if kind == goose_wire_model::BOOL {
        if text == "true" { token.a = 1; return true; }
        if text == "false" { return true; }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "expected true or false");
    }
    if kind == goose_wire_model::CHAR {
        let scalar, end, valid = goose_wire_unicode::scan_scalar(text, 0);
        if !valid || end != text.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "expected one character"); }
        token.a = scalar;
        return true;
    }
    if kind == goose_wire_model::DECIMAL {
        let decimal, ok = goose_wire_number::scan(text, ws, offset);
        return ok;
    }
    if kind == goose_wire_model::F32 {
        let value, ok = goose_wire_number::parse_f32(text, ws, offset);
        token.a = binary::bits_of_f32(value);
        return ok;
    }
    if kind == goose_wire_model::F64 {
        let value, ok = goose_wire_number::parse_f64(text, ws, offset);
        token.a = binary::bits_of_f64(value);
        return ok;
    }
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, offset) ||
       !goose_wire_workspace::work(ws, text.len as u64, offset) { return false; }
    // Normalize leading zeroes in bounded blocks before entering the shared
    // two-limb parser. No representable magnitude has more than 39 digits.
    let negative = text.len != 0 && text[0] == '-';
    var first = if negative { 1 } else { 0 };
    while first < text.len - 1 && text[first] == '0' {
        first++;
        if first % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, offset) { return false; }
    }
    if first == text.len || negative && kind >= goose_wire_model::U8 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "invalid integer field");
    }
    if text.len - first > 39 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "integer field out of range"); }
    let magnitude, parsed = goose_wire_integer::parse_decimal(text[first..]);
    if !parsed {
        for byte in text[first..] {
            if !ascii::is_digit(byte) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "invalid integer field");
            }
        }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "overflowing integer field");
    }
    if kind <= goose_wire_model::I128 {
        let value, fits = goose_wire_integer::signed_magnitude(magnitude, negative);
        if !fits { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "signed integer field out of range"); }
        token.a = value.lo; token.b = value.hi;
    } else { token.a = magnitude.lo; token.b = magnitude.hi; }
    if !goose_wire_model::scalar_payload_valid(token) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "integer does not fit column width");
    }
    return true;
}

// Bind the dialect and the borrowed column slice once. Comparing the
// descriptors on each one-byte feed would make wide rows quadratic.
struct Binding {
    options: Options = Options {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0
}
fn matches(binding: const Binding&, options: Options, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let initial = binding.options;
    return binding.name_profile == ws.name_profile && binding.name_binding == ws.name_binding &&
        ws.format == options.format && ws.options_id == 1 && initial.format == options.format &&
        initial.quote == options.quote && initial.separator == options.separator && initial.quote_all == options.quote_all &&
        initial.headers == options.headers && initial.strict_width == options.strict_width &&
        initial.line_ending == options.line_ending && initial.strict_ascii == options.strict_ascii &&
        initial.excel == options.excel && initial.separator_directive == options.separator_directive &&
        initial.columns.len == options.columns.len;
}

enum Status { NeedInput, Header, Row, Complete, Error }
struct FeedResult { consumed: u64, status: Status, rows: u64 }
struct Position { offset: u64 = 0, line: u64 = 1, column: u64 = 1 }
struct Field {
    position: Position = Position {},
    end: u64 = 0,
    start: i64 = 0,
    length: i64 = 0,
    quoted: bool = false,
    value: goose_wire_model::Token = goose_wire_model::Token { goose_wire_model::TEXT }
}
enum Mode { Start, Bare, Quoted, Closed, CR, DirectiveCR }
struct Cursor {
    position: Position = Position {},
    field: Position = Position {},
    mode: Mode = Mode.Start,
    was_cr: bool = false,
    quoted: bool = false,
    pending: u8[..4] = [],
    utf_width: i64 = 0,
    utf_start: Position = Position {},
    directive: i64 = 0,
    separator: u8 = 0,
    data_at: i64 = 0,
    header_bytes: i64 = 0,
    width: u64 = 0,
    workspace_id: u64 = 0,
    generation: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    binding: Binding = Binding {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    row_mark: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
// One decoded record plus the optional header. Never retains a transport
// slice, never shifts buffered suffixes. Views are valid until the next feed.
// Options (including borrowed column descriptors) must stay immutable.
root struct Reader {
    options: Options = Options {},
    fields: Field[>..<] = [],
    bytes: u8[>..<] = [],
    header_count: i64 = 0,
    rows: u64 = 0,
    status: Status = Status.NeedInput,
    fault: Position = Position {},
    cursor: Cursor = Cursor {}
}
fn width(reader: const Reader&) -> i64 { reader.fields.len - reader.header_count }
fn raw_field(reader: const Reader&, index: i64) -> const u8[:] {
    let field = reader.fields[index];
    return reader.bytes[field.start..(field.start + field.length)];
}
fn header(reader: const Reader&, index: u32) -> const u8[:] { raw_field(reader, index) }
fn cell(reader: const Reader&, index: i64) -> const u8[:] { raw_field(reader, reader.header_count + index) }
fn field(reader: const Reader&, index: i64) -> Field { reader.fields[reader.header_count + index] }
fn begin(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if reader.cursor.workspace_id != 0 && reader.status != Status.Complete && reader.status != Status.Error &&
       (reader.cursor.workspace_id != ws.identity || reader.cursor.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "reader already active");
    }
    if !start(reader.options, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    reader.cursor = Cursor { workspace_id: ws.identity, generation: ws.generation, limits: ws.limits,
        binding: Binding { reader.options, ws.name_profile, ws.name_binding },
        saved: saved, row_mark: saved, separator: separator(reader.options) };
    reader.fields.resize(0, Field {});
    reader.bytes.resize(0, 0);
    reader.rows = 0; reader.header_count = 0;
    reader.status = Status.NeedInput;
    reader.fault = Position {};
    return true;
}
fn reading_header(reader: const Reader&) -> bool { reader.options.headers && reader.header_count == 0 }
fn failed(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.error.path.len == 0 {
        ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, reader.rows });
        let column = width(reader);
        if column < reader.header_count {
            var part = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field };
            goose_wire_error::set_excerpt(part, header(reader, column as u32));
            ws.error.path.push(part);
        } else { ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, column as u64 }); }
    }
    if reader.fault.offset != ws.error.offset { reader.fault = reader.cursor.position; }
    reader.fields.resize(0, Field {});
    reader.bytes.resize(0, 0);
    reader.header_count = 0;
    reader.status = Status.Error;
    if !goose_wire_workspace::restore(ws, reader.cursor.saved) { return false; }
    return false;
}
fn reject(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
          detail: const u8[:]) -> bool {
    reader.fault = reader.cursor.position;
    return goose_wire_workspace::fail(ws, category, reader.fault.offset, detail);
}
fn finish_field(reader: Reader&, last: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    let index = width(reader);
    let limit = if reader.options.headers { ws.limits.members } else { ws.limits.elements };
    if !goose_wire_workspace::admit_extent(ws, index as u64, if last { 1 } else { 2 },
        min(limit, 0xFFFFFFFF), c.position.offset, "too many columns") { return false; }
    let expected = if reader.options.columns.len != 0 { reader.options.columns.len as u64 }
        else if reader.options.headers || reader.options.strict_width { c.width } else { 0 };
    if expected != 0 && (if last { index as u64 + 1 != expected } else { index as u64 + 1 >= expected }) {
        return reject(reader, ws, goose_wire_error::Category.InvalidLength, "wrong number of columns");
    }
    var item = Field { position: c.field, end: c.position.offset, start: c.data_at,
        length: reader.bytes.len - c.data_at, quoted: c.quoted };
    if !reading_header(reader) && reader.options.columns.len != 0 &&
       !typed(reader.bytes[c.data_at..], c.binding.options.columns[index], c.quoted, item.value, ws, c.field.offset) {
        reader.fault = c.field;
        return false;
    }
    if goose_wire_tape::text_kind(item.value.kind) { item.value.a = item.start as u64; item.value.b = item.length as u64; }
    if !goose_wire_workspace::reserve(ws, storage_size(item), c.position.offset) { return false; }
    reader.fields.push(item);
    c.quoted = false;
    c.data_at = reader.bytes.len;
    c.mode = Mode.Start;
    return true;
}
fn deliver(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    let count = width(reader);
    let end = reader.fields[reader.fields.len - 1].end;
    if reading_header(reader) {
        let saved = goose_wire_workspace::mark(ws);
        let duplicate, ok = goose_wire_delimited_index::build(reader, count, ws, end, header);
        if !goose_wire_workspace::restore(ws, saved) { return false; }
        if !ok {
            if ws.error.category == goose_wire_error::Category.DuplicateField {
                reader.fault = reader.fields[duplicate].position;
                ws.error.offset = reader.fault.offset;
                ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, duplicate });
            }
            return false;
        }
        reader.header_count = count;
        c.header_bytes = reader.bytes.len;
        c.row_mark = saved;
        reader.status = Status.Header;
    } else {
        reader.rows++;
        reader.status = Status.Row;
    }
    c.width = count as u64;
    c.field = c.position;
    c.mode = Mode.Start;
    return true;
}
fn advance(c: Cursor&, byte: u8) {
    c.position.offset++;
    if byte == '\r' || byte == '\n' {
        if byte != '\n' || !c.was_cr { c.position.line++; }
        c.position.column = 1;
    } else { c.position.column++; }
    c.was_cr = byte == '\r';
}
// Physical lines (including bare CR) and one-based byte columns. Streaming
// callers need no rescan: Reader.fault and Field.position use the same rules.
fn position_at(input: const u8[:], offset: u64) -> Position, bool {
    if offset > input.len as u64 { return Position {}, false; }
    var cursor = Cursor {};
    for byte in input[..(offset as i64)] { advance(cursor, byte); }
    return cursor.position, true;
}
fn append_run(reader: Reader&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    let n = bytes.len as u64;
    if !reading_header(reader) && reader.options.columns.len != 0 {
        let kind = c.binding.options.columns[width(reader)].kind;
        if (kind == goose_wire_model::DECIMAL || kind >= goose_wire_model::I8 && kind <= goose_wire_model::F64) &&
           !goose_wire_number::admit_bytes((reader.bytes.len - c.data_at) as u64, n, ws, c.position.offset) { return false; }
    }
    if !goose_wire_workspace::admit_extent(ws, (reader.bytes.len - c.data_at) as u64, n, ws.limits.string_bytes,
        c.position.offset, "field exceeds string budget") ||
       !goose_wire_workspace::admit_native_bytes(ws, reader.bytes.len as u64, n, c.position.offset) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DecodedText, n, c.position.offset) { return false; }
    reader.bytes.append(bytes);
    if c.mode == Mode.Start { c.mode = Mode.Bare; }
    return true;
}
// A small strict DFA plus a scan-and-copy fast path, in the spirit of csv-core:
// https://github.com/BurntSushi/rust-csv/blob/master/csv-core/src/reader.rs
// The common loop classifies eight ordinary ASCII bytes without unaligned or
// padded overreads. Quoted runs don't test the delimiter; CR/LF always stop
// for physical line tracking. No whole-file structural index is required.
fn run(input: const u8[:], sep: u8, quote: u8, quoted: bool, strict: bool) -> i64 {
    let quotes = 0x0101010101010101 as u64 * quote;
    let separators = 0x0101010101010101 as u64 * sep;
    var i = 0;
    while i < input.len {
        if input.len - i >= 8 && !strict {
            let word = binary::u64le(input, i);
            if word & 0x8080808080808080 == 0 && !goose_wire_unicode::zero_byte(word ^ 0x0A0A0A0A0A0A0A0A) &&
               !goose_wire_unicode::zero_byte(word ^ 0x0D0D0D0D0D0D0D0D) &&
               (quoted || !goose_wire_unicode::zero_byte(word ^ separators)) &&
               (quote == 0 || !goose_wire_unicode::zero_byte(word ^ quotes)) { i += 8; continue; }
        }
        let b = input[i];
        if b >= 128 || b == '\r' || b == '\n' || (!quoted && b == sep) || (quote != 0 && b == quote) ||
           (strict && b != sep && (b < 32 || b == 127)) { break; }
        i++;
    }
    return i;
}
fn utf_byte(reader: Reader&, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    if c.pending.len == 0 {
        c.utf_start = c.position;
        if byte >= 0xC2 && byte <= 0xDF { c.utf_width = 2; }
        else if byte >= 0xE0 && byte <= 0xEF { c.utf_width = 3; }
        else if byte >= 0xF0 && byte <= 0xF4 { c.utf_width = 4; }
        else { return reject(reader, ws, goose_wire_error::Category.InvalidText, "invalid UTF-8 lead byte"); }
    } else if byte < 0x80 || byte > 0xBF { return reject(reader, ws, goose_wire_error::Category.InvalidText, "invalid UTF-8 continuation"); }
    c.pending.push(byte);
    if c.pending.len != c.utf_width { advance(c, byte); return true; }
    let scalar, end, ok = goose_wire_unicode::scan_scalar(c.pending, 0);
    if !ok {
        reader.fault = c.utf_start;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, reader.fault.offset, "invalid UTF-8 scalar");
    }
    let signature = reader.options.excel && c.utf_start.offset == 0 && scalar == 0xFEFF;
    if !signature {
        if reader.options.separator_directive && c.directive < 6 { return reject(reader, ws, goose_wire_error::Category.Syntax, "expected sep= directive"); }
        if reader.options.strict_ascii { return reject(reader, ws, goose_wire_error::Category.InvalidText, "expected ASCII data"); }
        if reader.options.excel && c.utf_start.offset == 0 && c.pending[0] == 0xEF &&
           !admit_row(reader.rows, reading_header(reader), ws, 0) { return false; }
        if !append_run(reader, c.pending, ws) { return false; }
    }
    advance(c, byte);
    if signature { c.field = c.position; }
    c.pending.resize(0, 0);
    return true;
}
fn directive_byte(reader: Reader&, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    if c.directive < 4 {
        if byte != "sep="[c.directive] { return reject(reader, ws, goose_wire_error::Category.Syntax, "expected sep= directive"); }
    } else if c.directive == 4 {
        if !valid_separator(byte, reader.options.quote) { return reject(reader, ws, goose_wire_error::Category.Syntax, "invalid separator directive"); }
        c.separator = byte;
    } else {
        if byte != '\r' && byte != '\n' { return reject(reader, ws, goose_wire_error::Category.Syntax, "expected end of sep= directive"); }
        if !valid_ending(reader, byte, ws) { return false; }
        if byte == '\r' && reader.options.line_ending != LineEnding.CR { c.mode = Mode.DirectiveCR; }
    }
    c.directive++;
    advance(c, byte);
    c.field = c.position;
    return true;
}
fn valid_ending(reader: Reader&, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let ending = reader.options.line_ending;
    if (byte == '\n' && (ending == LineEnding.CR || ending == LineEnding.CRLF)) ||
       (byte == '\r' && ending == LineEnding.LF) {
        return reject(reader, ws, goose_wire_error::Category.Syntax, "unexpected line ending");
    }
    return true;
}
fn special(reader: Reader&, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    if c.pending.len != 0 || byte >= 128 && c.mode != Mode.Closed { return utf_byte(reader, byte, ws); }
    if reader.options.separator_directive && c.directive < 6 { return directive_byte(reader, byte, ws); }
    if byte == reader.options.quote && byte != 0 {
        if c.mode == Mode.Start { c.mode = Mode.Quoted; c.quoted = true; }
        else if c.mode == Mode.Quoted { c.mode = Mode.Closed; }
        else if c.mode == Mode.Closed {
            if !append_run(reader, [byte], ws) { return false; }
            c.mode = Mode.Quoted;
        } else { return reject(reader, ws, goose_wire_error::Category.Syntax, "quote inside unquoted field"); }
        advance(c, byte);
        return true;
    }
    let newline = byte == '\n' || byte == '\r';
    if c.mode == Mode.Quoted && newline {
        if !append_run(reader, [byte], ws) { return false; }
        advance(c, byte);
        return true;
    }
    if !newline && byte != c.separator {
        return reject(reader, ws, goose_wire_error::Category.Syntax, "unexpected byte in delimited field");
    }
    if newline && !valid_ending(reader, byte, ws) { return false; }
    if !finish_field(reader, newline, ws) { return false; }
    advance(c, byte);
    c.field = c.position;
    if !newline { return true; }
    if byte == '\r' && reader.options.line_ending != LineEnding.CR { c.mode = Mode.CR; return true; }
    return deliver(reader, ws);
}
fn complete(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    if c.pending.len != 0 {
        reader.fault = c.utf_start;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, reader.fault.offset, "incomplete UTF-8 scalar");
    }
    if reader.options.separator_directive && c.directive < 6 {
        return reject(reader, ws, goose_wire_error::Category.UnexpectedEnd, "incomplete sep= directive");
    }
    if c.mode == Mode.Quoted { return reject(reader, ws, goose_wire_error::Category.UnexpectedEnd, "unterminated quoted field"); }
    if c.mode != Mode.Start || width(reader) != 0 { return finish_field(reader, true, ws) && deliver(reader, ws); }
    if reading_header(reader) { return reject(reader, ws, goose_wire_error::Category.MissingField, "missing header row"); }
    reader.fields.resize(0, Field {}); reader.bytes.resize(0, 0); reader.header_count = 0;
    if !goose_wire_workspace::restore(ws, c.saved) { return false; }
    reader.status = Status.Complete;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn scan(reader: Reader&, input: const u8[:], final: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let c .= reader.cursor;
    let start = c.position.offset;
    if reader.status == Status.Row {
        reader.fields.resize(reader.header_count, Field {});
        reader.bytes.resize(c.header_bytes, 0);
        c.data_at = c.header_bytes;
        if !goose_wire_workspace::restore(ws, c.row_mark) { return false; }
    }
    reader.status = Status.NeedInput;
    if !goose_wire_workspace::work(ws, 0, start) { return false; }
    loop {
        let at = (c.position.offset - start) as i64;
        if c.mode == Mode.CR || c.mode == Mode.DirectiveCR {
            if at == input.len && !final { return true; }
            if at < input.len && input[at] == '\n' {
                if !goose_wire_workspace::admit_input(ws, 1, c.position.offset) ||
                   !goose_wire_workspace::work(ws, 1, c.position.offset) { return false; }
                advance(c, '\n');
                if !goose_wire_workspace::cancellation_probe(ws, 1, c.position.offset) { return false; }
            } else if reader.options.line_ending == LineEnding.CRLF {
                return reject(reader, ws, if at == input.len { goose_wire_error::Category.UnexpectedEnd } else { goose_wire_error::Category.Syntax }, "expected LF after CR");
            }
            if c.mode == Mode.CR { return deliver(reader, ws); }
            c.mode = Mode.Start; c.field = c.position;
            continue;
        }
        if at == input.len { return !final || complete(reader, ws); }
        let preamble = reader.options.separator_directive && c.directive < 6;
        if c.mode == Mode.Start && width(reader) == 0 && c.pending.len == 0 && !preamble &&
           !(reader.options.excel && c.position.offset == 0 && input[at] == 0xEF) &&
           !admit_row(reader.rows, reading_header(reader), ws, c.position.offset) { return false; }
        var n = 0;
        if c.mode != Mode.Closed && c.pending.len == 0 && !preamble {
            let left = min(ws.limits.input_bytes - min(ws.accounting.input_bytes, ws.limits.input_bytes),
                ws.limits.work - min(ws.accounting.work, ws.limits.work));
            let end = at + min(input.len - at, min(left, 256) as i64);
            n = run(input[at..end], c.separator, reader.options.quote, c.mode == Mode.Quoted, reader.options.strict_ascii);
        }
        let count = max(1, n) as u64;
        if !goose_wire_workspace::admit_input(ws, count, c.position.offset) ||
           !goose_wire_workspace::work(ws, count, c.position.offset) { return false; }
        if n != 0 {
            if !append_run(reader, input[at..(at + n)], ws) { return false; }
            c.position.offset += count; c.position.column += count; c.was_cr = false;
        } else if !special(reader, input[at], ws) { return false; }
        if !goose_wire_workspace::cancellation_probe(ws, count, c.position.offset) { return false; }
        if reader.status != Status.NeedInput { return true; }
    }
}
// Offer the unconsumed suffix again after Header or Row, including an empty
// final suffix. A bare CR can yield a row without consuming the next byte.
fn feed(reader: Reader&, input: const u8[:], final: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    let c .= reader.cursor;
    if c.workspace_id != ws.identity || c.generation != ws.generation {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, c.position.offset, "stale delimited reader");
        return FeedResult { 0, Status.Error, reader.rows };
    }
    if reader.status == Status.Error { return FeedResult { 0, Status.Error, reader.rows }; }
    if reader.status == Status.Complete {
        if input.len == 0 && ws.state == goose_wire_model::State.Complete {
            return FeedResult { 0, Status.Complete, reader.rows };
        }
        reject(reader, ws, goose_wire_error::Category.APIState, "delimited reader already complete");
        return FeedResult { 0, Status.Error, reader.rows };
    }
    if c.limits != ws.limits || !matches(c.binding, reader.options, ws) {
        reject(reader, ws, goose_wire_error::Category.APIState, "delimited reader configuration changed");
        failed(reader, ws);
        return FeedResult { 0, Status.Error, reader.rows };
    }
    let start = c.position.offset;
    if ws.state == goose_wire_model::State.Suspended && !goose_wire_workspace::resume(ws, c.generation, 1) {
        failed(reader, ws);
    } else if ws.state != goose_wire_model::State.Active {
        reject(reader, ws, goose_wire_error::Category.APIState, "reader requires an active operation"); failed(reader, ws);
    } else if !scan(reader, input, final, ws) { failed(reader, ws); }
    else if reader.status != Status.Complete { ws.state = goose_wire_model::State.Suspended; }
    return FeedResult { c.position.offset - start, reader.status, reader.rows };
}
// Visit(state, reader) -> bool sees complete data records, not the header.
// It can inspect header(), cell(), and field().value without building a tape.
fn feed_rows<S, Visit>(reader: Reader&, input: const u8[:], final: bool,
                       ws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> FeedResult {
    var at = 0;
    loop {
        let result = feed(reader, input[at..], final, ws);
        at += result.consumed as i64;
        if result.status == Status.Row {
            if !Visit(state, reader) {
                reader.fault = reader.fields[reader.header_count].position;
                goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, reader.fault.offset, "row callback rejected record");
                ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, reader.rows - 1 });
                failed(reader, ws);
                return FeedResult { at as u64, Status.Error, reader.rows };
            }
        } else if result.status != Status.Header { return FeedResult { at as u64, result.status, reader.rows }; }
    }
}
fn visit_rows<S, Visit>(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                        state: S&, options: Options) -> FeedResult {
    var reader = Reader { options: options };
    if !begin(reader, ws) { return FeedResult { 0, Status.Error, 0 }; }
    return feed_rows(reader, input, true, ws, state, Visit);
}

// Header text is pooled once. Each map key points to the original header
// field's source span; data spans include the input quotes, not delimiters.
fn append_token(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                item: Field, token: goose_wire_model::Token) -> bool {
    var value = token;
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, item.position.offset) { return false; }
    value.next = (doc.tokens.len + 1) as u32;
    return goose_wire_tape::append_span(doc, ws, value, item.position.offset, item.end);
}
fn append_record(reader: Reader&, doc: goose_wire_tape::DocumentOwner&,
                 ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count = width(reader);
    let index = doc.tokens.len;
    let kind = if reader.header_count != 0 { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { kind: kind, c: count as u64 },
        reader.fields[reader.header_count].position.offset, reader.fields[reader.fields.len - 1].end) { return false; }
    // The schema-free path is entirely text: retain a single contiguous
    // run, not one allocation/admission boundary per field.
    let base = doc.bytes.len as u64;
    if reader.options.columns.len == 0 &&
       !goose_wire_tape::append_bytes(doc, ws, reader.bytes[reader.cursor.header_bytes..],
           reader.fields[reader.header_count].position.offset, true) { return false; }
    for i in count {
        if reader.header_count != 0 {
            let key = reader.fields[i];
            if !append_token(doc, ws, key, key.value) { return false; }
        }
        let item = field(reader, i);
        var token = item.value;
        if reader.options.columns.len == 0 {
            token.a = base + (item.start - reader.cursor.header_bytes) as u64;
        } else if goose_wire_tape::text_kind(token.kind) {
            token.a = doc.bytes.len as u64;
            if !goose_wire_tape::append_bytes(doc, ws, cell(reader, i), item.position.offset,
                token.kind == goose_wire_model::TEXT) { return false; }
        }
        if !append_token(doc, ws, item, token) { return false; }
    }
    doc.tokens[index].next = doc.tokens.len as u32;
    return true;
}
fn materialize(reader: Reader&, input: const u8[:], doc: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { goose_wire_model::SEQUENCE },
        0, input.len as u64) { return false; }
    var at = 0;
    loop {
        let result = feed(reader, input[at..], true, ws);
        at += result.consumed as i64;
        if result.status == Status.Error { return false; }
        ws.state = goose_wire_model::State.Active;
        if result.status == Status.Complete { break; }
        if result.status == Status.Header {
            if !goose_wire_tape::append_bytes(doc, ws, reader.bytes, reader.fields[0].position.offset, true) { return false; }
            // A header-only table has no map keys to carry its schema. Keep
            // the same text pool followed by exclusive little-endian ends in
            // the document's non-text arena; never invent a data record.
            if at == input.len {
                var bytes: u8[8] = [0; 8];
                for name in reader.fields {
                    let end = (name.start + name.length) as u64;
                    for i in 8 { bytes[i] = (end >> (i * 8)) as! u8; }
                    if !goose_wire_tape::append_bytes(doc, ws, bytes, name.position.offset) { return false; }
                }
            }
        } else if !append_record(reader, doc, ws) { return false; }
    }
    doc.tokens[0].next = doc.tokens.len as u32;
    doc.tokens[0].c = reader.rows;
    doc.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_DUPLICATE_KEYS;
    return goose_wire_tape::finalize(doc, ws);
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&,
                  ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var reader = Reader { options: options };
    let ready = ws.state == goose_wire_model::State.Ready;
    if !begin(reader, ws) {
        // Even a rejected first admission must invalidate a previous result.
        // A workspace already in use, on the other hand, owns its operation.
        if ready && !goose_wire_tape::reset(doc, ws) { return false; }
        return false;
    }
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 1) { return false; }
    if options.columns.len == 0 { doc.profile |= goose_wire_model::TEXT_RECORD; }
    if !materialize(reader, input, doc, ws) {
        if !goose_wire_workspace::restore(ws, reader.cursor.saved) { return false; }
        goose_wire_tape::reset(doc, ws);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}

fn admit_output(out: u8[>..<]&, count: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    return goose_wire_workspace::admit_native_bytes(ws, out.len as u64, count, at) &&
        goose_wire_workspace::admit_output(ws, count, at) && goose_wire_workspace::reserve_result(ws, count, at);
}
fn emit(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !admit_output(out, text.len as u64, ws) { return false; }
    out.append(text);
    return goose_wire_workspace::cancellation_probe(ws, text.len as u64, ws.accounting.output_bytes);
}
fn newline(options: Options, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if options.line_ending == LineEnding.LF { return emit(out, "\n", ws); }
    if options.line_ending == LineEnding.CR { return emit(out, "\r", ws); }
    return emit(out, "\r\n", ws);
}
fn preamble(options: Options, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if options.excel && !emit(out, [0xEF, 0xBB, 0xBF], ws) { return false; }
    return !options.separator_directive || (emit(out, "sep=", ws) &&
        emit(out, [separator(options)], ws) && newline(options, out, ws));
}
fn output_cell(text: const u8[:], index: i64, is_header: bool, is_null: bool, source_kind: u8,
               options: Options, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    if !goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes,
        offset, "output field exceeds string budget") { return false; }
    let sep = separator(options);
    if index != 0 && !emit(out, [sep], ws) { return false; }
    var quote = options.quote_all;
    if !is_header && options.columns.len != 0 {
        let column = options.columns[index];
        if is_null && !column.nullable {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "null in a required column");
        }
        if !is_null && column.kind != source_kind {
            var checked = goose_wire_model::Token { 0 };
            if !typed(text, column, true, checked, ws, offset) { return false; }
        }
        if !is_null && column.nullable && text.len == 0 { quote = true; }
    }
    if is_null { return true; }
    if source_kind == 0 && !goose_wire_unicode::validate_text(text, ws, offset) { return false; }
    var doubled: u64 = 0;
    var at = 0;
    while at < text.len {
        let end = at + min(128, text.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::work(ws, count, offset) { return false; }
        for byte in text[at..end] {
            if byte == options.quote && options.quote != 0 { doubled++; quote = true; }
            else if byte == sep || byte == '\r' || byte == '\n' { quote = true; }
            else if options.strict_ascii && (byte < 32 || byte >= 127) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, offset, "expected printable ASCII data");
            }
        }
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, offset) { return false; }
    }
    if quote && options.quote == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, offset, "field requires quoting");
    }
    let extra: u64 = if quote { 2 } else { 0 };
    if !goose_wire_workspace::admit_native_bytes(ws, text.len as u64, doubled + extra, offset) ||
       !admit_output(out, text.len as u64 + doubled + extra, ws) { return false; }
    if quote { out.push(options.quote); }
    at = 0;
    while at < text.len {
        let end = at + min(128, text.len - at);
        let before = out.len;
        if doubled == 0 { out.append(text[at..end]); }
        else {
            for byte in text[at..end] {
                if byte == options.quote { out.push(byte); }
                out.push(byte);
            }
        }
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, (out.len - before) as u64, offset) { return false; }
    }
    if quote { out.push(options.quote); }
    return goose_wire_workspace::cancellation_probe(ws, extra, offset);
}
fn rollback(out: u8[>..<]&, start: i64, before: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    out.resize(start, 0);
    if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - before, 0) { return false; }
    return false;
}
// Direct writing commits one complete record per call, so the caller may drain
// the destination between rows. A later failure never truncates earlier rows.
root struct Writer {
    options: Options = Options {},
    pending: u8[>..<] = [],
    active: bool = false,
    width: u64 = 0,
    rows: u64 = 0,
    identity: u64 = 0,
    generation: u64 = 0,
    binding: Binding = Binding {},
    limits: goose_wire_model::Limits = goose_wire_model::Limits {}
}
fn begin_writer(writer: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if writer.active && (writer.identity != ws.identity || writer.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "writer already active");
    }
    if !start(writer.options, ws) { return false; }
    writer.active = true;
    writer.rows = 0; writer.width = 0;
    writer.generation = ws.generation; writer.identity = ws.identity; writer.limits = ws.limits;
    writer.binding = Binding { writer.options, ws.name_profile, ws.name_binding };
    return true;
}
fn writing(writer: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !writer.active || ws.output_polling || writer.identity != ws.identity || writer.generation != ws.generation ||
       writer.limits != ws.limits || ws.state != goose_wire_model::State.Active || !matches(writer.binding, writer.options, ws) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale delimited writer");
    }
    return true;
}
fn direct_name(fields: const u8[:][:], i: u32) -> const u8[:] { fields[i] }
fn direct_record(writer: Writer&, fields: const u8[:][:], out: u8[>..<]&,
                 ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let options = writer.binding.options;
    let is_header = options.headers && writer.width == 0;
    let offset = ws.accounting.output_bytes;
    if !admit_row(writer.rows, is_header, ws, offset) ||
       !check_width(fields.len as u64, writer.width, options.headers, options, ws, offset) { return false; }
    if is_header {
        for text in fields {
            if !goose_wire_workspace::work(ws, 1, offset) ||
               !goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes,
                   offset, "column name exceeds string budget") { return false; }
        }
        let duplicate, ok = goose_wire_delimited_index::build(fields, fields.len, ws, offset, direct_name);
        if !ok { return false; }
    }
    if writer.width == 0 && !preamble(options, out, ws) { return false; }
    for text, index in fields {
        if !output_cell(text, index, is_header, false, 0, options, out, ws) { return false; }
    }
    if !newline(options, out, ws) { return false; }
    writer.width = fields.len as u64;
    if !is_header { writer.rows++; }
    return true;
}
fn append_row(writer: Writer&, fields: const u8[:][:], out: u8[>..<]&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !writing(writer, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let before = ws.accounting.result_bytes;
    let length = out.len;
    let ok = direct_record(writer, fields, out, ws);
    if !goose_wire_workspace::restore(ws, saved) || !ok { return rollback(out, length, before, ws); }
    return true;
}
// Send(state, bytes) -> bool atomically accepts one encoded record. A sink
// that needs partial writes may instead drain append_row's caller-owned out.
// The result budget only needs to hold one row; output volume stays monotonic.
fn send_row<S, Send>(writer: Writer&, fields: const u8[:][:], ws: goose_wire_workspace::DecodeWorkspace&,
                     state: S&) -> bool {
    let rows = writer.rows;
    let previous = writer.width;
    if !append_row(writer, fields, writer.pending, ws) { return false; }
    let size = writer.pending.len as u64;
    let offset = ws.accounting.output_bytes - size;
    let admitted = goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.SinkPoll, offset) &&
        goose_wire_workspace::work(ws, 1, offset);
    ws.output_polling = true;
    let accepted = admitted && Send(state, writer.pending[..]);
    ws.output_polling = false;
    writer.pending.resize(0, 0);
    if !goose_wire_workspace::release_result(ws, size, offset) { return false; }
    if !accepted {
        writer.rows = rows; writer.width = previous;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.IO, offset, "record sink rejected output");
    }
    return ws.error.category == goose_wire_error::Category.None;
}
fn finish_writer(writer: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !writing(writer, ws) || !goose_wire_workspace::work(ws, 0, ws.accounting.output_bytes) { return false; }
    if writer.options.headers && writer.width == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "missing header row");
    }
    writer.active = false;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write_row(fields: const u8[:][:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
             options: Options = Options {}) -> bool {
    var writer = Writer { options: options };
    if !begin_writer(writer, ws) { return false; }
    let before = ws.accounting.result_bytes;
    let length = out.len;
    if !append_row(writer, fields, out, ws) { return false; }
    if !finish_writer(writer, ws) { return rollback(out, length, before, ws); }
    return true;
}

fn sequence(kind: u8) -> bool {
    kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT
}
fn token_bytes(doc: goose_wire_tape::DocumentOwner&, token: goose_wire_model::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn write_scalar(doc: goose_wire_tape::DocumentOwner&, index: u32, column: i64, options: Options,
                out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    var token = doc.tokens[index];
    var depth: u64 = 2;
    var at = index;
    while token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE {
        if !goose_wire_workspace::admit_depth(ws, depth, 1, offset) || !goose_wire_workspace::work(ws, 1, offset) { return false; }
        depth++; at++;
        ws.accounting.max_depth = max(ws.accounting.max_depth, depth as u32);
        token = doc.tokens[at];
    }
    var kind = token.kind;
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::DECIMAL {
        if kind == goose_wire_model::DECIMAL && !goose_wire_number::admit_bytes(0, token.b, ws, offset) { return false; }
        return output_cell(token_bytes(doc, token), column, false, false, kind, options, out, ws);
    }
    let is_null = kind == goose_wire_model::NULL || kind == goose_wire_model::NONE ||
        kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT;
    var text: u8[..64] = [];
    if !goose_wire_workspace::work(ws, 1, offset) { return false; }
    if kind == goose_wire_model::BOOL { text.append(if token.a == 0 { "false" } else { "true" }); }
    else if kind == goose_wire_model::CHAR {
        if !goose_wire_unicode::append_scalar(text, token.a as u32) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, offset, "invalid character");
        }
    } else if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::Int128 { token.a, token.b });
    } else if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::UInt128 { token.a, token.b });
    } else if kind == goose_wire_model::F16 || kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        // A shortest decimal only round-trips at its own precision. Convert
        // in binary first when a schema selects a different float width.
        let target = if options.columns.len == 0 { kind } else { options.columns[column].kind };
        var finite = false;
        if kind == goose_wire_model::F64 {
            let value = binary::f64_of_bits(token.a);
            if target == goose_wire_model::F32 {
                kind = goose_wire_model::F32;
                finite = goose_wire_number::append_f32(text, value as f32);
            } else { finite = goose_wire_number::append_f64(text, value); }
        } else {
            let value = if kind == goose_wire_model::F32 { binary::f32_of_bits(token.a as u32) }
                else { goose_wire_number::widen_half(token.a as u16) };
            if target == goose_wire_model::F64 {
                kind = goose_wire_model::F64;
                finite = goose_wire_number::append_f64(text, value);
            } else {
                kind = goose_wire_model::F32;
                finite = goose_wire_number::append_f32(text, value);
            }
        }
        if !finite { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "nonfinite float field"); }
    } else if !is_null {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, offset, "expected a scalar field");
    }
    if (kind >= goose_wire_model::I8 && kind <= goose_wire_model::F64 || kind == goose_wire_model::F16) &&
       !goose_wire_number::admit_bytes(0, text.len as u64, ws, offset) { return false; }
    return output_cell(text, column, false, is_null, kind, options, out, ws);
}
struct MapNames { doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, base: i64 }
fn map_name(names: const MapNames&, index: u32) -> const u8[:] {
    return token_bytes(names.doc, names.doc.tokens[names.ws.slots[names.base + index].field]);
}
fn map_columns(doc: goose_wire_tape::DocumentOwner&, row: u32, first: bool, slots: i64, indices: i64,
               options: Options, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    let count = doc.tokens[row].c as i64;
    let names = MapNames { doc, ws, slots };
    if first && !goose_wire_workspace::reserve_array(ws, count as u64,
        storage_size(goose_wire_workspace::Slot { 0, 0, 0, false }), offset) { return false; }
    var key = row + 1;
    for i in count {
        if !goose_wire_workspace::work(ws, 1, offset) { return false; }
        let token = doc.tokens[key];
        if token.kind != goose_wire_model::TEXT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "column names must be text");
        }
        if !goose_wire_workspace::admit_extent(ws, 0, token.b, ws.limits.string_bytes, offset, "column name exceeds string budget") { return false; }
        if first {
            ws.slots.push(goose_wire_workspace::Slot { key, token.next, 0, true });
            if !output_cell(token_bytes(doc, token), i, true, false, token.kind, options, out, ws) { return false; }
        } else {
            // Parsed rows point into the same header pool. Comparing the
            // contents again costs header bytes × rows on a narrow table.
            let expected = doc.tokens[ws.slots[slots + i].field];
            var column = i as u32;
            if token.a != expected.a || token.b != expected.b {
                let found, ok = goose_wire_delimited_index::lookup(names, indices, column, token_bytes(doc, token), ws, offset, map_name);
                if !ok { return false; }
                column = found;
            }
            let slot .= ws.slots[slots + column];
            if slot.present { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, offset, "duplicate row field"); }
            slot.present = true; slot.start = token.next;
        }
        key = doc.tokens[token.next].next;
    }
    if first {
        let duplicate, ok = goose_wire_delimited_index::build(names, count, ws, offset, map_name);
        if !ok || !newline(options, out, ws) { return false; }
    }
    return true;
}
fn write_empty_header(doc: goose_wire_tape::DocumentOwner&, options: Options, out: u8[>..<]&,
                      ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let pool = doc.decoded_text_bytes;
    if pool > doc.bytes.len as u64 || (doc.bytes.len as u64 - pool) % 8 != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid header index");
    }
    let count = (doc.bytes.len - pool as i64) / 8;
    if !admit_row(0, true, ws, 0) || !check_width(count as u64, 0, true, options, ws, 0) ||
       !preamble(options, out, ws) { return false; }
    var start: u64 = 0;
    for i in count {
        let end = binary::u64le(doc.bytes, pool as i64 + i * 8);
        if end < start || end > pool || i == count - 1 && end != pool {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid header span");
        }
        if !output_cell(doc.bytes[(start as i64)..(end as i64)], i, true, false, 0, options, out, ws) { return false; }
        start = end;
    }
    return newline(options, out, ws);
}
fn write_table(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options) -> bool {
    let table, ok = goose_wire_tape::read(root, ws);
    if !ok { return false; }
    if !sequence(table.kind) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected a sequence of rows");
    }
    if !goose_wire_workspace::admit_extent(ws, 0, table.c, ws.limits.elements, 0, "too many rows") { return false; }
    if table.c == 0 && root.index == 0 && root.owner.domain == goose_wire_model::Domain.Wire &&
       (root.owner.format == goose_wire_model::Format.CSV || root.owner.format == goose_wire_model::Format.TSV) &&
       root.owner.bytes.len != 0 {
        return write_empty_header(root.owner, options, out, ws);
    }
    if table.c == 0 && options.headers {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "empty table has no column names");
    }
    if !preamble(options, out, ws) { return false; }
    let slots = ws.slots.len;
    let indices = ws.indices.len;
    var previous: u64 = 0;
    var named = options.headers;
    var row = root.index + 1;
    for index in 0..table.c as i64 {
        let record = root.owner.tokens[row];
        let offset = ws.accounting.output_bytes;
        if index == 0 && (record.kind == goose_wire_model::MAP || record.kind == goose_wire_model::STRUCT) { named = true; }
        if (named && record.kind != goose_wire_model::MAP && record.kind != goose_wire_model::STRUCT) ||
           (!named && !sequence(record.kind)) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "expected uniform named or positional rows");
        }
        if !admit_row(index as u64, false, ws, offset) ||
           !check_width(record.c, previous, named, options, ws, offset) { return false; }
        if named && !map_columns(root.owner, row, index == 0, slots, indices, options, out, ws) { return false; }
        var value = row + 1;
        for i in 0..record.c as i64 {
            if named { value = ws.slots[slots + i].start; ws.slots[slots + i].present = false; }
            if !write_scalar(root.owner, value, i, options, out, ws) { return false; }
            value = root.owner.tokens[value].next;
        }
        if !newline(options, out, ws) { return false; }
        previous = record.c;
        row = record.next;
    }
    return true;
}
// Maps and generated structs imply a header; subsequent maps may have a
// different key order, never missing, unknown, duplicate or non-text keys.
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !start(options, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let length = out.len;
    let before = ws.accounting.result_bytes;
    let ok = write_table(root, out, ws, options);
    if !goose_wire_workspace::restore(ws, saved) || !ok { return rollback(out, length, before, ws); }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
