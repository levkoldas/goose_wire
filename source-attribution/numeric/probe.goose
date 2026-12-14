import std;
import binary;
import goose_wire from "../../goose_wire";
import goose_wire.number;
import goose_wire.workspace;
import goose_wire.error;

// The preserved upstream corpus includes 10,000-digit midpoint perturbations.
// Admit their actual token length rather than the ordinary default token cap.
fn main() {
    loop {
        var line: u8[>..] = [];
        if !read_line(line) { break; }
        assert(line.len >= 4 && line[2] == ' ');
        let narrow = line[..2] == "32";
        assert(narrow || line[..2] == "64");
        let text = line[3..];
        if text.len > 0 && text[0] == '#' {
            var bits: u64 = 0;
            for c in text[1..] {
                assert(c >= '0' && c <= '9');
                let digit = (c - '0') as u64;
                assert(bits <= (0xFFFFFFFFFFFFFFFF - digit) / 10);
                bits = bits * 10 + digit;
            }
            var out: u8[>..<] = [];
            if narrow {
                assert(bits <= 0xFFFFFFFF);
                assert(goose_wire_number::append_f32(out, binary::f32_of_bits(bits as! u32)));
            } else {
                assert(goose_wire_number::append_f64(out, binary::f64_of_bits(bits)));
            }
            print(out);
        } else {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            ws.limits.numeric_bytes = text.len as u64;
            if narrow {
                let value, ok = goose_wire_number::parse_f32(text, ws);
                if ok { print(binary::bits_of_f32(value)); }
                else { assert(ws.error.category == goose_wire_error::Category.Range); print("Range"); }
            } else {
                let value, ok = goose_wire_number::parse_f64(text, ws);
                if ok { print(binary::bits_of_f64(value)); }
                else { assert(ws.error.category == goose_wire_error::Category.Range); print("Range"); }
            }
            assert(ws.accounting.scratch_bytes == 0);
            assert(ws.numeric_numerator.len == 0 && ws.numeric_denominator.len == 0 && ws.numeric_comparison.len == 0);
        }
    }
}
