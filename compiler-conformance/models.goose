namespace model;
import .dependency;
namespace dep = dependency;

let width = 3;
var default_calls: i64 = 0;
fn next_default() -> i64 {
    default_calls += 1;
    print("DEFAULT_HOOK_EXECUTED");
    41
}

struct Box<T> { value: T }
struct GenericDefault<T> { value: T = default<T>() }
struct RefOnce<T> { next: RefOnce<T&>? }
struct Shift<X, Y> { next: Shift<Y[], Y>? }
struct Shared<T> { value: Shift<T, T> }
enum Cascade<X, Y, Z> { Stop, Again { next: Cascade<Y[], Z[], Z>? } }
struct Reset<T> { next: Reset<u8[]>? }
struct Link { value: i64, next: Link? }
struct Defaults {
    external: u64 = dep::initial(),
    value: i64 = next_default(),
    escaped: u8[..64] = "quote: \" newline: \n"
}
struct Handle { link: linear Link? }
coro fn counter(n: i64) yield i64 { for i in n { yield i; } }

enum Event {
    None,
    Empty {},
    Number { value: Box<u16> },
    Text { value: u8[] }
}

root struct Shapes {
    fixed: u8[width],
    limited: u8[..255],
    dynamic_capacity: u8[..],
    sized: u8[varint],
    grow: u8[>..],
    grow_shrink: u8[>..<],
    borrowed: const u8[:],
    link: Link?,
    relative: Link&<u32>?,
    frozen: const Box<u8>,
    imported: dependency::Record,
    event: Event..
}

type Selected = Box<u32>;
fn adapter(value: i64) -> i64 { value + 1 }
fn adapter(value: u8) -> u8 { value }
fn generic_adapter(value) { value }
