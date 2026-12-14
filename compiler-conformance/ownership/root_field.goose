import std;
root struct Owner { bytes: u8[>..] = [] }
struct Container { owner: Owner }
fn main() { var value = Container { Owner {} }; print(value.owner.bytes.len); }
