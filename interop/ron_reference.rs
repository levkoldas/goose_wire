// Independent typed oracle. Run with interop/ron_check.sh from the repository root.
use ron::{extensions::Extensions, ser::PrettyConfig};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, env, fs, ops::RangeInclusive, path::Path, process::Command};

#[derive(Debug, Serialize, Deserialize, PartialEq)]
struct Id(u128);
#[derive(Debug, Serialize, Deserialize, PartialEq)]
struct Point { x: i32, y: Option<Id> }
#[derive(Debug, Serialize, Deserialize, PartialEq)]
enum Event {
    End,
    Wrap(Point),
    Pair(u16, char),
    Fields { #[serde(rename = "f-x")] field: Option<String> },
}
#[derive(Debug, Serialize, Deserialize, PartialEq)]
struct Record {
    events: Vec<Event>,
    nested: Option<Option<bool>>,
    point: Option<Point>,
    pair: Option<(char, u16)>,
    unit: Option<()>,
    map: BTreeMap<(i8, i16), RangeInclusive<i64>>,
    #[serde(with = "serde_bytes")]
    data: Vec<u8>,
    signed: (i8, i16, i32, i64, i128),
    unsigned: (u8, u16, u32, u64, u128),
    floats: Vec<(f32, f64)>,
}
fn main() {
    let args: Vec<_> = env::args().collect();
    let dir = Path::new(&args[1]);
    let input = dir.join("input.ron");
    let compact = dir.join("compact.ron");
    let pretty = dir.join("pretty.ron");
    let roundtrip = |text: &str| {
        fs::write(&input, text).unwrap();
        assert!(Command::new(&args[2]).args(["run", "interop/ron_roundtrip.goose", "--offline", "--debug", "--"])
            .arg(&input).arg(&compact).arg(&pretty).status().unwrap().success());
        [&compact, &pretty].map(|path| fs::read_to_string(path).unwrap())
    };
    let mut seed = 0x28dd5ccdb71f5abfu64;
    let mut floats = vec![(f32::MIN_POSITIVE, f64::MIN_POSITIVE), (-0.0, -0.0),
                          (f32::MAX, f64::MAX), (f32::from_bits(1), f64::from_bits(1))];
    for _ in 0..256 {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        let pair = (f32::from_bits(seed as u32), f64::from_bits(seed));
        if pair.0.is_finite() && pair.1.is_finite() { floats.push(pair); }
    }
    let value = Record {
        events: vec![Event::End, Event::Wrap(Point { x: -5, y: Some(Id(u128::MAX)) }),
                     Event::Pair(65535, 'λ'), Event::Fields { field: Some("中\n\"##\\zero\0".into()) }],
        nested: Some(None), map: [((-5, 7), -10..=20)].into(), data: (0..=255).collect(),
        point: Some(Point { x: 77, y: None }), pair: Some(('𝄞', 1)), unit: Some(()),
        signed: (i8::MIN, i16::MIN, i32::MIN, i64::MIN, i128::MIN),
        unsigned: (u8::MAX, u16::MAX, u32::MAX, u64::MAX, u128::MAX), floats,
    };
    let config = PrettyConfig::default().number_suffixes(true).struct_names(true)
        .compact_ranges(true).escape_strings(false);
    let profiles = [ron::to_string(&value).unwrap(),
        ron::ser::to_string_pretty(&value, config.clone()).unwrap(),
        ron::ser::to_string_pretty(&value, config.clone().extensions(Extensions::UNWRAP_VARIANT_NEWTYPES)).unwrap(),
        ron::ser::to_string_pretty(&value, config.extensions(Extensions::all())).unwrap()];
    for text in profiles {
        assert_eq!(ron::from_str::<Record>(&text).unwrap(), value);
        for output in roundtrip(&text) {
            let decoded: Record = ron::from_str(&output).unwrap();
            assert_eq!(decoded, value);
            for (a, b) in decoded.floats.iter().zip(&value.floats) {
                assert_eq!((a.0.to_bits(), a.1.to_bits()), (b.0.to_bits(), b.1.to_bits()));
            }
        }
    }
    // Spellings deliberately not produced by a serializer. Deserialize the
    // same source on both sides instead of comparing formatting preferences.
    type Literals = (String, serde_bytes::ByteBuf, char, u8, i128, u128, f32, f64, f32, f64);
    let text = r####"(/* nested /* */ */ "\xc3\xa9\
        \u{1D11E}", br##"a"#b"##, '\x7f', b'\xff',
        -0x80000000000000000000000000000000i128, 0b1_0u128, // widths
        -3.40282356779733661637539395458142568448e38f32, 1.7976931348623159e308,
        .5f32, 0.0001e+_2f64,)"####;
    let expected = ron::from_str::<Literals>(text).unwrap();
    for output in roundtrip(text) {
        assert_eq!(ron::from_str::<Literals>(&output).unwrap(), expected);
    }
    println!("ron 0.12.3: 4 typed input profiles × 2 output styles, {} float pairs each, plus hand-written literals", value.floats.len());
}
