namespace goose_wire_orc;
import std;
import binary;
import workspace;
import integer;
import unicode;
import protobuf_wire;
import delimited_index;
import orc_common;
import orc_directory;
import orc_scalar;
namespace w = goose_wire_workspace;
namespace p = goose_wire_protobuf;
namespace wide = goose_wire_integer;

// https://orc.apache.org/specification/ORCv1/#column-statistics
// Text extrema are offsets into the original column, not retained copies.
struct Aggregate {
    count: i64 = 0, nulls: bool = false, overflow: bool = false, nan: bool = false,
    low: i64 = 0, high: i64 = 0, sum: i64 = 0,
    low_nanos: i64 = 0, high_nanos: i64 = 0,
    first: Span = Span {}, last: Span = Span {},
    fmin: f64 = 0, fmax: f64 = 0, fsum: f64 = 0,
    dmin: wide::Int128 = wide::Int128 { 0,0 }, dmax: wide::Int128 = wide::Int128 { 0,0 }, dsum: wide::Int128 = wide::Int128 { 0,0 }
}
fn total(s: Aggregate&, value: i64) {
    if s.overflow { return; }
    let combined, valid = checked_sum(s.sum, value);
    s.sum = combined; s.overflow = !valid;
}
fn observe(s: Aggregate&, v: i64) {
    if s.count == 0 || v < s.low { s.low = v; }
    if s.count == 0 || v > s.high { s.high = v; }
    total(s,v); s.count++;
}
fn clock_range(s: Aggregate&, low: i64, low_nanos: i64, high: i64, high_nanos: i64) {
    if s.count == 0 || low < s.low || (low == s.low && low_nanos < s.low_nanos) {
        s.low = low; s.low_nanos = low_nanos;
    }
    if s.count == 0 || high > s.high || (high == s.high && high_nanos > s.high_nanos) {
        s.high = high; s.high_nanos = high_nanos;
    }
}
fn observe_double(s: Aggregate&, v: f64) {
    if v != v { s.nan = true; }
    if s.count == 0 || v < s.fmin { s.fmin = v; }
    if s.count == 0 || v > s.fmax { s.fmax = v; }
    s.fsum += v; s.count++;
}
fn observe_decimal(s: Aggregate&, v: wide::Int128) {
    if s.count == 0 || wide::compare(v, s.dmin) < 0 { s.dmin = v; }
    if s.count == 0 || wide::compare(v, s.dmax) > 0 { s.dmax = v; }
    if !s.overflow {
        let sum, valid = wide::add(s.dsum, v); s.dsum = sum; s.overflow = !valid;
    }
    s.count++;
}
fn text_extremes(s: Aggregate&, data: const u8[:], first: Span, last: Span, ws: w::DecodeWorkspace&) -> bool {
    if s.count == 0 { s.first = first; s.last = last; return true; }
    let low, ok = goose_wire_delimited_index::compare(slice(data,first), slice(data,s.first), ws, 0);
    if !ok { return false; }
    let high, valid = goose_wire_delimited_index::compare(slice(data,last), slice(data,s.last), ws, 0);
    if !valid { return false; }
    if low < 0 { s.first = first; }
    if high > 0 { s.last = last; }
    return true;
}
fn merge_stats(s: Aggregate&, value: const Aggregate&, k: u8, data: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    s.nulls = s.nulls || value.nulls;
    if value.count == 0 { return true; }
    if s.count == 0 {
        let nulls = s.nulls; s = value; s.nulls = nulls;
        return true;
    }
    s.overflow = s.overflow || value.overflow;
    if text_type(k) && !text_extremes(s,data,value.first,value.last,ws) { return false; }
    if k == DECIMAL {
        if wide::compare(value.dmin,s.dmin) < 0 { s.dmin = value.dmin; }
        if wide::compare(value.dmax,s.dmax) > 0 { s.dmax = value.dmax; }
        if !s.overflow {
            let sum, valid = wide::add(s.dsum,value.dsum); s.dsum = sum; s.overflow = !valid;
        }
    } else if k == FLOAT || k == DOUBLE {
        s.fmin = min(s.fmin,value.fmin); s.fmax = max(s.fmax,value.fmax);
        s.fsum += value.fsum; s.nan = s.nan || value.nan;
    } else if clock_type(k) {
        clock_range(s,value.low,value.low_nanos,value.high,value.high_nanos);
    } else {
        s.low = min(s.low,value.low); s.high = max(s.high,value.high);
        total(s,value.sum);
    }
    s.count += value.count;
    return true;
}
fn write_decimal_stat(dst: u8[>..<]&, id: u32, value: wide::Int128, scale: i32, ws: w::DecodeWorkspace&) -> bool {
    var digits: u8[..42] = [];
    decimal_string(digits,value,scale);
    return message(dst,id,digits,ws);
}
// ORC-203: bound the index, stripe and file statistics independently of
// string size. UTF-8 byte order agrees with scalar order. Never split a
// scalar or emit a surrogate when rounding the upper bound up.
fn text_bound(dst: u8[>..<]&, text: const u8[:], upper: bool, ws: w::DecodeWorkspace&) -> bool {
    if text.len <= 1024 { return message(dst,if upper { 2 } else { 1 },text,ws); }
    var end = 1024;
    while (text[end] & 192) == 128 { end--; }
    if !upper { return message(dst,4,text[..end],ws); }
    while end > 0 {
        end--;
        while (text[end] & 192) == 128 { end--; }
        let scalar, next, ok = goose_wire_unicode::scan_scalar(text,end);
        if !ok { return bad(ws,end,"invalid ORC string statistic"); }
        if scalar == 0x10FFFF { continue; }
        var bound: u8[..1028] = [];
        bound.append(text[..end]);
        let successor: u32 = if scalar == 0xD7FF { 0xE000 } else { scalar+1 };
        if !goose_wire_unicode::append_scalar(bound,successor) { return bad(ws,end,"invalid ORC upper bound"); }
        if bound.len <= 1024 { return message(dst,5,bound,ws); }
    }
    // All prefix scalars were U+10FFFF. No finite 1024-byte upper bound.
    return true;
}
fn write_stat(dst: u8[>..<]&, k: u8, scale: i32, s: const Aggregate&, data: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !number(dst,1,s.count as u64,ws) || !number(dst,10,if s.nulls { 1 } else { 0 },ws) { return false; }
    if s.count == 0 || k == STRUCT || k == UNION { return true; }
    var sub: u8[>..<] = [];
    var field: u32 = 0;
    if k == BOOLEAN {
        field = 5;
        var buf: u8[..10] = []; p::append_varint(buf,s.sum as u64);
        if !message(sub,1,buf,ws) { return false; }
    } else if k == FLOAT || k == DOUBLE {
        if s.nan { return true; }
        field = 3;
        if !p::write_field(sub,1,p::FIXED64,binary::bits_of_f64(s.fmin),ws) ||
           !p::write_field(sub,2,p::FIXED64,binary::bits_of_f64(s.fmax),ws) { return false; }
        let sum = binary::bits_of_f64(s.fsum);
        if ((sum >> 52) & 2047) != 2047 && !p::write_field(sub,3,p::FIXED64,sum,ws) { return false; }
    } else if text_type(k) {
        field = 4;
        if !text_bound(sub,slice(data,s.first),false,ws) || !text_bound(sub,slice(data,s.last),true,ws) ||
           (!s.overflow && !number(sub,3,p::zigzag(s.sum),ws)) { return false; }
    } else if binary_type(k) {
        field = 8;
        if !s.overflow && !number(sub,1,p::zigzag(s.sum),ws) { return false; }
    } else if k == DECIMAL {
        field = 6;
        if !write_decimal_stat(sub,1,s.dmin,scale,ws) || !write_decimal_stat(sub,2,s.dmax,scale,ws) ||
           (!s.overflow && !write_decimal_stat(sub,3,s.dsum,scale,ws)) { return false; }
    } else if list_type(k) {
        field = 12;
        if !number(sub,1,s.low as u64,ws) || !number(sub,2,s.high as u64,ws) ||
           (!s.overflow && !number(sub,3,s.sum as u64,ws)) { return false; }
    } else if clock_type(k) {
        field = 9;
        // Non-default sub-millisecond fields are stored one-based.
        if !number(sub,3,p::zigzag(s.low),ws) || !number(sub,4,p::zigzag(s.high),ws) ||
           (s.low_nanos != 0 && !number(sub,5,(s.low_nanos+1) as u64,ws)) ||
           (s.high_nanos != 999999 && !number(sub,6,(s.high_nanos+1) as u64,ws)) { return false; }
    } else {
        field = if k == DATE { 7 } else { 2 };
        if !number(sub,1,p::zigzag(s.low),ws) || !number(sub,2,p::zigzag(s.high),ws) ||
           (k != DATE && !s.overflow && !number(sub,3,p::zigzag(s.sum),ws)) { return false; }
    }
    return message(dst,field,sub,ws);
}
