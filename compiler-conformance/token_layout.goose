import std;
import goose_wire from "../goose_wire";
import goose_wire.model;

// Exporting the actual model type forces the pinned compiler to publish its
// native carrier in --header output. The C witness discovers that carrier;
// no separately handwritten Token representation participates in the proof.
export fn token_layout_roundtrip(value: goose_wire_model::Token) -> goose_wire_model::Token {
    return goose_wire_model::Token {
        kind: value.kind, flags: value.flags, reserved: value.reserved,
        next: value.next + 1, a: value.a, b: value.b, c: value.c
    };
}

fn main() {
    let first = goose_wire_model::Token { kind: goose_wire_model::U64, a: 7 };
    let second = goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, a: 3, b: 4 };
    let images: goose_wire_model::Token[2] = [first, second];
    assert(storage_size(first) == 32);
    assert(bytes_of(images).len == 64);
    assert(images[0].a == 7 && images[1].b == 4);
}
