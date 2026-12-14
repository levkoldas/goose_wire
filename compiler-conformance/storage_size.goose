import std;

struct Fixed { number: u64, active: bool }
struct Variable { bytes: u8[], number: u16 }
struct Borrowed { bytes: const u8[:] }
enum Choice { Empty, Data { value: Variable } }
var effects: u64 = 0;
fn effectful() -> u64 { effects++; return 7; }
fn measured<T>(value: const T&) -> u64 { return storage_size(value); }
fn main() {
    let fixed = Fixed { 7, true };
    let fixed_array: Fixed[1] = [fixed];
    assert(storage_size(fixed) == bytes_of(fixed_array).len as u64);
    let variable = Variable { "payload", 13 };
    let variable_array: Variable[] = [copy(variable)];
    let empty_variable_array: Variable[] = [];
    assert(storage_size(variable) == (bytes_of(variable_array).len - bytes_of(empty_variable_array).len) as u64);
    assert(measured(variable) == storage_size(variable));
    assert(storage_size(Variable { "payload", 13 }) == storage_size(variable));
    let choice: Choice.. = Choice.Data { Variable { "owned", 19 } };
    let choice_array: Choice..[] = [copy(choice)];
    let empty_choice_array: Choice..[] = [];
    assert(storage_size(choice) == (bytes_of(choice_array).len - bytes_of(empty_choice_array).len) as u64);
    let input: u8[3] = [1, 2, 3];
    let view = input[..];
    let borrowed = Borrowed { view };
    assert(storage_size(borrowed) == storage_size(view));
    assert(storage_size(effectful()) == 8 && effects == 1);
    print("fixed, frozen, enum, reference and borrowed storage sizes match native images without copies");
}
