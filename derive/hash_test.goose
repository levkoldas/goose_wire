import std;
import .hash;

fn vector(input: const u8[:], expected: const u8[:]) {
    let digest = goose_wire_derive_hash::digest(input);
    var text: u8[>..] = []; goose_wire_derive_hash::hex(text, digest);
    assert(text == expected);
    for split in 0..input.len + 1 {
        var state = goose_wire_derive_hash::State {};
        goose_wire_derive_hash::update(state, input[..split]);
        goose_wire_derive_hash::update(state, input[split..]);
        assert(goose_wire_derive_hash::finish(state) == digest);
    }
}
fn main() {
    vector("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    vector("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    vector("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
    vector("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb");
    var state = goose_wire_derive_hash::State {};
    let thousand: u8[1000] = ['a'; 1000];
    for i in 1000 { goose_wire_derive_hash::update(state, thousand); }
    var text: u8[>..] = []; let million = goose_wire_derive_hash::finish(state); goose_wire_derive_hash::hex(text, million);
    assert(text == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
    var first = goose_wire_derive_hash::State {}; var second = goose_wire_derive_hash::State {};
    goose_wire_derive_hash::frame(first, "ab"); goose_wire_derive_hash::frame(first, "c");
    goose_wire_derive_hash::frame(second, "a"); goose_wire_derive_hash::frame(second, "bc");
    assert(goose_wire_derive_hash::finish(first) != goose_wire_derive_hash::finish(second));
}
