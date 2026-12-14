namespace goose_wire_numeric_limb;
import std;
import workspace;

// Original base-2^32 implementation of Knuth, TAOCP vol. 2, Algorithm D
// (3rd edition, section 4.3.1), with the normalization/estimate/correction
// invariants also described in Go go1.23.4 src/math/big/natdiv.go:
// https://github.com/golang/go/blob/go1.23.4/src/math/big/natdiv.go
// No upstream code or tables are copied into this module. Quotients are bounded
// to 54 bits by the numeric caller. Dividend becomes the normalized remainder;
// divisor stays normalized, so the final twice-remainder comparison needs no
// denormalization. All arithmetic uses unsigned intermediates.
fn trim(x: u32[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    var pending: u64 = 0;
    while x.len > 0 && x[x.len - 1] == 0 {
        x.resize(x.len - 1, 0);
        if !progress(ws, pending, offset) { return false; }
    }
    return finish(ws, pending, offset);
}
fn bits(x: const u32[:]) -> i64 {
    if x.len == 0 { return 0; }
    return 32 * x.len - (clz(x[x.len - 1]) - 32);
}
// One explicit byte/limb-loop iteration is one completed numeric work unit.
// Unlike budget admission, this counter advances only after the body ran.
// Every loop flushes its short tail before returning or calling another
// kernel, so nested kernels cannot hide a partially completed block.
fn progress(ws: goose_wire_workspace::DecodeWorkspace&, pending: u64&, offset: u64) -> bool {
    pending++;
    if pending < 128 { return true; }
    return finish(ws, pending, offset);
}
fn finish(ws: goose_wire_workspace::DecodeWorkspace&, pending: u64&, offset: u64) -> bool {
    let completed = pending;
    pending = 0;
    return goose_wire_workspace::cancellation_probe(ws, completed, offset);
}
fn multiply(x: u32[>..<]&, m: u32, add: u32,
            ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !goose_wire_workspace::work(ws, x.len as u64 + 1, offset) { return false; }
    var pending: u64 = 0;
    var carry: u64 = add;
    for i in x.len {
        let product = x[i] as u64 * m + carry;
        x[i] = product as! u32;
        carry = product >> 32;
        if !progress(ws, pending, offset) { return false; }
    }
    if carry != 0 { x.push(carry as! u32); }
    // The admitted final carry step executes even when it needs no new limb.
    if !progress(ws, pending, offset) { return false; }
    return finish(ws, pending, offset);
}
fn power5(x: u32[>..<]&, power: i64,
          ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    var remaining = power;
    while remaining >= 13 {
        if !multiply(x, 1220703125, 0, ws, offset) { return false; }
        remaining -= 13;
    }
    var pending: u64 = 0;
    if !goose_wire_workspace::work(ws, remaining as u64, offset) { return false; }
    var factor: u32 = 1;
    for i in remaining {
        factor *= 5;
        if !progress(ws, pending, offset) { return false; }
    }
    if !finish(ws, pending, offset) { return false; }
    return multiply(x, factor, 0, ws, offset);
}
fn shift(x: u32[>..<]&, power: i64,
         ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if x.len == 0 || power == 0 { return true; }
    let words = power / 32;
    let small = power % 32;
    let old = x.len;
    if !goose_wire_workspace::work(ws, (3 * old + 3 * words + 4) as u64, offset) { return false; }
    var pending: u64 = 0;
    for j in words + 1 {
        x.push(0);
        if !progress(ws, pending, offset) { return false; }
    }
    var carry: u64 = 0;
    for i in old {
        let product = (x[i] as u64 << small) | carry;
        x[i] = product as! u32;
        carry = product >> 32;
        if !progress(ws, pending, offset) { return false; }
    }
    x[old] = carry as! u32;
    if !progress(ws, pending, offset) { return false; }
    var i = old + 1;
    while i > 0 {
        i--;
        x[i + words] = x[i];
        if !progress(ws, pending, offset) { return false; }
    }
    for j in words {
        x[j] = 0;
        if !progress(ws, pending, offset) { return false; }
    }
    if !finish(ws, pending, offset) { return false; }
    return trim(x, ws, offset);
}
fn compare(a: const u32[:], b: const u32[:],
           ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> i64, bool {
    if !goose_wire_workspace::work(ws, min(a.len, b.len) as u64 + 1, offset) { return 0, false; }
    let different_length = a.len != b.len;
    if !goose_wire_workspace::cancellation_probe(ws, 1, offset) { return 0, false; }
    if different_length { return if a.len < b.len { -1 } else { 1 }, true; }
    var pending: u64 = 0;
    var i = a.len;
    while i > 0 {
        i--;
        let order = if a[i] < b[i] { -1 } else if a[i] > b[i] { 1 } else { 0 };
        if !progress(ws, pending, offset) { return 0, false; }
        if order != 0 {
            if !finish(ws, pending, offset) { return 0, false; }
            return order, true;
        }
    }
    return 0, finish(ws, pending, offset);
}
fn copy(out: u32[>..<]&, source: const u32[:],
        ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !goose_wire_workspace::work(ws, source.len as u64 + 1, offset) { return false; }
    out.resize(0, 0);
    var pending: u64 = 0;
    for i in source.len {
        out.push(source[i]);
        if !progress(ws, pending, offset) { return false; }
    }
    return finish(ws, pending, offset);
}
fn divide(u: u32[>..<]&, v: u32[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
          offset: u64) -> u64, bool {
    let comparison, ok = compare(u, v, ws, offset);
    if !ok { return 0, false; }
    if comparison < 0 { return 0, true; }
    let n = v.len;
    let original = u.len;
    let normalization = clz(v[n - 1]) - 32;
    if !shift(u, normalization, ws, offset) || !shift(v, normalization, ws, offset) { return 0, false; }
    // D1: one extra leading zero, even when normalization had no carry.
    if !goose_wire_workspace::work(ws, 1, offset) { return 0, false; }
    u.resize(original + 1, 0);
    if !goose_wire_workspace::cancellation_probe(ws, 1, offset) { return 0, false; }
    var quotient: u64 = 0;
    var j = original - n + 1;
    while j > 0 {
        j--;
        // Three bounded scalar blocks (estimate/correction, final borrow, and
        // quotient commit), plus n subtract and at most n add-back steps.
        if !goose_wire_workspace::work(ws, n as u64 * 2 + 24, offset) { return 0, false; }
        let top = ((u[j + n] as u64) << 32) | u[j + n - 1];
        let leading = v[n - 1] as u64;
        var guess = top / leading;
        var remainder = top % leading;
        // D3. remainder < 2^32 is essential before shifting it into u64.
        while guess >= 0x100000000 || (n > 1 && remainder < 0x100000000 &&
              guess * v[n - 2] > (remainder << 32) + u[j + n - 2]) {
            guess--;
            remainder += leading;
            if remainder >= 0x100000000 { break; }
        }
        // Native-u64 quotient estimation and at most two D3 corrections form
        // one fixed eight-unit scalar tariff, reported only after execution.
        if !goose_wire_workspace::cancellation_probe(ws, 8, offset) { return 0, false; }
        var pending: u64 = 0;
        var borrow: u64 = 0;
        for i in n {
            let product = guess * v[i] + borrow;
            let low = product & 0xFFFFFFFF;
            let old = u[j + i] as u64;
            u[j + i] = (old - low) as! u32;
            borrow = (product >> 32) + (if old < low { 1 } else { 0 });
            if !progress(ws, pending, offset) { return 0, false; }
        }
        if !finish(ws, pending, offset) { return 0, false; }
        let old = u[j + n] as u64;
        u[j + n] = (old - borrow) as! u32;
        if !goose_wire_workspace::cancellation_probe(ws, 8, offset) { return 0, false; }
        // D6: estimate was one too large. Restore one divisor.
        if old < borrow {
            guess--;
            var carry: u64 = 0;
            for i in n {
                let sum = u[j + i] as u64 + v[i] + carry;
                u[j + i] = sum as! u32;
                carry = sum >> 32;
                if !progress(ws, pending, offset) { return 0, false; }
            }
            if !finish(ws, pending, offset) { return 0, false; }
            u[j + n] = (u[j + n] as u64 + carry) as! u32;
        }
        // Target significand fits u64, so higher quotient limbs are zero.
        if j < 2 { quotient |= guess << (j * 32); }
        else { assert(guess == 0); }
        if !goose_wire_workspace::cancellation_probe(ws, 8, offset) { return 0, false; }
    }
    if !trim(u, ws, offset) { return 0, false; }
    return quotient, true;
}
