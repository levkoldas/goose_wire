import std;
import os;
import .formatter;

fn main() {
    assert(arg_count() == 2);
    var compiler: u8[>..] = [];
    arg(1, compiler);
    var source: u8[>..] = [];
    source.append("namespace formatter_fixture;\n");
    // Both input and output exceed common pipe capacities. Capture must not
    // deadlock waiting for one stream while the other fills.
    for i in 4096 { source.append("// retained formatter documentation comment\n"); }
    source.append("fn sample()->i64{return 7;}\n");
    var formatted: u8[>..] = [];
    var diagnostic: u8[>..] = [];
    assert(goose_wire_derive_formatter::run(compiler, source, formatted, diagnostic));
    assert(formatted.len > 65536 && diagnostic.len == 0);
    var again: u8[>..] = [];
    var second_diagnostic: u8[>..] = [];
    assert(goose_wire_derive_formatter::run(compiler, formatted, again, second_diagnostic));
    assert(again == formatted && second_diagnostic.len == 0);
    var unchanged: u8[>..] = [];
    unchanged.append("caller-prefix");
    var invalid: u8[>..] = [];
    assert(!goose_wire_derive_formatter::run(compiler, "fn broken( {", unchanged, invalid));
    assert(unchanged == "caller-prefix" && invalid.len != 0);
    var invalid_path: u8[>..] = [];
    assert(!goose_wire_derive_formatter::run("invalid\x00executable", source, unchanged, invalid_path));
    assert(unchanged == "caller-prefix" && invalid_path.len != 0);
    print("native formatter subprocess, large streams, idempotence and failed-output atomicity passed");
}
