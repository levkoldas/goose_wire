"""Independent protoc -> Goose -> protoc tests; no generated runtime code."""

from pathlib import Path
from subprocess import PIPE, run
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
GOOSE = ROOT / 'compiler/build/reproducible/goose'
CASES = {
    'M': ('''syntax="proto3"; package interop; enum E { ZERO=0; NEG=-1; }
        message M { int32 i=1; int64 j=2; uint32 u=3; uint64 v=4; sint32 a=5;
          sint64 b=6; fixed32 c=7; fixed64 d=8; sfixed32 e=9; sfixed64 f=10;
          float g=11; double h=12; bool ok=13; string name=14; bytes raw=15;
          E choice=0x10; optional int32 explicit_zero=17; repeated sint32 xs=18;
          repeated fixed32 ys=19 [packed=false]; oneof z { int32 n=20; string str=21; }
          map<string,int32> counts=22; M sub=23; }''',
          r'''i:-1 j:-9223372036854775808 u:4294967295 v:18446744073709551615
          a:-2147483648 b:-9223372036854775808 c:4275878552 d:18364758544493064720
          e:-12 f:-23 g:-0.0 h:1.25 ok:true name:"α" raw:"\xff\000" choice:NEG
          explicit_zero:0 xs:[-1,0,300] ys:[1,2] n:0 counts {key:"b" value:0}
          counts {key:"a" value:-2} sub {name:"''' + 'x' * 512 + '"}'),
    'Old': ('''syntax="proto2"; package interop;
        message Old { required int32 id=1; optional group Contact=2 {
          required string name=3; optional uint64 phone=4; }
          enum E { YES=1; NO=2; } repeated E answers=5 [packed=true];
          optional int32 count=6 [default=7]; extensions 100 to 199; }
        extend Old { optional bytes extra=101; }''',
        'id:0 Contact { name:"x" phone:150 } answers:[YES,NO] [interop.extra]:"y"'),
    'Modern': ('''edition="2023"; package interop;
        message Modern { message Item { string key=1; }
          int32 present=1; Item parts=2 [features.message_encoding=DELIMITED];
          repeated sint64 xs=3 [features.repeated_field_encoding=EXPANDED];
          bool flag=4 [features.field_presence=IMPLICIT]; }''',
        'present:0 parts { key:"present" } xs:[-5,9] flag:false'),
}


def check(directory, message, schema, values):
    name = 'interop.' + message
    proto, emitted = directory / 'input.proto', directory / 'emitted.proto'
    original, output = directory / 'input.bin', directory / 'output.bin'
    proto.write_text(schema, encoding='utf-8')

    def protoc(path, data, encode):
        options = ['--encode=' + name, '--deterministic_output'] if encode else ['--decode=' + name]
        return run(['protoc', '-I', directory, *options, path], input=data,
                   stdout=PIPE, check=True).stdout

    wire = protoc(proto, values.encode(), True)
    original.write_bytes(wire)
    run([GOOSE, 'run', 'interop/protobuf_native.goose', '--offline', '--debug', '--',
         proto, name, original, emitted, output], cwd=ROOT, check=True)
    assert output.read_bytes() == wire, name
    assert protoc(emitted, output.read_bytes(), False) == protoc(proto, wire, False), name
    assert protoc(emitted, values.encode(), True) == wire, name
    print(name, len(wire), 'bytes checked in both directions')


if __name__ == '__main__':
    with TemporaryDirectory() as tmp:
        for message, (schema, values) in CASES.items():
            check(Path(tmp), message, schema, values)
