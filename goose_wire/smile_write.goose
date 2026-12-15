namespace goose_wire_smile;
import std;
import binary;
import model;
import tape;
import workspace;
import error;
import number;
import numeric_limb;
import unicode;
import name_index;
import siphash;
import stream;
import smile_common;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

struct Output { data: u8[>..<]&, ws: w::DecodeWorkspace&, spool: bool = false }
fn emit(out: Output&, bytes: const u8[:]) -> bool {
    let n = bytes.len as u64;
    let at = out.ws.accounting.output_bytes;
    if !w::admit_native_bytes(out.ws, out.data.len as u64, n, at) || !w::admit_output(out.ws, n, at) { return false; }
    if out.spool {
        if !w::reserve_component(out.ws, m::MemoryComponent.ByteSpool, n, at) { return false; }
    } else if !w::reserve_result(out.ws, n, at) { return false; }
    var i: i64 = 0;
    while i < bytes.len {
        let end = i + min(256, bytes.len - i);
        out.data.append(bytes[i..end]);
        if !w::cancellation_probe(out.ws, (end - i) as u64, at + i as u64) { return false; }
        i = end;
    }
    return true;
}
fn one(out: Output&, byte: u8) -> bool {
    let data: u8[1] = [byte];
    return emit(out, data);
}
fn emit_vint(out: Output&, value: u64, wide: bool = false) -> bool {
    var data: u8[10] = [0; 10];
    data[9] = 128 | (value & 63) as u8;
    var index: i64 = 9;
    var high = value >> 6;
    while high != 0 { index--; data[index] = (high & 127) as u8; high >>= 7; }
    // A 0x25 token always has at least four full septets and a final byte.
    return emit(out, data[(if wide { min(index, 5) } else { index })..]);
}
// Smile 1.0.7, Tokens: general. Seven input octets map to eight output
// septets; use a bounded multiple of seven to keep carries local to a block.
fn safe_bytes(out: Output&, data: const u8[:], prefix: bool = true) -> bool {
    if data.len > 0x7FFFFFFF { return w::fail(out.ws, e::Category.InvalidLength, out.ws.accounting.output_bytes, "Smile binary length exceeds signed 32-bit range"); }
    if prefix && !emit_vint(out, data.len as u64) { return false; }
    var at: i64 = 0;
    var buffer: u8[..256] = [];
    while at < data.len {
        let end = at + min(224, data.len - at);
        if !w::work(out.ws, (end - at) as u64, out.ws.accounting.output_bytes) { return false; }
        var bits: u32 = 0;
        var count: u32 = 0;
        buffer.resize(0, 0);
        for byte in data[at..end] {
            bits = (bits << 8) | byte; count += 8;
            while count >= 7 { count -= 7; buffer.push(((bits >> count) & 127) as u8); }
        }
        if count != 0 { buffer.push((bits & ((1 as u32 << count) - 1)) as u8); }
        if !emit(out, buffer) { return false; }
        at = end;
    }
    return true;
}
fn signed_bytes(out: Output&, data: const u8[:]) -> bool {
    var i: i64 = 0;
    while i + 1 < data.len && ((data[i] == 0 && data[i+1] < 128) || (data[i] == 255 && data[i+1] >= 128)) {
        if !w::work(out.ws, 1, out.ws.accounting.output_bytes) { return false; }
        i++;
    }
    return goose_wire_number::admit_bytes(0, (data.len - i) as u64, out.ws, out.ws.accounting.output_bytes) && safe_bytes(out, data[i..]);
}
fn limb_byte(digits: const u32[:], index: i64, sign: u8) -> u8 {
    if index == digits.len * 4 { return sign; }
    return ((digits[index / 4] >> (8 * (index % 4))) & 255) as u8;
}
fn write_integer(out: Output&, token: m::Token) -> bool {
    if token.kind == m::I128 || token.kind == m::U128 || (token.kind == m::U64 && token.a >> 63 != 0) {
        var data: u8[17] = [0; 17];
        if token.kind == m::I128 && token.b >> 63 != 0 { data[0] = 255; }
        for i in 8 {
            data[8 - i] = ((token.b >> (8 * i)) & 255) as u8;
            data[16 - i] = ((token.a >> (8 * i)) & 255) as u8;
        }
        return one(out, BIG_INTEGER) && signed_bytes(out, data);
    }
    let bits = zig(token.a as! i64);
    if bits < 32 { return one(out, 0xC0 + bits as u8); }
    return one(out, if bits <= 0xFFFFFFFF { 0x24 } else { 0x25 }) && emit_vint(out, bits);
}
fn write_float(out: Output&, token: m::Token) -> bool {
    let wide = token.kind == m::F64;
    var data: u8[11] = [0; 11];
    let n: i64 = if wide { 10 } else { 5 };
    data[0] = if wide { 0x29 } else { 0x28 };
    var bits = token.a;
    if token.kind == m::F16 { bits = binary::bits_of_f32(goose_wire_number::widen_half(token.a as u16)); }
    for i in n { data[n - i] = (bits & 127) as u8; bits >>= 7; }
    return emit(out, data[..(n + 1)]);
}
// Keep the unscaled integer and the scale independent: Decimal.scan is a
// conversion-oriented scanner which strips trailing zeroes and caps exponents.
// Re-read the validated exponent with the full BigDecimal scale range, never
// expanding a power of ten. No signed zero exists in Java BigDecimal.
fn coefficient(out: Output&, text: const u8[:], kind: u8, digits: u32[>..<]&, extra_scale: i32) -> bool {
    let at = out.ws.accounting.output_bytes;
    let decimal, valid = goose_wire_number::scan(text, out.ws, at);
    if !valid { return false; }
    if decimal.negative && decimal.digits == 0 { return w::fail(out.ws, e::Category.Range, at, "Smile BigDecimal cannot preserve negative zero"); }
    var i = decimal.start;
    var fraction: i64 = 0;
    var dot = false;
    var part: u32 = 0;
    var factor: u32 = 1;
    var pending: u64 = 0;
    if !w::work(out.ws, text.len as u64, at) { return false; }
    while i < text.len && text[i] != 'e' && text[i] != 'E' {
        let byte = text[i]; i++;
        if !goose_wire_numeric_limb::progress(out.ws, pending, at) { return false; }
        if byte == '.' { dot = true; continue; }
        if dot { fraction++; }
        part = part * 10 + (byte - '0'); factor *= 10;
        if factor == 1000000000 {
            if !goose_wire_numeric_limb::multiply(digits, factor, part, out.ws, at) { return false; }
            part = 0; factor = 1;
        }
    }
    if factor > 1 && !goose_wire_numeric_limb::multiply(digits, factor, part, out.ws, at) { return false; }
    let has_exponent = i < text.len;
    var exponent: i64 = 0;
    if has_exponent {
        i++;
        let negative = text[i] == '-';
        if negative || text[i] == '+' { i++; }
        while i < text.len {
            let digit = (text[i] - '0') as i64;
            if exponent > (fraction + 2147483648 - digit) / 10 { return w::fail(out.ws, e::Category.Range, at, "Smile decimal scale out of range"); }
            exponent = exponent * 10 + digit; i++;
            if !goose_wire_numeric_limb::progress(out.ws, pending, at) { return false; }
        }
        if negative { exponent = -exponent; }
    }
    if !goose_wire_numeric_limb::finish(out.ws, pending, at) { return false; }
    let scale = fraction - exponent + extra_scale;
    if scale < -2147483648 || scale > 2147483647 { return w::fail(out.ws, e::Category.Range, at, "Smile decimal scale out of range"); }
    if kind == BIG_INTEGER && (dot || has_exponent) { return w::fail(out.ws, e::Category.TypeMismatch, at, "Smile BigInteger requires integral digits"); }
    if kind == BIG_DECIMAL || dot || has_exponent {
        if !one(out, BIG_DECIMAL) || !emit_vint(out, zig(scale)) { return false; }
    } else if !one(out, BIG_INTEGER) { return false; }
    // Negate from the least significant end, then stream the limbs directly
    // in big-endian order: no coefficient-sized wire scratch allocation.
    if !w::work(out.ws, digits.len as u64 * 5 + 1, at) { return false; }
    var carry: u64 = if decimal.negative { 1 } else { 0 };
    if decimal.negative {
        for j in digits.len {
            let v = (~digits[j]) + carry;
            digits[j] = v as! u32; carry = v >> 32;
            if !goose_wire_numeric_limb::progress(out.ws, pending, at) { return false; }
        }
    }
    if !goose_wire_numeric_limb::finish(out.ws, pending, at) { return false; }
    let sign: u8 = if decimal.negative { 255 } else { 0 };
    var pos = digits.len * 4;
    while pos > 0 && limb_byte(digits, pos, sign) == sign &&
          (limb_byte(digits, pos - 1, sign) >> 7) == (sign >> 7) { pos--; }
    let length = pos as u64 + 1;
    if length > 0x7FFFFFFF { return w::fail(out.ws, e::Category.InvalidLength, at, "Smile coefficient exceeds signed 32-bit length"); }
    if !goose_wire_number::admit_bytes(0, length, out.ws, at) || !emit_vint(out, length) { return false; }
    var chunk: u8[..224] = [];
    while pos >= 0 {
        chunk.push(limb_byte(digits, pos, sign));
        if pos == 0 || chunk.len == 224 {
            if !w::cancellation_probe(out.ws, chunk.len as u64, at) || !safe_bytes(out, chunk, false) { return false; }
            chunk.resize(0, 0);
        }
        pos--;
    }
    return true;
}
fn write_decimal(out: Output&, text: const u8[:], kind: u8, extra_scale: i32 = 0) -> bool {
    let at = out.ws.accounting.output_bytes;
    if !goose_wire_number::admit_bytes(0, text.len as u64, out.ws, at) { return false; }
    // Nine decimal digits fit a u32. Each multiply across the caller-owned
    // limb vector is charged separately; no per-group allocations are needed.
    let capacity = ((text.len as u64 + 8) / 9) * 4;
    if !w::reserve(out.ws, capacity, at) { return false; }
    let ok = coefficient(out, text, kind, out.ws.numeric_numerator, extra_scale);
    out.ws.numeric_numerator.resize(0, 0);
    return w::release_scratch(out.ws, capacity, at) && ok;
}

