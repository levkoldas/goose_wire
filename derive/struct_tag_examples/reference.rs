use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Debug, PartialEq)]
#[serde(tag = "type", rename = "Packet", rename_all = "camelCase")]
struct Packet {
    first_value: u8,
    second_value: u16,
}

#[derive(Serialize)]
#[serde(tag = "type", rename(serialize = "WireOut", deserialize = "WireIn"))]
struct Directional {
    value: u8,
}

fn main() {
    let value = Packet { first_value: 7, second_value: 300 };
    let mut cbor = Vec::new();
    ciborium::ser::into_writer(&value, &mut cbor).unwrap();
    // Rust's tag attribute is serialization-only for named structs. Goose's
    // required/matching discriminator is intentionally stricter on input.
    for input in [
        r#"{"firstValue":7,"secondValue":300}"#,
        r#"{"type":"wrong","firstValue":7,"secondValue":300}"#,
    ] {
        assert_eq!(serde_json::from_str::<Packet>(input).unwrap(), value);
    }
    println!("{}", serde_json::json!({
        "json": serde_json::to_vec(&value).unwrap(),
        "cbor": cbor,
        "msgpack_named": rmp_serde::to_vec_named(&value).unwrap(),
        "msgpack_positional": rmp_serde::to_vec(&value).unwrap(),
        "postcard": postcard::to_allocvec(&value).unwrap(),
        "directional": serde_json::to_vec(&Directional { value: 9 }).unwrap()
    }));
}
