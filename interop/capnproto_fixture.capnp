@0xdb905111156c103a;

enum Flavor { red @0; blue @1; green @2; }
struct Child @0xabe38f606eaca341 {
  key @0 :UInt16;
  label @1 :Text;
  price @2 :Float64 = 1.25;
}
struct Packet @0x82be053dbef987d2 {
  number @0 :Int32 = -42;
  name @1 :Text = "fallback";
  payload @2 :Data;
  flags @3 :List(Bool);
  children @4 :List(Child);
  matrix @5 :List(List(Int16));
  flavor @6 :Flavor = blue;
  union {
    absent @7 :Void;
    active @8 :Bool;
    address @9 :Text;
  }
  choice :union {
    left @10 :Int64;
    right @11 :UInt64;
  }
  nested @12 :Child = (key = 7, label = "child");
  ratio @13 :Float32 = -0.5;
  aliases @14 :List(Text);
  small @15 :Int8 = -1;
  large @16 :List(UInt64);
  words @17 :List(UInt32);
  octets @18 :List(UInt8);
  unused @19 :List(Void);
  opaque @20 :AnyPointer;
}
