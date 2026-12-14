import std;
root struct Workspace { bytes: u8[>..] = [], frames: u32[>..<] = [] }
struct Borrowed { bytes: const u8[:] }
fn view(source: const u8[:]) -> Borrowed { Borrowed { source } }
recursive fn walk(depth: i64, ws: Workspace&) -> i64 {
    if depth == 0 { return ws.bytes.len; }
    return walk(depth - 1, ws);
}
fn main() {
    var ws = Workspace {};
    ws.bytes.append("scratch");
    let source: u8[] = "Ada";
    let borrowed = view(source);
    assert(borrowed.bytes == "Ada");
    assert(walk(3, ws) == 7);
}
