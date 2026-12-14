import std;
root struct Owner { bytes: u8[>..] = [] }
fn make_owner() -> Owner { Owner {} }
fn main() { var owner = make_owner(); print(owner.bytes.len); }
