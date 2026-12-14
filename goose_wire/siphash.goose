namespace goose_wire_siphash;
import std;
import os;
import binary;
import model;

// SipHash-2-4. Unsigned Goose arithmetic wraps modulo 2^64 in every build.
// Module globals are copied at spawn. Bind the immutable secret to the actual
// native worker id so a child never accepts a copied parent's initialized key.
// No secret getter exists: callers receive only an opaque binding or a hash.
struct State {
    v0: u64, v1: u64, v2: u64, v3: u64,
    tail: u64 = 0, length: u64 = 0, tail_bytes: u32 = 0
}
fn rotate(x: u64, amount: u32) -> u64 { (x << amount) | (x >> (64 - amount)) }
fn round(s: State&) {
    s.v0 += s.v1; s.v1 = rotate(s.v1, 13); s.v1 ^= s.v0; s.v0 = rotate(s.v0, 32);
    s.v2 += s.v3; s.v3 = rotate(s.v3, 16); s.v3 ^= s.v2;
    s.v0 += s.v3; s.v3 = rotate(s.v3, 21); s.v3 ^= s.v0;
    s.v2 += s.v1; s.v1 = rotate(s.v1, 17); s.v1 ^= s.v2; s.v2 = rotate(s.v2, 32);
}
fn begin(low: u64, high: u64) -> State {
    return State { v0: 0x736F6D6570736575 ^ low, v1: 0x646F72616E646F6D ^ high,
        v2: 0x6C7967656E657261 ^ low, v3: 0x7465646279746573 ^ high };
}
fn word(s: State&, value: u64) {
    s.v3 ^= value; round(s); round(s); s.v0 ^= value;
}
fn byte(s: State&, value: u8) {
    s.tail |= (value as u64) << (s.tail_bytes * 8);
    s.length++; s.tail_bytes++;
    if s.tail_bytes == 8 { word(s, s.tail); s.tail = 0; s.tail_bytes = 0; }
}
fn finish(s: State&) -> u64 {
    word(s, s.tail | ((s.length & 255) << 56));
    s.v2 ^= 255;
    round(s); round(s); round(s); round(s);
    return s.v0 ^ s.v1 ^ s.v2 ^ s.v3;
}
fn hash24(low: u64, high: u64, bytes: const u8[:]) -> u64 {
    var state = begin(low, high);
    for value in bytes { byte(state, value); }
    return finish(state);
}

var host_key_low: u64 = 0;
var host_key_high: u64 = 0;
var host_key_binding: u64 = 0;
var host_key_worker: i64 = -1;
fn host_key_initialized() -> bool {
    return host_key_binding != 0 && host_key_worker == worker_id();
}
fn install_host_key(secret: const u8[:]) -> bool {
    let owner = worker_id();
    if host_key_binding != 0 && host_key_worker == owner || secret.len != 16 { return false; }
    let binding = goose_wire_model::issue_identity();
    if binding == 0 { return false; }
    host_key_low = binary::u64le(secret, 0);
    host_key_high = binary::u64le(secret, 8);
    host_key_binding = binding;
    host_key_worker = owner;
    return true;
}
fn ensure_host_key() -> u64, bool {
    if !host_key_initialized() {
        var secret: u8[16] = [0; 16];
        if !secure_random(secret) || !install_host_key(secret) { return 0, false; }
    }
    return host_key_binding, true;
}
// F admits work before every bounded hash step. Static callback specialization
// avoids a workspace dependency cycle and never hands secret state to F.
fn host_hash<W, F>(bytes: const u8[:], ws: W&, offset: u64) -> u64, bool {
    if !host_key_initialized() { return 0, false; }
    if !F(ws, 1, offset) { return 0, false; }
    var state = begin(host_key_low, host_key_high);
    for value in bytes {
        if !F(ws, 1, offset) { return 0, false; }
        byte(state, value);
    }
    return finish(state), true;
}
