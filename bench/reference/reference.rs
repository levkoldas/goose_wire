use serde::{de::{self, DeserializeOwned, MapAccess, SeqAccess, Visitor}, Deserialize, Deserializer, Serialize};
use std::{collections::HashSet, env, error::Error, fmt, fs, hint::black_box, io::Cursor, time::Instant};
type Result<T, E = Box<dyn Error>> = std::result::Result<T, E>;

#[derive(Serialize, Deserialize)]
struct Record { id: u64, text: String }

// A separately reported validation pass is intentional: Serde's ordinary
// dynamic values discard duplicate map names. Never compare that weaker policy
// to strict Goose parsing without paying for the missing checks.
struct Guard;
impl<'de> Deserialize<'de> for Guard {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Guard;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result { f.write_str("strict shared-model value") }
            fn visit_bool<E: de::Error>(self, _: bool) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_i64<E: de::Error>(self, _: i64) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_u64<E: de::Error>(self, _: u64) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_f64<E: de::Error>(self, _: f64) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_str<E: de::Error>(self, _: &str) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_string<E: de::Error>(self, _: String) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_unit<E: de::Error>(self) -> std::result::Result<Guard,E> { Ok(Guard) }
            fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> std::result::Result<Guard,A::Error> {
                while a.next_element::<Guard>()?.is_some() {} Ok(Guard)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut a: A) -> std::result::Result<Guard,A::Error> {
                let mut names = HashSet::new();
                while let Some(key) = a.next_key::<String>()? {
                    if !names.insert(key) { return Err(de::Error::custom("duplicate decoded name")); }
                    a.next_value::<Guard>()?;
                }
                Ok(Guard)
            }
        }
        d.deserialize_any(V)
    }
}
fn decode<T: DeserializeOwned>(format: &str, data: &[u8]) -> Result<T> {
    Ok(match format {
        "json" => serde_json::from_slice(data)?,
        "cbor" => { let mut c = Cursor::new(data); let v = ciborium::de::from_reader(&mut c)?;
            if c.position() != data.len() as u64 { return Err("CBOR trailing input".into()); } v },
        "msgpack" => { let mut d = rmp_serde::Deserializer::new(Cursor::new(data)); let v = T::deserialize(&mut d)?;
            if d.position() != data.len() as u64 { return Err("MessagePack trailing input".into()); } v },
        "postcard" => { let (v, tail) = postcard::take_from_bytes(data)?;
            if !tail.is_empty() { return Err("Postcard trailing input".into()); } v },
        _ => return Err("unknown format".into()),
    })
}
fn validate(format: &str, input: &[u8]) -> Result<()> {
    if format != "postcard" { decode::<Guard>(format, input)?; }
    Ok(())
}
fn encode<T: Serialize>(format: &str, value: &T, out: &mut Vec<u8>) -> Result<()> {
    match format {
        "json" => serde_json::to_writer(out, value)?,
        "cbor" => ciborium::ser::into_writer(value, out)?,
        "msgpack" => value.serialize(&mut rmp_serde::Serializer::new(out).with_struct_map())?,
        "postcard" => { *out = postcard::to_extend(value, std::mem::take(out))?; },
        _ => return Err("unknown format".into()),
    }
    Ok(())
}
fn typed<T: Serialize + DeserializeOwned>(format: &str, op: &str, mode: &str, input: &[u8], count: usize, output: &str) -> Result<()> {
    validate(format, input)?;
    let source: T = decode(format, input)?;
    let mut out = Vec::new();
    let mut times = Vec::with_capacity(count);
    let mut retained_capacity = 0;
    let mut checksum = 0usize;
    if mode == "reused" && op == "encode" { encode(format, &source, &mut out)?; out.clear(); }
    // Results are dropped after the clock; parsing allocation is real and fresh.
    // No Deserialize-in-place reuse is claimed by the "reused" output row.
    for _ in 0..count {
        if mode == "cold" { out = Vec::new(); } else { out.clear(); }
        let start = Instant::now();
        if op == "decode" {
            validate(format, input)?;
            let value: T = decode(format, input)?;
            times.push(start.elapsed().as_nanos() as u64);
            black_box(&value);
            encode(format, &value, &mut out)?; // semantic verification outside timing
        } else if op == "encode" {
            encode(format, &source, &mut out)?;
            times.push(start.elapsed().as_nanos() as u64);
            black_box(&out);
        } else { return Err("unsupported reference operation".into()); }
        checksum = checksum.wrapping_add(out.len());
        retained_capacity = retained_capacity.max(out.capacity());
    }
    fs::write(output, &out)?;
    out.clear();
    println!("{}", serde_json::json!({"native_ns":times.iter().sum::<u64>(),"iterations":count,
        "latencies_ns":times,"source_bytes":input.len(),"checksum":checksum,
        "output_vec_high_water_capacity_bytes":retained_capacity,"output_vec_retained_capacity_after_clear_bytes":out.capacity(),
        "parser_passes_per_operation":if op == "encode" {0} else if format == "postcard" {1} else {2},
        "payload_copy_bytes_total":null,"payload_copy_instrumentation":"not exposed by selected Serde backend APIs"}));
    Ok(())
}
fn policy() -> Result<()> {
    for invalid in [br#"{"a":1,"\u0061":2}"#.as_slice(), b"\"\\ud800\"", b"\"\xff\"", b"[] true"] {
        if validate("json", invalid).is_ok() { return Err("reference strict JSON policy probe accepted invalid input".into()); }
    }
    if validate("cbor", &[0xa2,0x61,b'a',1,0x61,b'a',2]).is_ok() { return Err("CBOR duplicate probe".into()); }
    if validate("msgpack", &[0x82,0xa1,b'a',1,0xa1,b'a',2]).is_ok() { return Err("MessagePack duplicate probe".into()); }
    println!("{{\"policy_probes\":\"passed\"}}"); Ok(())
}
fn main() -> Result<()> {
    let a: Vec<String> = env::args().collect();
    if a.len() == 2 && a[1] == "policy" { return policy(); }
    if a.len() != 8 { return Err("usage: bench-reference FORMAT record|sequence|dynamic decode|encode cold|reused INPUT COUNT OUTPUT".into()); }
    let input = fs::read(&a[5])?;
    match a[2].as_str() {
        "record" => typed::<Record>(&a[1], &a[3], &a[4], &input, a[6].parse()?, &a[7]),
        "sequence" => typed::<Vec<u64>>(&a[1], &a[3], &a[4], &input, a[6].parse()?, &a[7]),
        "dynamic" if a[1] == "json" => typed::<serde_json::Value>(&a[1], &a[3], &a[4], &input, a[6].parse()?, &a[7]),
        _ => Err("unsupported reference model/format".into()),
    }
}
