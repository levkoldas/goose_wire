use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, env, error::Error, fs, path::Path};

#[derive(Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all_fields = "camelCase")]
enum Event {
    #[serde(rename = "item", alias = "old")]
    Item { #[serde(alias = "legacy")] label_text: String },
    #[serde(rename = "pair")]
    Pair { left_text: String, right_text: String },
    #[serde(rename = "ready")]
    Ready,
    #[serde(other)]
    Unknown,
}
#[derive(Debug, Serialize, Deserialize)]
struct Detail { title: String }
#[derive(Debug, Serialize, Deserialize)]
struct Before {
    id: u8,
    #[serde(flatten)] event: Event,
    #[serde(flatten)] detail: Detail,
    #[serde(flatten)] left: BTreeMap<String, String>,
    #[serde(flatten)] right: BTreeMap<String, String>,
}
#[derive(Debug, Deserialize)]
struct After {
    id: u8,
    #[serde(flatten)] left: BTreeMap<String, String>,
    #[serde(flatten)] right: BTreeMap<String, String>,
    #[serde(flatten)] detail: Detail,
    #[serde(flatten)] event: Event,
}
fn claims() -> Result<(), Box<dyn Error>> {
    let text = r#"{"id":1,"kind":"old","legacy":"x","title":"d","z":"q"}"#;
    let before: Before = serde_json::from_str(text)?;
    assert_eq!(before.event, Event::Item { label_text: "x".into() });
    assert_eq!(before.detail.title, "d");
    // Internal tagging buffers a map borrowed from FlatMapAccess. The tag and
    // variant members remain visible to maps after the enum, unlike a struct.
    assert_eq!(before.left.len(), 3);
    assert_eq!(before.left, before.right);
    assert_eq!(before.left["kind"], "old");
    let after: After = serde_json::from_str(text)?;
    assert_eq!(after.id, 1);
    assert_eq!(after.left.len(), 4);
    assert_eq!(after.left, after.right);
    assert_eq!(after.detail.title, "d");
    assert_eq!(after.event, before.event);
    for bad in [
        r#"{"id":1,"kind":7,"labelText":"x","title":"d"}"#,
        r#"{"id":1,"kind":"item","title":"d"}"#,
        r#"{"id":1,"kind":"pair","leftText":"x","title":"d"}"#,
        r#"{"id":1,"kind":"item","labelText":"x","legacy":"y","title":"d"}"#,
        r#"{"id":1,"kind":"item","\u006bind":"item","labelText":"x","title":"d"}"#,
    ] { assert!(serde_json::from_str::<Before>(bad).is_err(), "accepted {bad}"); }
    let fallback: Before = serde_json::from_str(r#"{"id":1,"kind":"future","title":"d","z":"q"}"#)?;
    assert_eq!(fallback.event, Event::Unknown);
    assert_eq!(fallback.left.len(), 2);
    Ok(())
}
fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = env::args().collect();
    if args.len() != 3 || !["emit", "check"].contains(&args[1].as_str()) { return Err("usage: reference emit|check DIRECTORY".into()); }
    claims()?;
    let directory = Path::new(&args[2]); fs::create_dir_all(directory)?;
    let value = Before { id: 1, event: Event::Item { label_text: "x".into() }, detail: Detail { title: "d".into() }, left: BTreeMap::from([("z".into(), "q".into())]), right: BTreeMap::new() };
    let mut cbor = Vec::new(); ciborium::ser::into_writer(&value, &mut cbor)?;
    let wires = [("json", serde_json::to_vec(&value)?), ("cbor", cbor), ("msgpack", rmp_serde::to_vec_named(&value)?), ("msgpack-positional", rmp_serde::to_vec(&value)?)];
    for (format, wire) in wires {
        if args[1] == "emit" { fs::write(directory.join(format!("rust.{format}")), wire)?; }
        else {
            let input = fs::read(directory.join(format!("goose.{format}")))?;
            // Serde flatten has unknown map length: ciborium emits an indefinite
            // map, while Goose's counted serializer emits a definite map.
            // Both directions below assert typed values, not CBOR byte identity.
            if format != "cbor" { assert_eq!(input, wire, "wire mismatch for {format}"); }
            let decoded: Before = match format {
                "json" => serde_json::from_slice(&input)?,
                "cbor" => ciborium::de::from_reader(input.as_slice())?,
                _ => rmp_serde::from_slice(&input)?,
            };
            assert_eq!(decoded.event, value.event);
            assert_eq!(decoded.id, 1);
            assert_eq!(decoded.detail.title, "d");
            assert_eq!(decoded.left.len(), 3);
            assert_eq!(decoded.left, decoded.right);
            assert_eq!(decoded.left["z"], "q");
        }
    }
    // Postcard cannot serialize a flattened dynamic map: its wire has neither
    // field names nor the heterogeneous value schema needed by deserialize_any.
    assert!(postcard::to_allocvec(&value).is_err());
    println!("pinned Rust serde internal flatten independent crosscheck passed");
    Ok(())
}