// Smile's tumbling windows clear on the next *literal*, not on lookup at
// size 1024. Use separate bounded chains as in SmileGenerator._addSeenName,
// storing byte offsets rather than copied strings. Full equality is mandatory.
// https://github.com/FasterXML/smile-format-specification/blob/master/smile-specification.md#resolved-shared-string-references
struct Entry { start: u64, length: u64, hash: u32, link: u16 }
root struct Dictionary { heads: u16[128] = [0; 128], entries: Entry[>..<] = [], count: u16 = 0 }
fn hash_text(text: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> u64, bool {
    if ws.name_profile == m::DynamicNameProfile.HostSecret { return goose_wire_name_index::hash(text, ws, at); }
    // The entropy-free profile still bounds all chains and charges all probes.
    var state = goose_wire_siphash::begin(0, 0);
    for byte in text {
        if !w::key_work(ws, 1, at) { return 0, false; }
        goose_wire_siphash::byte(state, byte);
    }
    return goose_wire_siphash::finish(state), true;
}
fn lookup(dict: Dictionary&, doc: t::DocumentOwner&, start: u64, text: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> i64, bool {
    let hash, valid = hash_text(text, ws, at);
    if !valid { return -1, false; }
    let bucket = (hash & 127) as i64;
    let fingerprint = (hash >> 32) as u32;
    var link = dict.heads[bucket];
    while link != 0 {
        if !w::key_work(ws, 1, at) { return -1, false; }
        let entry = dict.entries[link - 1];
        if entry.hash == fingerprint && entry.length == text.len as u64 {
            var i: i64 = 0;
            while i < text.len {
                let end = i + min(128, text.len - i);
                if !w::key_work(ws, (end - i) as u64, at) { return -1, false; }
                if doc.bytes[(entry.start as i64 + i)..(entry.start as i64 + end)] != text[i..end] { break; }
                i = end;
            }
            if i == text.len { return link as i64 - 1, true; }
        }
        link = entry.link;
    }
    if dict.count == 1024 {
        if !w::key_work(ws, 128, at) { return -1, false; }
        dict.heads = [0; 128]; dict.count = 0;
    }
    let index = dict.count;
    dict.count++;
    // 0xFE and 0xFF cannot be second bytes of shared references. A transient
    // Char buffer likewise consumes a literal index but never escapes the call.
    if (index & 255) < 254 && start != 0xFFFFFFFFFFFFFFFF {
        let item = Entry { start, text.len as u64, fingerprint, dict.heads[bucket] };
        if index >= dict.entries.len {
            if !w::reserve_array(ws, index as u64 + 1 - dict.entries.len as u64, storage_size(item), at) { return -1, false; }
            dict.entries.resize(index as i64 + 1, item);
        } else { dict.entries[index] = item; }
        dict.heads[bucket] = index + 1;
    }
    return -1, true;
}
fn write_text(out: Output&, doc: t::DocumentOwner&, dict: Dictionary&, key: bool, share: bool, start: u64, text: const u8[:]) -> bool {
    let at = out.ws.accounting.output_bytes;
    if text.len == 0 { return one(out, 0x20); }
    if text.len as u64 > out.ws.limits.string_bytes { return w::fail(out.ws, e::Category.LimitExceeded, at, "Smile text exceeds limit"); }
    if share && (key || text.len <= 64) {
        let index, ok = lookup(dict, doc, start, text, out.ws, at);
        if !ok { return false; }
        if index >= 0 {
            if key && index < 64 { return one(out, 0x40 + index as u8); }
            if !key && index < 31 { return one(out, 1 + index as u8); }
            let code: u8 = if key { 0x30 } else { 0xEC };
            return one(out, code | (index >> 8) as u8) && one(out, (index & 255) as u8);
        }
    }
    // Text and variant names have already passed tape UTF-8 publication. Long
    // names have no ASCII-specific token, so classification there is wasted.
    var ascii_only = true;
    if !key || text.len <= 64 {
        var i: i64 = 0;
        while i < text.len {
            let end = i + min(256, text.len - i);
            if !w::work(out.ws, (end - i) as u64, at) { return false; }
            while i + 8 <= end && (binary::u64le(text, i) & 0x8080808080808080) == 0 { i += 8; }
            while i < end && text[i] < 128 { i++; }
            if i < end { ascii_only = false; break; }
        }
    }
    // Jackson emits at most 56 UTF-8 bytes for short names; accept 57 on read.
    if text.len <= 64 && (!key || ascii_only || text.len <= 56) {
        let base: u8 = if key { if ascii_only { 0x7F } else { 0xBE } } else { if ascii_only { 0x3F } else { 0x7E } };
        return one(out, base + text.len as u8) && emit(out, text);
    }
    return one(out, if key { 0x34 } else if ascii_only { 0xE0 } else { 0xE4 }) && emit(out, text) && one(out, 0xFC);
}
fn open_frame(out: Output&, kind: u8, end: u32) -> bool {
    if !w::push_frame(out.ws, w::Frame { kind: kind, token: end }, out.ws.accounting.output_bytes) { return false; }
    return kind == 0 || one(out, if kind == m::MAP { 0xFA } else { 0xF8 });
}
fn emit_token(data_out: u8[>..<]&, ws: w::DecodeWorkspace&, spool: bool, doc: t::DocumentOwner&, index: u32,
              key: bool, names: Dictionary&, values: Dictionary&, options: Options) -> bool {
    var out = Output { data_out, ws, spool };
    let token = doc.tokens[index];
    let kind = token.kind;
    let at = out.ws.accounting.output_bytes;
    if !m::scalar_payload_valid(token) { return w::fail(out.ws, e::Category.Range, at, "invalid Smile scalar payload"); }
    if key && kind != m::TEXT { return w::fail(out.ws, e::Category.TypeMismatch, at, "Smile object keys must be text"); }
    if kind == m::TEXT || kind == m::BYTES || kind == m::DECIMAL {
        let text = doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
        if kind == m::TEXT {
            if key { return write_text(out, doc, names, true, options.shared_names, token.a, text); }
            return write_text(out, doc, values, false, options.shared_values, token.a, text);
        }
        if kind == m::DECIMAL {
            // An Ion decimal like 1. has the integral tape spelling "1",
            // but the same type and scale as 1d0, not the integer 1.
            let special = if doc.format == m::Format.Smile { token.flags }
                else if doc.format == m::Format.Ion { BIG_DECIMAL } else { 0 as u8 };
            return write_decimal(out, text, special);
        }
        if token.b > out.ws.limits.string_bytes || token.b > 0x7FFFFFFF { return w::fail(out.ws, e::Category.LimitExceeded, at, "Smile binary length exceeds limit"); }
        if options.raw_binary { return one(out, 0xFD) && emit_vint(out, token.b) && emit(out, text); }
        return one(out, 0xE8) && safe_bytes(out, text);
    }
    if kind == m::BOOL { return one(out, 0x22 + token.a as u8); }
    if kind == m::NONE || kind == m::UNIT || kind == m::UNIT_STRUCT || kind == m::NULL { return one(out, 0x21); }
    // Preserve a native long even if its value fits the compact int form.
    if kind == m::I64 && doc.format == m::Format.Smile {
        return one(out, 0x25) && emit_vint(out, zig(token.a as! i64), true);
    }
    if kind >= m::I8 && kind <= m::U128 { return write_integer(out, token); }
    if kind == m::F16 || kind == m::F32 || kind == m::F64 { return write_float(out, token); }
    if kind == m::CHAR {
        var data: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(data, token.a as u32) { return w::fail(out.ws, e::Category.InvalidText, at, "invalid character"); }
        return write_text(out, doc, values, false, options.shared_values, 0xFFFFFFFFFFFFFFFF, data);
    }
    if kind == m::SOME || kind == m::NEWTYPE { return open_frame(out, 0, token.next); }
    if kind >= m::VARIANT_UNIT && kind <= m::VARIANT_STRUCT {
        let metadata, found = t::annotation(t::ValueRef { doc, doc.epoch, index }, ws);
        if !found { return w::fail(out.ws, e::Category.UnsupportedCapability, at, "Smile variants require a name annotation"); }
        let name = doc.bytes[(metadata.variant_offset as i64)..((metadata.variant_offset + metadata.variant_length) as i64)];
        if kind == m::VARIANT_UNIT { return write_text(out, doc, values, false, options.shared_values, metadata.variant_offset, name); }
        if out.ws.limits.members == 0 { return w::fail(out.ws, e::Category.LimitExceeded, at, "Smile variant exceeds member limit"); }
        if !open_frame(out, m::MAP, token.next) || !write_text(out, doc, names, true, options.shared_names, metadata.variant_offset, name) { return false; }
        out.ws.frames[out.ws.frames.len - 1].count = 1;
        if kind == m::VARIANT_NEWTYPE { return true; }
    }
    if m::associative(kind) {
        if token.c > out.ws.limits.members { return w::fail(out.ws, e::Category.LimitExceeded, at, "Smile member limit exceeded"); }
        if options.reject_duplicates && !check_names(doc, index, ws, at, true) { return false; }
        return open_frame(out, m::MAP, token.next);
    }
    if kind == m::SEQUENCE || kind == m::TUPLE || kind == m::TUPLE_STRUCT || kind == m::VARIANT_TUPLE {
        if token.c > out.ws.limits.elements { return w::fail(out.ws, e::Category.LimitExceeded, at, "Smile element limit exceeded"); }
        return open_frame(out, m::SEQUENCE, token.next);
    }
    return w::fail(out.ws, e::Category.UnsupportedCapability, at, "no Smile representation for token");
}
fn write_header(out: Output&, options: Options) -> bool {
    if options.write_header {
        let header: u8[4] = [0x3A, 0x29, 10, flags(options)];
        return emit(out, header);
    }
    if options.shared_values || options.raw_binary { return w::fail(out.ws, e::Category.APIState, 0, "shared values and raw binary require a Smile header"); }
    return true;
}
fn walk(root: t::ValueRef, data: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, sequence: bool, spool: bool) -> bool {
    var out = Output { data, ws, spool };
    let first, valid = t::read(root, ws);
    if !valid { return false; }
    if sequence && first.kind != m::SEQUENCE { return w::fail(out.ws, e::Category.TypeMismatch, 0, "Smile stream requires a sequence of roots"); }
    if sequence && first.c > out.ws.limits.elements { return w::fail(out.ws, e::Category.LimitExceeded, 0, "Smile stream root limit exceeded"); }
    if !write_header(out, options) { return false; }
    var names = Dictionary {};
    var values = Dictionary {};
    let base = out.ws.frames.len;
    var i = root.index;
    if sequence { i++; }
    loop {
        while out.ws.frames.len > base && out.ws.frames[out.ws.frames.len - 1].token == i {
            let kind = out.ws.frames[out.ws.frames.len - 1].kind;
            if !w::work(out.ws, 1, out.ws.accounting.output_bytes) || !pop_frame(out.ws, out.ws.accounting.output_bytes) ||
               (kind != 0 && !one(out, if kind == m::MAP { 0xFB } else { 0xF9 })) { return false; }
        }
        if i == first.next { break; }
        var key = false;
        if out.ws.frames.len > base {
            let top = out.ws.frames.len - 1;
            key = out.ws.frames[top].kind == m::MAP && out.ws.frames[top].count % 2 == 0;
            out.ws.frames[top].count++;
        }
        out.ws.error.has_token = true; out.ws.error.token = i;
        if !w::work(out.ws, 1, out.ws.accounting.output_bytes) ||
           !emit_token(data, ws, spool, root.owner, i, key, names, values, options) { return false; }
        i++;
    }
    out.ws.error.has_token = false;
    return !options.end_marker || one(out, 0xFF);
}
fn transaction(root: t::ValueRef, data: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, sequence: bool, spool: bool) -> bool {
    var saved = w::mark(ws);
    let result = ws.accounting.result_bytes;
    let base = data.len;
    let ok = walk(root, data, ws, options, sequence, spool);
    if ok && spool {
        let count = (data.len - base) as u64;
        saved.scratch_bytes += count;
        saved.components.byte_spool += count;
    }
    if !w::restore(ws, saved) || !ok {
        data.resize(base, 0);
        if !w::release_result(ws, ws.accounting.result_bytes - result, 0) { return false; }
        return false;
    }
    return true;
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Smile, ws.limits, profile(options)) { return false; }
    if !transaction(root, out, ws, options, false, false) { return false; }
    ws.state = m::State.Complete;
    return true;
}
fn write_stream(roots: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Smile, ws.limits, profile(options, true)) { return false; }
    if !transaction(roots, out, ws, options, true, false) { return false; }
    ws.state = m::State.Complete;
    return true;
}
// As with the other binary formats a root is atomic: capture directly into
// the bounded FIFO, then use goose_wire_stream::drain for short writes.
fn capture(root: t::ValueRef, writer: goose_wire_stream::CapturedWriter&, ws: w::DecodeWorkspace&,
           options: Options = Options {}, sequence: bool = false) -> bool {
    if !w::begin(ws, m::Format.Smile, ws.limits, profile(options, sequence)) || !goose_wire_stream::bind(writer.progress, ws) { return false; }
    if !transaction(root, writer.pending, ws, options, sequence, true) { writer.progress.state = ws.state; return false; }
    writer.progress.length = writer.pending.len;
    writer.progress.state = m::State.Suspended; ws.state = writer.progress.state;
    return true;
}
