namespace goose_wire_orc;
import std;
import binary;
import workspace;
import columnar;
import integer;
import orc_common;
import orc_streams;
import orc_scalar;
import orc_directory;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;

// https://github.com/apache/orc/blob/main/c%2B%2B/src/BloomFilter.hh
// Thomas Wang's 64-bit mix: addition wraps but the right shifts are signed.
fn hash_long(value: i64) -> u64 {
    var key = value as! u64;
    key = (~key) + (key << 21);
    key ^= ((key as! i64) >> 24) as! u64;
    key *= 265;
    key ^= ((key as! i64) >> 14) as! u64;
    key *= 21;
    key ^= ((key as! i64) >> 28) as! u64;
    return key + (key << 31);
}
// https://github.com/apache/orc/blob/main/c%2B%2B/src/Murmur3.cc
// ORC's 64-bit variant is NOT the low half of the two-lane Murmur3 x64_128.
fn murmur_word(word: u64) -> u64 {
    let k = word * 0x87c37b91114253d5;
    return ((k << 31) | (k >> 33)) * 0x4cf5ad432745937f;
}
fn hash_bytes(bytes: const u8[:], ws: w::DecodeWorkspace&) -> u64, bool {
    if !w::work(ws,bytes.len as u64,0) { return 0,false; }
    var hash: u64 = 104729;
    var at = 0;
    while bytes.len - at >= 8 {
        hash ^= murmur_word(binary::u64le(bytes,at));
        hash = ((hash << 27) | (hash >> 37)) * 5 + 0x52dce729;
        at += 8;
        if (at & 255) == 0 && !w::cancellation_probe(ws,256,at as u64) { return 0,false; }
    }
    var tail_word: u64 = 0;
    for i in bytes.len-at { tail_word |= (bytes[at+i] as u64) << (8*i); }
    hash ^= murmur_word(tail_word); hash ^= bytes.len as u64;
    hash = (hash ^ (hash >> 33)) * 0xff51afd7ed558ccd;
    hash = (hash ^ (hash >> 33)) * 0xc4ceb9fe1a85ec53;
    return hash ^ (hash >> 33),true;
}
// Kirsch/Mitzenmacher double hashing as implemented by ORC. Read all k bits
// only for a potential hit; absent filters cannot exclude a row group.
// https://orc.apache.org/specification/ORCv1/#bloom-filter-index
fn bloom_position(hash: u64, i: i64, bytes: i64) -> i64 {
    var combined = (hash + (hash >> 32) * (i as u64)) as! u32;
    if combined >= 0x80000000 { combined = ~combined; }
    return combined % (bytes * 8);
}
fn may_contain_hash(index: Index&, group: i64, hash: u64) -> bool {
    if group < 0 || group >= index.groups.len { return true; }
    let entry = index.groups[group];
    if entry.bloom_hashes <= 0 || entry.bloom_hashes > 255 || entry.bloom.start < 0 || entry.bloom.end <= entry.bloom.start ||
       entry.bloom.end > index.bytes.len || entry.legacy || index.pipeline.bloom_encoding > 1 { return true; }
    let bytes = slice(index.bytes,entry.bloom);
    for i in entry.bloom_hashes { if !c::bit(bytes,bloom_position(hash,i+1,bytes.len)) { return false; } }
    return true;
}
fn may_contain_long(index: Index&, group: i64, value: i64) -> bool {
    if group >= 0 && group < index.groups.len {
        let stats = index.groups[group].stats;
        if stats.has_count && stats.count == 0 { return false; }
        if stats.field == 2 || stats.field == 7 {
            if (stats.present & 2) != 0 && value < stats.minimum { return false; }
            if (stats.present & 4) != 0 && value > stats.maximum { return false; }
        }
    }
    return may_contain_hash(index,group,hash_long(value));
}
let HASH_COUNT: i64 = 7;
fn bloom_init(bits: u8[>..<]&, count: i64, ws: w::DecodeWorkspace&) -> bool {
    // 10 bits/value and 7 hashes give a false positive probability near 0.8%.
    // ORC positions are nonnegative signed int32; larger bitsets waste space.
    let bytes = max(8,min(268435456,((count*10+63)>>6)*8));
    if !w::reserve(ws,bytes as u64,0) || !w::work(ws,bytes as u64,0) { return false; }
    bits.resize(bytes,0); return true;
}
fn bloom_insert(bits: u8[>..<]&, hash: u64) {
    for i in HASH_COUNT {
        let pos = bloom_position(hash,i+1,bits.len);
        bits[pos >> 3] |= 1 as u8 << (pos & 7);
    }
}
fn insert_bytes(bits: u8[>..<]&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let h, ok = hash_bytes(bytes,ws);
    if !ok { return false; }
    bloom_insert(bits,h); return true;
}
fn insert_decimal(bits: u8[>..<]&, value: goose_wire_integer::Int128, scale: i32, ws: w::DecodeWorkspace&) -> bool {
    var digits: u8[..42] = [];
    decimal_string(digits,value,scale);
    var size = digits.len;
    if scale > 0 {
        while size > 0 && digits[size-1] == '0' { size--; }
        if size > 0 && digits[size-1] == '.' { size--; }
    }
    return insert_bytes(bits,digits[..size],ws);
}
