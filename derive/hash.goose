namespace goose_wire_derive_hash;
import std;

// SHA-256, FIPS 180-4 sections 4.1.2, 4.2.2, 5.1.1 and 6.2.
// https://doi.org/10.6028/NIST.FIPS.180-4
// Fixed working storage; full input blocks are compressed without copying.
struct State {
    words: u32[8] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19],
    pending: u8[64] = [0; 64], used: u32 = 0, length: u64 = 0
}
let K: u32[64] = [
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
];
fn rotate(value: u32, amount: u32) -> u32 { (value >> amount) | (value << (32 - amount)) }
fn compress(state: u32[8]&, chunk: const u8[:]) {
    var words: u32[64] = [0; 64];
    for i in 16 {
        let at = i * 4;
        words[i] = (chunk[at] as u32 << 24) | (chunk[at + 1] as u32 << 16) | (chunk[at + 2] as u32 << 8) | chunk[at + 3] as u32;
    }
    for i in 16..64 {
        let a = words[i - 15]; let b = words[i - 2];
        words[i] = words[i - 16] + (rotate(a, 7) ^ rotate(a, 18) ^ (a >> 3)) + words[i - 7] + (rotate(b, 17) ^ rotate(b, 19) ^ (b >> 10));
    }
    var a = state[0]; var b = state[1]; var c = state[2]; var d = state[3];
    var e = state[4]; var f = state[5]; var g = state[6]; var h = state[7];
    for i in 64 {
        let first = h + (rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)) + ((e & f) ^ ((e ^ 0xFFFFFFFF) & g)) + K[i] + words[i];
        let second = (rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g; g = f; f = e; e = d + first; d = c; c = b; b = a; a = first + second;
    }
    state[0] += a; state[1] += b; state[2] += c; state[3] += d;
    state[4] += e; state[5] += f; state[6] += g; state[7] += h;
}
fn update(state: State&, bytes: const u8[:]) {
    state.length += bytes.len as u64;
    var at: i64 = 0;
    if state.used != 0 {
        let take = min(64 - state.used as i64, bytes.len);
        for i in take { state.pending[state.used as i64 + i] = bytes[i]; }
        state.used += take as u32; at = take;
        if state.used == 64 { compress(state.words, state.pending); state.used = 0; }
    }
    while bytes.len - at >= 64 { compress(state.words, bytes[at..at + 64]); at += 64; }
    for i in at..bytes.len { state.pending[state.used] = bytes[i]; state.used++; }
}
fn finish(state: State&) -> u8[32] {
    let bits = state.length << 3;
    state.pending[state.used] = 0x80; state.used++;
    if state.used > 56 {
        for i in (state.used as i64)..64 { state.pending[i] = 0; }
        compress(state.words, state.pending); state.used = 0;
    }
    for i in (state.used as i64)..56 { state.pending[i] = 0; }
    for i in 8 { state.pending[56 + i] = ((bits >> ((7 - i) * 8)) & 255) as u8; }
    compress(state.words, state.pending);
    var result: u8[32] = [0; 32];
    for i in 32 { result[i] = ((state.words[i / 4] >> ((3 - i % 4) * 8)) & 255) as u8; }
    return result;
}
fn digest(bytes: const u8[:]) -> u8[32] { var state = State {}; update(state, bytes); return finish(state); }
fn hex(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef";
    for byte in value { out.push(digits[byte >> 4]); out.push(digits[byte & 15]); }
}
fn frame(state: State&, value: const u8[:]) {
    var length: u8[8] = [0; 8];
    for i in 8 { length[i] = ((value.len as u64 >> ((7 - i) * 8)) & 255) as u8; }
    update(state, length); update(state, value);
}
