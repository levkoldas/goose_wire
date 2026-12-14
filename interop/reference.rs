use serde::{de::DeserializeOwned, Deserialize, Deserializer, Serialize, Serializer};
use std::{env, error::Error, fs, path::Path};
type Result<T, E = Box<dyn Error>> = std::result::Result<T, E>;

// Explicit serialize_bytes is intentionally different from Vec<u8>.
#[derive(Debug)]
struct Bytes(Vec<u8>);
impl Serialize for Bytes {
    fn serialize<S: Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
        serializer.serialize_bytes(&self.0)
    }
}
impl<'de> Deserialize<'de> for Bytes {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = Bytes;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str("bytes or byte sequence") }
            fn visit_bytes<E: serde::de::Error>(self, value: &[u8]) -> std::result::Result<Bytes, E> { Ok(Bytes(value.to_vec())) }
            fn visit_byte_buf<E: serde::de::Error>(self, value: Vec<u8>) -> std::result::Result<Bytes, E> { Ok(Bytes(value)) }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut seq: A) -> std::result::Result<Bytes, A::Error> {
                let mut out = Vec::new();
                while let Some(byte) = seq.next_element::<u8>()? { out.push(byte); }
                Ok(Bytes(out))
            }
        }
        deserializer.deserialize_byte_buf(Visitor)
    }
}
#[derive(Serialize, Deserialize)]
struct Record { label: String, count: u64, delta: i64 }
#[derive(Serialize, Deserialize)]
struct NamedUnit;
#[derive(Serialize, Deserialize)]
enum Event { Idle, Count(u32), Pair(i16, String), Named { enabled: bool } }
#[derive(Serialize, Deserialize)]
enum TaggedOption { Absent, Present(()) }

