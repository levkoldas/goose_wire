import std;
import os;

extern "gs_bulk_copy_bytes" fn memory_copied() -> u64;
extern "gs_bulk_move_bytes" fn memory_moved() -> u64;
extern fn memory_snapshot(out: u8[>..]&) = "gs_memory_snapshot_json";

fn memory_snapshot_phases() {
    var bytes: u8[>..] = [];
    var facts: u8[>..] = [];
    loop {
        bytes = [1, if permanent.len == 3 { break; } else { 2 }];
    }
    assert(bytes.len == 0);
    for i in 1000 {
        bytes.push('x');
        // The snapshot reads this loop's still-cached top, not just facts.
        if i == 999 { memory_snapshot(facts); }
    }
    print("memory phase snapshot: ", facts);
    bytes.clear();
    facts.clear();
    memory_snapshot(facts);
    print("memory phase snapshot: ", facts);
}

fn memory_copy_phase() {
    var bytes: u8[>..] = [];
    let before_copy = memory_copied();
    let before_move = memory_moved();
    bytes.append("0123456789abcdef0123456789abcdef");
    bytes[1..].move_from(bytes[..31]);
    let after_copy = memory_copied();
    let after_move = memory_moved();
    assert(after_copy - before_copy == 32);
    assert(after_move - before_move == 31);
    assert(bytes[1] == '0' && bytes[31] == 'e');
}

root struct MemoryWorkspace { bytes: u8[>..] = [], frames: u32[>..<] = [] }
var permanent: u8[>..] = [1, 2, 3];

recursive fn memory_text(depth: i64, n: i64) -> u8[] {
    if depth > 0 { return memory_text(depth - 1, n); }
    var scratch: u8[>..] = [];
    for i in n { scratch.push((i % 251) as u8); }
    let text = str(scratch.len, "-", permanent.len);
    return copy(text);
}

fn memory_roots() {
    var workspace = MemoryWorkspace {};
    for i in 4096 {
        workspace.bytes.push((i % 251) as u8);
        workspace.frames.push(i as u32);
    }
    workspace.bytes.pop_n(96);
    workspace.frames.pop();
    assert(workspace.bytes.len == 4000 && workspace.frames.len == 4095);
    workspace.bytes.clear();
    workspace.bytes.append("reused");
    workspace.frames.resize(2, 0);
    assert(workspace.bytes == "reused");
    assert(trim_memory());
}

thread_fn memory_worker(var bytes: u8[>..]) {
    assert(bytes.len == 4 && permanent.len == 3);
    bytes.push(5);
    memory_roots();
    assert(memory_text(1, 12000) == "12000-3");
}

fn main() {
    memory_copy_phase();
    memory_snapshot_phases();
    memory_roots();
    assert(memory_text(1, 20000) == "20000-3");
    thread_wait(thread_spawn(memory_worker, [1, 2, 3, 4]));
    assert(permanent == "\x01\x02\x03");
    print("memory generated conformance passed");
}
