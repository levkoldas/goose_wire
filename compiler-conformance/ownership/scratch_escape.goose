import std;
fn escape() -> const u8[:] {
    var scratch: u8[>..] = [];
    scratch.append("forbidden");
    return scratch;
}
fn main() { let borrowed = escape(); print(borrowed); }