fn encode<T: Serialize>(format: &str, value: &T) -> Result<Vec<u8>> {
    Ok(match format {
        "json" => serde_json::to_vec(value)?,
        "cbor" => { let mut out = Vec::new(); ciborium::ser::into_writer(value, &mut out)?; out },
        "msgpack" => rmp_serde::to_vec_named(value)?,
        "msgpack-positional" => rmp_serde::to_vec(value)?,
        "postcard" => postcard::to_allocvec(value)?,
        _ => return Err(format!("unknown format {format}").into()),
    })
}
fn decode<T: DeserializeOwned>(format: &str, data: &[u8]) -> Result<T> {
    Ok(match format {
        "json" => serde_json::from_slice(data)?,
        "cbor" => { let mut cursor = std::io::Cursor::new(data); let value = ciborium::de::from_reader(&mut cursor)?;
            if cursor.position() != data.len() as u64 { return Err("CBOR trailing data".into()); } value },
        "msgpack" | "msgpack-positional" => { let mut de = rmp_serde::Deserializer::new(std::io::Cursor::new(data));
            let value = T::deserialize(&mut de)?;
            if de.position() != data.len() as u64 { return Err("MessagePack trailing data".into()); } value },
        "postcard" => { let (value, tail) = postcard::take_from_bytes(data)?;
            if !tail.is_empty() { return Err("Postcard trailing data".into()); } value },
        _ => return Err(format!("unknown format {format}").into()),
    })
}
fn fixture<T: Serialize + DeserializeOwned>(mode: &str, dir: &Path, name: &str, value: T,
    formats: &[&str], semantic: bool, lossy: bool, index: &mut Vec<serde_json::Value>) -> Result<()> {
    for format in formats {
        let filename = format!("{name}.{format}");
        if mode == "emit" {
            fs::write(dir.join(&filename), encode(format, &value)?)?;
            let wire_format = if *format == "msgpack-positional" { "msgpack" } else { *format };
            let profile = match *format { "msgpack" => "named", "msgpack-positional" => "positional", _ => "default" };
            index.push(serde_json::json!({"name":name,"format":wire_format,"profile":profile,"file":filename,
                "equality":if semantic && (*format == "json" || *format == "cbor") {"typed-semantic"} else {"exact-bytes"},
                "typed_roundtrip":!lossy || *format == "postcard"}));
        } else {
            let actual: T = decode(format, &fs::read(dir.join(&filename))?)?;
            // Postcard preserves widths, signed zero and nested options. Comparing its
            // bytes is typed equality, not JSON-number coercion or f64 approximation.
            if encode("postcard", &actual)? != encode("postcard", &value)? {
                return Err(format!("typed mismatch: {filename}").into());
            }
        }
    }
    Ok(())
}
fn main() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() != 3 || !["emit", "check"].contains(&args[1].as_str()) {
        return Err("usage: interop-reference emit|check DIRECTORY".into());
    }
    let mode = &args[1]; let dir = Path::new(&args[2]); fs::create_dir_all(dir)?;
    let all = &["json", "cbor", "msgpack", "msgpack-positional", "postcard"];
    let wide = &["json", "cbor", "postcard"];
    let mut index = Vec::new();
    macro_rules! case { ($name:literal, $value:expr) => {fixture(mode,dir,$name,$value,all,false,false,&mut index)?}; }
    case!("bool", true);
    case!("i8_min", i8::MIN); case!("i8_max", i8::MAX);
    case!("i16_min", i16::MIN); case!("i16_max", i16::MAX);
    case!("i32_min", i32::MIN); case!("i32_max", i32::MAX);
    case!("i64_min", i64::MIN); case!("i64_max", i64::MAX);
    case!("u8_max", u8::MAX); case!("u16_max", u16::MAX);
    case!("u32_max", u32::MAX); case!("u64_max", u64::MAX);
    fixture(mode,dir,"i128_min",i128::MIN,wide,false,false,&mut index)?;
    fixture(mode,dir,"u128_max",u128::MAX,wide,false,false,&mut index)?;
    case!("zero", 0u32);
    for (name, value) in [("f32",1.5f32),("f32_negzero",-0.0f32),("f32_min",f32::MIN),("f32_subnormal",f32::from_bits(1))] {
        fixture(mode,dir,name,value,all,true,false,&mut index)?;
    }
    for (name, value) in [("f64",-123.25f64),("f64_negzero",-0.0f64),("f64_max",f64::MAX),("f64_subnormal",f64::from_bits(1))] {
        fixture(mode,dir,name,value,all,true,false,&mut index)?;
    }
    case!("unicode", "Goose \0\n\"\\ café € 🙂 𐀀".to_owned());
    case!("char", '🙂');
    case!("bytes", Bytes(vec![0,1,127,128,255]));
    case!("u8_sequence", vec![0u8,1,127,128,255]);
    case!("unit", ()); case!("none", None::<u16>); case!("some", Some(65535u16));
    fixture(mode,dir,"named_unit",NamedUnit,&["msgpack","msgpack-positional"],false,false,&mut index)?;
    // None and Some(()) collide on the three nullable self-describing mappings.
    // Emit these observations, but never pretend their typed roundtrip is possible.
    fixture(mode,dir,"some_unit",Some(()),if mode == "check" {&["postcard"]} else {all},false,true,&mut index)?;
    fixture(mode,dir,"nested_none",Some(None::<u8>),if mode == "check" {&["postcard"]} else {all},false,true,&mut index)?;
    case!("tag_absent", TaggedOption::Absent); case!("tag_present", TaggedOption::Present(()));
    case!("record", Record { label:"named Ω".into(), count:u64::MAX, delta:i64::MIN });
    case!("enum_unit", Event::Idle); case!("enum_newtype", Event::Count(u32::MAX));
    case!("enum_tuple", Event::Pair(i16::MIN,"雪".into()));
    case!("enum_struct", Event::Named { enabled:true });
    if mode == "emit" { fs::write(dir.join("index.json"), serde_json::to_vec_pretty(&index)?)?; }
    Ok(())
}
