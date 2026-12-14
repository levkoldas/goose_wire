import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.number;
import goose_wire.cbor;

fn main() {
    assert(arg_count() == 2);
    var path: u8[>..] = [];
    arg(1, path);
    var output: u8[>..] = [];
    for pattern: u32 in 65536 {
        let value = goose_wire_number::widen_half(pattern as u16);
        let wide: f64 = value;
        let narrowed, exact = goose_wire_cbor::half_exact(binary::bits_of_f64(wide));
        binary::write_u32le(output, binary::bits_of_f32(value));
        binary::write_u64le(output, binary::bits_of_f64(wide));
        binary::write_u16le(output, narrowed);
        output.push(if exact { 1 } else { 0 });
    }
    assert(write_file(path, output));
}
