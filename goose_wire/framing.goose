namespace goose_wire_framing;
import std;
import model;
import error;
import workspace;
import tape;
import json_format;

// Boundary scanners take an append-only retained input slice. scan never moves
// backwards across NeedInput; position commits only complete records. A Record
// is a bounded source [start,end), excluding transport delimiters.
enum Status { Record, NeedInput, End, Error }
struct Record { index: u64 = 0, start: i64 = 0, end: i64 = 0, next: i64 = 0 }
struct Reader {
    position: i64 = 0,
    scan: i64 = 0,
    record_index: u64 = 0,
    profile: u8 = 0,
    state: u8 = 0,
    length: u64 = 0,
    payload: i64 = 0,
    failed: bool = false,
    recoverable: bool = false
}
struct Diagnostic { record_index: u64, absolute_offset: u64, error: goose_wire_error::Error }
fn diagnostic(record: Record, error: goose_wire_error::Error) -> Diagnostic {
    var absolute = error;
    absolute.offset += record.start as u64;
    return Diagnostic { record.index, absolute.offset, absolute };
}
fn check(reader: Reader&, data: const u8[:], profile: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.state != goose_wire_model::State.Active || reader.failed || (reader.profile != 0 && reader.profile != profile) || reader.position < 0 || reader.scan < reader.position || reader.scan > data.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid framing reader or retained source");
    }
    reader.profile = profile;
    return true;
}
fn fail(reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
        offset: u64, detail: const u8[:]) -> Status {
    reader.failed = true;
    // Only a per-record framing rejection is recoverable. In particular a
    // global input/work limit can have the same category as an oversized record.
    reader.recoverable = reader.profile == 3;
    goose_wire_workspace::fail(ws, category, offset, detail);
    return Status.Error;
}
fn scan_byte(reader: Reader&, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u8, bool {
    if !goose_wire_workspace::admit_input(ws, 1, reader.scan as u64) || !goose_wire_workspace::work(ws, 1, reader.scan as u64) { reader.failed = true; return 0, false; }
    let byte = data[reader.scan];
    reader.scan++;
    if !goose_wire_workspace::cancellation_probe(ws, 1, reader.scan as u64) { reader.failed = true; return 0, false; }
    return byte, true;
}
fn commit_record(reader: Reader&, record: Record&, start: i64, end: i64, next: i64) -> Status {
    record = Record { reader.record_index, start, end, next };
    reader.record_index++;
    reader.position = next;
    reader.scan = next;
    reader.state = 0;
    reader.length = 0;
    return Status.Record;
}
fn length_next(data: const u8[:], reader: Reader&, final: bool, maximum: u64,
               record: Record&, ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    if !check(reader, data, 1, ws) { return Status.Error; }
    if reader.state == 0 {
        if reader.scan == data.len { return if final { Status.End } else { Status.NeedInput }; }
        reader.state = 1;
    }
    while reader.state == 1 && reader.scan - reader.position < 4 && reader.scan < data.len {
        let byte, ok = scan_byte(reader, data, ws);
        if !ok { return Status.Error; }
        reader.length = (reader.length << 8) | byte as u64;
    }
    if reader.state == 1 {
        if reader.scan - reader.position < 4 {
            if !final { return Status.NeedInput; }
            return fail(reader, ws, goose_wire_error::Category.UnexpectedEnd, reader.scan as u64, "truncated u32 big endian frame length");
        }
        if reader.length > maximum { return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.position as u64, "frame exceeds configured maximum"); }
        reader.payload = reader.scan;
        reader.state = 2;
    }
    let available = min(reader.length - (reader.scan - reader.payload) as u64, (data.len - reader.scan) as u64);
    if !goose_wire_workspace::admit_input(ws, available, reader.scan as u64) || !goose_wire_workspace::work(ws, available, reader.scan as u64) { reader.failed = true; return Status.Error; }
    reader.scan += available as i64;
    if (reader.scan - reader.payload) as u64 != reader.length {
        if !final { return Status.NeedInput; }
        return fail(reader, ws, goose_wire_error::Category.UnexpectedEnd, reader.scan as u64, "truncated binary frame payload");
    }
    return commit_record(reader, record, reader.payload, reader.scan, reader.scan);
}
fn whitespace(byte: u8) -> bool { byte == ' ' || byte == '\t' || byte == '\r' || byte == '\n' }
fn nonblank(data: const u8[:]) -> bool {
    for byte in data { if !whitespace(byte) { return true; } }
    return false;
}
fn json_lines_next(data: const u8[:], reader: Reader&, final: bool, maximum: u64,
                   record: Record&, ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    if !check(reader, data, 2, ws) { return Status.Error; }
    while reader.scan < data.len {
        let byte, ok = scan_byte(reader, data, ws);
        if !ok { return Status.Error; }
        if byte == '\n' {
            var end = reader.scan - 1;
            if end > reader.position && data[end - 1] == '\r' { end--; }
            if (end - reader.position) as u64 > maximum { return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.position as u64, "JSON Lines record exceeds maximum"); }
            if !nonblank(data[reader.position..end]) { return fail(reader, ws, goose_wire_error::Category.Syntax, reader.position as u64, "blank JSON Lines record"); }
            return commit_record(reader, record, reader.position, end, reader.scan);
        }
        // One additional CR may be part of the CRLF terminator.
        if (reader.scan - reader.position) as u64 > maximum && !(byte == '\r' && (reader.scan - reader.position) as u64 - 1 == maximum) {
            return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.position as u64, "JSON Lines record exceeds maximum");
        }
    }
    if !final { return Status.NeedInput; }
    if reader.position == data.len { return Status.End; }
    if (reader.scan - reader.position) as u64 > maximum { return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.position as u64, "JSON Lines record exceeds maximum"); }
    if !nonblank(data[reader.position..reader.scan]) { return fail(reader, ws, goose_wire_error::Category.Syntax, reader.position as u64, "blank JSON Lines record"); }
    return commit_record(reader, record, reader.position, reader.scan, reader.scan);
}
// RFC 7464 sections 2.1 and 2.4: RS, not LF, discovers record boundaries;
// consecutive RS bytes are ignored. Non-self-delimited scalar records require
// trailing JSON whitespace, preventing acceptance of a truncated numeric prefix.
fn rfc7464_next(data: const u8[:], reader: Reader&, final: bool, maximum: u64,
                record: Record&, ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    if !check(reader, data, 3, ws) { return Status.Error; }
    while reader.scan < data.len {
        if reader.state == 0 {
            let byte, ok = scan_byte(reader, data, ws);
            if !ok { return Status.Error; }
            if byte != 0x1E { return fail(reader, ws, goose_wire_error::Category.Syntax, (reader.scan - 1) as u64, "JSON sequence record requires RS"); }
            reader.payload = reader.scan; reader.state = 1;
            continue;
        }
        if data[reader.scan] == 0x1E {
            if reader.scan == reader.payload {
                let byte, ok = scan_byte(reader, data, ws);
                if !ok { return Status.Error; }
                reader.payload = reader.scan;
                continue;
            }
            break;
        }
        let byte, ok = scan_byte(reader, data, ws);
        if !ok { return Status.Error; }
        if (reader.scan - reader.payload) as u64 > maximum { return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.payload as u64, "JSON sequence record exceeds maximum"); }
    }
    if reader.state == 0 { return if final { Status.End } else { Status.NeedInput }; }
    if reader.scan == data.len && !final { return Status.NeedInput; }
    if reader.scan == reader.payload {
        reader.position = reader.scan; reader.state = 0;
        return Status.End;
    }
    var first = reader.payload;
    while first < reader.scan && whitespace(data[first]) { first++; }
    if first == reader.scan { return fail(reader, ws, goose_wire_error::Category.Syntax, reader.payload as u64, "empty JSON sequence record"); }
    let lead = data[first];
    if lead != '{' && lead != '[' && lead != '"' && !whitespace(data[reader.scan - 1]) {
        return fail(reader, ws, goose_wire_error::Category.UnexpectedEnd, reader.scan as u64, "JSON sequence scalar lacks whitespace terminator");
    }
    return commit_record(reader, record, reader.payload, reader.scan, reader.scan);
}
// Explicit recovery never runs as a side effect of parsing a record. Reset only
// record-local diagnostics; accepted input/work accounting remains monotonic.
fn rfc7464_recover(data: const u8[:], reader: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !reader.recoverable || ws.state != goose_wire_model::State.Failed ||
       reader.scan < reader.position || reader.scan > data.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "recovery requires a damaged RFC7464 record and retained source");
    }
    let damaged = ws.error;
    reader.recoverable = false;
    goose_wire_error::clear(ws.error);
    ws.accounting.error_detail_bytes = 0;
    ws.state = goose_wire_model::State.Active;
    if !goose_wire_workspace::work(ws, 0, reader.scan as u64) { return false; }
    while reader.scan < data.len && data[reader.scan] != 0x1E {
        let byte, ok = scan_byte(reader, data, ws);
        if !ok { return false; }
    }
    if reader.scan == data.len {
        // More data may arrive. Retain the original diagnostic and resume
        // after the bytes just examined, without admitting them twice.
        reader.recoverable = true;
        ws.error = damaged;
        ws.accounting.error_detail_bytes = damaged.detail.len as u64;
        ws.state = goose_wire_model::State.Failed;
        return false;
    }
    reader.position = reader.scan; reader.state = 0; reader.failed = false;
    reader.record_index++;
    return true;
}
// Call with a separate Ready parser workspace. Exact parsing is bounded to this
// record and cannot consume the following frame. diagnostic() adds its offset.
fn parse_json_record(data: const u8[:], record: Record, owner: goose_wire_tape::DocumentOwner&,
                     ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if record.start < 0 || record.end < record.start || record.end > data.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid JSON record bounds");
    }
    return goose_wire_json::parse_document(data[record.start..record.end], owner, ws);
}
fn append_output(out: u8[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_model::within(ws.accounting.output_bytes, bytes.len as u64, ws.limits.output_bytes) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, out.len as u64, "framed output limit exceeded"); }
    if !goose_wire_workspace::work(ws, bytes.len as u64, out.len as u64) { return false; }
    ws.accounting.output_bytes += bytes.len as u64;
    out.append(bytes);
    return true;
}
fn length_encode(payload: const u8[:], out: u8[>..<]&, maximum: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if payload.len as u64 > maximum || payload.len as u64 > 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "payload exceeds u32 frame profile"); }
    let length = payload.len as u32;
    let header: u8[4] = [(length >> 24) as u8, ((length >> 16) & 255) as u8, ((length >> 8) & 255) as u8, (length & 255) as u8];
    let start = out.len;
    if !append_output(out, header, ws) || !append_output(out, payload, ws) { out.resize(start, 0); return false; }
    return true;
}
// The boundary encoders accept already validated JSON records. For untrusted
// bytes use parse_json_record first; no raw JSON byte API implies validation.
fn json_lines_encode_validated(payload: const u8[:], out: u8[>..<]&, maximum: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if payload.len as u64 > maximum { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON Lines record exceeds maximum"); }
    if !nonblank(payload) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "blank JSON Lines record"); }
    for byte in payload { if byte == '\n' || byte == '\r' { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "JSON Lines payload spans physical lines"); } }
    let start = out.len;
    if !append_output(out, payload, ws) || !append_output(out, "\n", ws) { out.resize(start, 0); return false; }
    return true;
}
fn rfc7464_encode_validated(payload: const u8[:], out: u8[>..<]&, maximum: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if payload.len as u64 >= maximum { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON sequence record including LF exceeds maximum"); }
    if !nonblank(payload) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "blank JSON sequence record"); }
    for byte in payload { if byte == 0x1E { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "unescaped RS in JSON sequence payload"); } }
    let start = out.len;
    if !append_output(out, "\x1E", ws) || !append_output(out, payload, ws) || !append_output(out, "\n", ws) { out.resize(start, 0); return false; }
    return true;
}
// Cheshire/Baker COBS (1999), ordinary 0xFF blocks, zero delimiter included.
// https://www.stuartcheshire.org/papers/COBSforToN.pdf section III and appendix.
fn cobs_encode(payload: const u8[:], out: u8[>..<]&, maximum: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if payload.len as u64 > maximum { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "COBS payload exceeds maximum"); }
    let start = out.len;
    var position: i64 = 0;
    while true {
        let begin = position;
        while position < payload.len && payload[position] != 0 && position - begin < 254 { position++; }
        let count = position - begin;
        let code: u8[1] = [(count + 1) as u8];
        if !append_output(out, code, ws) || !append_output(out, payload[begin..position], ws) { out.resize(start, 0); return false; }
        if count == 254 {
            if position == payload.len { break; }
        } else if position == payload.len { break; }
        else { position++; }
    }
    let delimiter: u8[1] = [0];
    if !append_output(out, delimiter, ws) { out.resize(start, 0); return false; }
    return true;
}
fn cobs_next(data: const u8[:], reader: Reader&, final: bool, maximum: u64,
             record: Record&, ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    if !check(reader, data, 4, ws) { return Status.Error; }
    while reader.scan < data.len {
        let byte, ok = scan_byte(reader, data, ws);
        if !ok { return Status.Error; }
        if byte == 0 {
            if reader.scan - 1 == reader.position { return fail(reader, ws, goose_wire_error::Category.Syntax, reader.position as u64, "empty COBS code stream"); }
            return commit_record(reader, record, reader.position, reader.scan - 1, reader.scan);
        }
        // Encoded-size bound is checked independently of decoded payload size.
        if (reader.scan - reader.position) as u64 > maximum { return fail(reader, ws, goose_wire_error::Category.LimitExceeded, reader.position as u64, "COBS encoded frame exceeds maximum"); }
    }
    if !final { return Status.NeedInput; }
    if reader.scan == reader.position { return Status.End; }
    return fail(reader, ws, goose_wire_error::Category.UnexpectedEnd, reader.scan as u64, "COBS frame lacks zero delimiter");
}
fn cobs_decode(encoded: const u8[:], out: u8[>..<]&, maximum: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = out.len;
    var position: i64 = 0;
    if encoded.len == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "COBS code stream is empty"); }
    while position < encoded.len {
        let code = encoded[position];
        position++;
        let count = code as i64 - 1;
        if code == 0 || count > encoded.len - position { out.resize(start, 0); return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, (position - 1) as u64, "invalid COBS block length"); }
        for i in count { if encoded[position + i] == 0 { out.resize(start, 0); return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, (position + i) as u64, "zero inside COBS block"); } }
        let zero = code != 255 && position + count < encoded.len;
        let amount = count as u64 + (if zero { 1 as u64 } else { 0 as u64 });
        if !goose_wire_model::within((out.len - start) as u64, amount, maximum) { out.resize(start, 0); return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, position as u64, "decoded COBS payload exceeds maximum"); }
        if !goose_wire_workspace::work(ws, count as u64 + 1, position as u64) || !append_output(out, encoded[position..position + count], ws) { out.resize(start, 0); return false; }
        position += count;
        if zero { let byte: u8[1] = [0]; if !append_output(out, byte, ws) { out.resize(start, 0); return false; } }
    }
    return true;
}
