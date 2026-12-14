import std;
root struct Workspace { bytes: u8[>..<] = [] }
struct Borrowed { bytes: const u8[:] }
fn view(ws: Workspace&) -> Borrowed {
    return Borrowed { ws.bytes[..] };
}
fn main() {
    var ws = Workspace {};
    ws.bytes.append("not storable");
    let value = view(ws);
    print(value.bytes);
}
