// Independent oracle only. Run in a scratch Cargo package with bincode 2
// (derive) and borsh 1 (derive,de_strict_order). Emit into an empty directory,
// run bincode_borsh.goose on that directory, then verify the returned files.
use bincode::{config, Decode, Encode};
use borsh::{BorshDeserialize, BorshSerialize};
use std::{collections::{BTreeMap, BTreeSet}, env, fs, path::Path};

#[derive(Debug, PartialEq, Encode, Decode, BorshSerialize, BorshDeserialize)]
enum Event { Idle, Flag(bool), Pair(i128, u64), Named { label: String, delta: i16 } }
#[derive(Debug, PartialEq, Encode, Decode, BorshSerialize, BorshDeserialize)]
struct Record {
    extent: usize,
    signed: isize,
    fixed: [u16; 3],
    bytes: Vec<u8>,
    numbers: Vec<u128>,
    events: Vec<Event>,
    option: Option<Option<i32>>,
    result: Result<String, u8>,
    small: f32,
    large: f64,
    map: BTreeMap<(i16, String), Vec<i8>>,
    set: BTreeSet<BTreeSet<u16>>,
}
fn record() -> Record {
    Record {
        extent: 65536, signed: -4294967296,
        fixed: [250, 251, 0xffff], bytes: vec![0, 128, 0xff],
        numbers: vec![0, 250, 251, 65535, 65536, u32::MAX as _, 1 << 32, u64::MAX as _, 1 << 64, u128::MAX],
        events: vec![Event::Idle, Event::Flag(true), Event::Pair(i128::MIN, 1 << 48),
            Event::Named { label: "\0café 𐀀".into(), delta: -32768 }],
        option: Some(Some(i32::MIN)), result: Ok("hello".into()),
        small: f32::from_bits(1), large: -0.,
        map: BTreeMap::from([((256, "a".into()), vec![]), ((-1, "z".into()), vec![-128, -1, 0]),
            ((-1, "aaa".into()), vec![127]), ((1, "a".into()), vec![1])]),
        set: BTreeSet::from([BTreeSet::from([256, 1]), BTreeSet::from([1]), BTreeSet::from([4, 3])]),
    }
}
fn check<C: config::Config>(dir: &Path, name: &str, c: C, emit: bool) {
    let expected = (record(), ['\0', 'é', '水', '𐀀'], f64::from_bits(0xfff0000000000012));
    let bytes = bincode::encode_to_vec(&expected, c).unwrap();
    if emit { fs::write(dir.join(name), bytes).unwrap(); return; }
    let actual = fs::read(dir.join(format!("{name}.goose"))).unwrap();
    assert_eq!(actual, bytes);
    let ((rec, chars, float), count): ((Record, [char; 4], f64), _) = bincode::decode_from_slice(&actual, c).unwrap();
    assert_eq!(count, actual.len()); assert_eq!(rec, expected.0);
    assert_eq!(chars, expected.1); assert_eq!(float.to_bits(), expected.2.to_bits());
}
fn main() {
    let args: Vec<_> = env::args().collect();
    let emit = match args[1].as_str() { "emit" => true, "verify" => false, _ => panic!("emit or verify") };
    let dir = Path::new(&args[2]);
    check(dir, "standard", config::standard(), emit);
    check(dir, "big", config::standard().with_big_endian(), emit);
    check(dir, "legacy", config::legacy(), emit);
    check(dir, "fixed-big", config::legacy().with_big_endian(), emit);
    let expected = record();
    let bytes = borsh::to_vec(&expected).unwrap();
    if emit { fs::write(dir.join("borsh"), bytes).unwrap(); }
    else {
        let actual = fs::read(dir.join("borsh.goose")).unwrap();
        assert_eq!(actual, bytes);
        assert_eq!(borsh::from_slice::<Record>(&actual).unwrap(), expected);
    }
    assert!(borsh::from_slice::<BTreeSet<u16>>(&[2,0,0,0, 0,1, 1,0]).is_err());
    assert!(borsh::from_slice::<Vec<()>>(&[0;4]).is_err());
    assert!(borsh::to_vec(&f64::NAN).is_err());
    assert_eq!(bincode::decode_from_slice::<u32, _>(&[251, 1, 0], config::standard()).unwrap(), (1, 3));
    println!("{}: bincode 2 (four profiles) and strict Borsh", args[1]);
}
